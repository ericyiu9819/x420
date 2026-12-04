#!/usr/bin/env python3
"""在 Debian 11+ / Ubuntu 22.04+ 上部署 VLESS + RAW + REALITY + Vision，并启用 BBR + FQ。"""

import argparse
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode
from uuid import uuid4
from zipfile import ZipFile


VERSION = "v26.11.9"
DEFAULT_TARGET = "www.debian.org"
RELEASES = {
    "x86_64": (
        "Xray-linux-64.zip",
        "b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82",
    ),
    "aarch64": (
        "Xray-linux-arm64-v8a.zip",
        "64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be",
    ),
}
PORT = 443
SOCKS_PORT = 10808
FLOW = "xtls-rprx-vision"
SERVICE = "xray-reality.service"
CONFIG_DIR = Path("/etc/xray-reality")
INSTALL_DIR = Path("/opt/xray-reality")
UNIT_PATH = Path("/etc/systemd/system") / SERVICE
MODULES_LOAD_DIR = Path("/etc/modules-load.d")
SYSCTL_DIR = Path("/etc/sysctl.d")
NETWORK_CONFIG_NAME = "99-xray-reality-bbr-fq.conf"
BBR_FQ_MODULES = ("tcp_bbr", "sch_fq")
BBR_FQ_SETTINGS = {
    "net.core.default_qdisc": "fq",
    "net.ipv4.tcp_congestion_control": "bbr",
}
UNIT = f"""[Unit]
Description=Xray VLESS REALITY
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
DynamicUser=yes
LoadCredential=server.json:{CONFIG_DIR}/server.json
ExecStart={INSTALL_DIR}/xray run -config ${{CREDENTIALS_DIRECTORY}}/server.json
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
"""


def parse_ipv4(value):
    try:
        address = ipaddress.IPv4Address(value)
    except ValueError as error:
        raise argparse.ArgumentTypeError("请输入 VPS 的公网 IPv4 地址") from error
    if not address.is_global or address.is_multicast:
        raise argparse.ArgumentTypeError("请输入 VPS 的公网 IPv4 地址")
    return str(address)


def parse_hostname(value):
    try:
        name = value.rstrip(".").encode("idna").decode("ascii").lower()
    except UnicodeError as error:
        raise argparse.ArgumentTypeError("请输入有效的 HTTPS 目标域名") from error
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if len(name) > 253 or not re.fullmatch(rf"(?:{label}\.)+{label}", name):
        raise argparse.ArgumentTypeError("请输入域名，例如 www.example.com")
    if name.rsplit(".", 1)[-1].isdigit():
        raise argparse.ArgumentTypeError("目标需要域名以完成 SNI 和证书验证")
    return name


def run(*args, timeout=30, **kwargs):
    return subprocess.run(args, check=True, text=True, timeout=timeout, **kwargs)


def systemctl(*args, **kwargs):
    return run("systemctl", *args, **kwargs)


def check_platform():
    if platform.system() != "Linux" or not Path("/run/systemd/system").is_dir():
        raise RuntimeError("请在运行 systemd 的 Linux VPS 上执行脚本。")
    if os.geteuid() != 0:
        raise RuntimeError("请用 sudo python3 或 root 执行。")
    if platform.machine() not in RELEASES:
        raise RuntimeError("当前脚本支持 x86_64 和 arm64。")
    if not shutil.which("curl") or not Path("/etc/ssl/certs/ca-certificates.crt").is_file():
        raise RuntimeError("请先安装依赖：sudo apt-get update && sudo apt-get install -y curl ca-certificates")
    version = run("systemctl", "--version", capture_output=True).stdout.split()[1]
    if int(version) < 247:
        raise RuntimeError("此脚本需要 systemd 247 或更新版本。")


def new_file(path, content, mode=0o600):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as file:
            file.write(content)
    except BaseException:
        path.unlink(missing_ok=True)
        raise


def save_json(path, config):
    new_file(path, json.dumps(config, indent=2, ensure_ascii=False) + "\n")


def boot_sysctls():
    command = Path("/usr/lib/systemd/systemd-sysctl")
    if not command.is_file():
        command = Path("/lib/systemd/systemd-sysctl")
    result = run(str(command), "--cat-config", "--no-pager", capture_output=True)
    settings = {}
    for line in result.stdout.splitlines():
        line = line.lstrip()
        key, separator, value = line.partition("=")
        key = key.lstrip("-").strip().replace("/", ".")
        if separator and key in BBR_FQ_SETTINGS:
            settings[key] = value.strip()
        elif line.startswith("-") and key in BBR_FQ_SETTINGS:
            settings.pop(key, None)
    return settings


def configure_bbr_fq_defaults():
    original = {
        key: run("sysctl", "-n", key, capture_output=True).stdout.strip()
        for key in BBR_FQ_SETTINGS
    }
    available = run("sysctl", "-n", "net.ipv4.tcp_available_congestion_control", capture_output=True)
    if "bbr" not in available.stdout.split():
        run("modprobe", "tcp_bbr")

    created = []
    changed = []
    try:
        for key, value in BBR_FQ_SETTINGS.items():
            if original[key] != value:
                run("sysctl", "-w", f"{key}={value}", stdout=subprocess.DEVNULL)
                changed.append(key)
            if run("sysctl", "-n", key, capture_output=True).stdout.strip() != value:
                raise RuntimeError(f"{key} 未生效。")

        configured_modules = {
            line.strip().replace("-", "_")
            for path in MODULES_LOAD_DIR.glob("*.conf")
            if path.is_file()
            for line in path.read_text(encoding="utf-8").splitlines()
        }
        missing_modules = [module for module in BBR_FQ_MODULES if module not in configured_modules]
        if missing_modules:
            MODULES_LOAD_DIR.mkdir(exist_ok=True)
            path = MODULES_LOAD_DIR / NETWORK_CONFIG_NAME
            new_file(path, "\n".join(missing_modules) + "\n")
            created.append(path)

        boot_settings = boot_sysctls()
        if boot_settings != BBR_FQ_SETTINGS:
            SYSCTL_DIR.mkdir(exist_ok=True)
            path = SYSCTL_DIR / NETWORK_CONFIG_NAME
            new_file(path, "".join(f"{key} = {value}\n" for key, value in BBR_FQ_SETTINGS.items()))
            created.append(path)
            if boot_sysctls() != BBR_FQ_SETTINGS:
                raise RuntimeError("后加载的 sysctl 配置覆盖了 BBR 或 FQ。")
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError, KeyboardInterrupt):
        for path in reversed(created):
            try:
                path.unlink(missing_ok=True)
            except OSError as error:
                print(f"无法清理 {path}：{error}", file=sys.stderr)
        for key in reversed(changed):
            try:
                run("sysctl", "-w", f"{key}={original[key]}", stdout=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError) as error:
                print(f"无法恢复 {key}：{error}", file=sys.stderr)
        raise


def network_queues(device):
    result = run("tc", "-j", "qdisc", "show", "dev", device, capture_output=True)
    qdiscs = json.loads(result.stdout)
    root = next((qdisc for qdisc in qdiscs if qdisc.get("root")), None)
    if root is None:
        return {}
    if root["kind"] != "mq":
        return {("root",): root["kind"]}
    # 多队列网卡保留 mq 根队列，仅调整它的直接子队列。
    major = root["handle"].partition(":")[0].lstrip("0")
    return {
        ("parent", qdisc["parent"]): qdisc["kind"]
        for qdisc in qdiscs
        if qdisc.get("parent") and qdisc["parent"].partition(":")[0].lstrip("0") == major
    }


def enable_bbr_fq():
    try:
        configure_bbr_fq_defaults()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"BBR + FQ 默认值或开机配置未能完成：{error}", file=sys.stderr)
        return

    print("TCP 默认拥塞控制为 BBR，默认队列为 FQ，已核对开机配置。")
    try:
        result = run("ip", "-j", "-4", "route", "show", "default", capture_output=True)
        devices = {
            hop["dev"]
            for route in json.loads(result.stdout)
            for hop in (route, *route.get("nexthops", []))
            if hop.get("dev") and hop["dev"] != "lo"
        }
        if not devices:
            raise RuntimeError("没有找到 IPv4 默认路由网卡。")
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"无法检查网卡的实时 FQ 队列：{error}", file=sys.stderr)
        return

    for device in sorted(devices):
        try:
            queues = network_queues(device)
            for position, kind in queues.items():
                if kind in {"pfifo_fast", "fq_codel", "noqueue"}:
                    run("tc", "qdisc", "replace", "dev", device, *position, "fq")
            queues = network_queues(device)
            if queues and all(kind == "fq" for kind in queues.values()):
                print(f"{device} 的发送队列已验证为 FQ。")
            else:
                kinds = ", ".join(sorted(set(queues.values()))) or "未知"
                print(f"{device} 仍有其他发送队列（{kinds}），请核对其队列配置。", file=sys.stderr)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            print(f"{device} 实时设置 FQ 未完成：{error}", file=sys.stderr)


def fetch_xray(directory):
    name, expected = RELEASES[platform.machine()]
    archive = directory / name
    download_url = f"https://github.com/XTLS/Xray-core/releases/download/{VERSION}/{name}?download=1"
    run(
        "curl", "-q", "--fail", "--silent", "--show-error", "--location",
        "--proto", "=https", "--proto-redir", "=https", "--retry", "2",
        "--connect-timeout", "10", "--max-time", "120",
        "--output", str(archive), download_url, timeout=385,
    )
    digest = hashlib.sha256()
    with archive.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != expected:
        raise RuntimeError(f"{name} 的 SHA-256 校验失败。")
    binary = directory / "xray"
    with ZipFile(archive) as release, release.open("xray") as source, binary.open("xb") as dest:
        shutil.copyfileobj(source, dest)
    binary.chmod(0o755)
    return binary


def make_configs(binary, address, target, port=PORT):
    result = run(str(binary), "x25519", capture_output=True).stdout
    private = re.search(r"(?im)^Private\s*Key\s*:\s*([\w-]{43})\s*$", result)
    public = re.search(r"(?im)^(?:Password(?: \(PublicKey\))?|Public\s*Key)\s*:\s*([\w-]{43})\s*$", result)
    if not private or not public:
        raise RuntimeError("无法读取 Xray 生成的 REALITY 密钥。")

    user = str(uuid4())
    short_id = secrets.token_hex(8)
    stream = {"method": "raw", "security": "reality"}
    server = {
        "log": {"loglevel": "warning"},
        "inbounds": [{
            "listen": "0.0.0.0", "port": port, "protocol": "vless",
            "settings": {
                "clients": [{"id": user, "flow": FLOW}],
                "decryption": "none",
            },
            "streamSettings": {
                **stream,
                "realitySettings": {
                    "target": f"{target}:443", "serverNames": [target],
                    "privateKey": private[1], "shortIds": [short_id], "xver": 0,
                },
            },
        }],
        "outbounds": [{"protocol": "freedom"}],
    }
    client = {
        "log": {"loglevel": "warning"},
        "inbounds": [{
            "listen": "127.0.0.1", "port": SOCKS_PORT, "protocol": "socks",
            "settings": {"auth": "noauth", "udp": False},
        }],
        "outbounds": [{
            "protocol": "vless",
            "settings": {
                "vnext": [{
                    "address": address, "port": port,
                    "users": [{"id": user, "encryption": "none", "flow": FLOW}],
                }],
            },
            "streamSettings": {
                **stream,
                "realitySettings": {
                    "serverName": target, "fingerprint": "chrome",
                    "password": public[1], "shortId": short_id,
                },
            },
            "mux": {"enabled": False},
        }],
    }
    query = urlencode({
        "encryption": "none", "security": "reality", "type": "tcp", "flow": FLOW,
        "sni": target, "fp": "chrome", "pbk": public[1], "sid": short_id,
    })
    uri = f"vless://{user}@{address}:{port}?{query}#VLESS-REALITY"
    return server, client, uri


def check_https(host, port, name):
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.set_alpn_protocols(["h2", "http/1.1"])
    with socket.create_connection((host, port), timeout=8) as sock:
        with context.wrap_socket(sock, server_hostname=name) as tls:
            if tls.selected_alpn_protocol() != "h2":
                raise RuntimeError(f"{host}:{port} 未协商 HTTP/2。")


def wait_for_listener(port, process=None):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if process is not None and process.poll() is not None:
            raise RuntimeError("临时 Xray 客户端异常退出。")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.5):
                return
        except OSError:
            time.sleep(0.2)
    raise RuntimeError(f"等待本机 TCP {port} 监听超时。")


def check_proxy(binary, directory, client, target):
    # 仅用环回地址验证新服务，发布给用户的客户端配置仍使用公网地址。
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    local_client = json.loads(json.dumps(client))
    local_client["inbounds"][0]["port"] = port
    local_client["outbounds"][0]["settings"]["vnext"][0]["address"] = "127.0.0.1"
    path = directory / "smoke-test.json"
    save_json(path, local_client)
    with subprocess.Popen(
        [str(binary), "run", "-config", str(path)],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as process:
        try:
            wait_for_listener(port, process)
            run(
                "curl", "-q", "--silent", "--show-error", "--head",
                "--noproxy", "", "--proxy", f"socks5h://127.0.0.1:{port}",
                "--connect-timeout", "12", "--max-time", "20",
                "--output", "/dev/null", f"https://{target}/", timeout=22,
            )
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


def show_client_files():
    print(f"客户端导入链接：sudo cat {CONFIG_DIR}/client-uri.txt")
    print(f"独立 Xray 客户端 JSON：{CONFIG_DIR}/client.json（本机 SOCKS5 127.0.0.1:{SOCKS_PORT}）")
    print(f"服务状态：sudo systemctl status {SERVICE}")
    print(f"请确认 VPS 防火墙和云安全组允许入站 TCP {PORT}。")


def existing_installation(address, target):
    paths = (CONFIG_DIR, INSTALL_DIR, UNIT_PATH)
    if not any(os.path.lexists(path) for path in paths):
        return False
    if not all(path.exists() and not path.is_symlink() for path in paths):
        raise RuntimeError(f"发现安装路径冲突，请先检查 {CONFIG_DIR}、{INSTALL_DIR} 和 {UNIT_PATH}。")
    if not UNIT_PATH.is_file() or UNIT_PATH.read_text(encoding="utf-8") != UNIT:
        raise RuntimeError(f"现有服务与此脚本不匹配，请先检查 {UNIT_PATH}。")
    with (CONFIG_DIR / "client.json").open(encoding="utf-8") as file:
        outbound = json.load(file)["outbounds"][0]
    known_address = outbound["settings"]["vnext"][0]["address"]
    known_target = outbound["streamSettings"]["realitySettings"]["serverName"]
    if (address, target) != (known_address, known_target):
        raise RuntimeError(f"已存在节点，地址为 {known_address}，目标为 {known_target}。本次配置未写入。")
    systemctl("is-active", "--quiet", SERVICE)
    print("相同配置已在运行，继续使用原有客户端凭据。")
    show_client_files()
    return True


def rollback(created):
    print("安装未完成，正在清理本次写入的服务和文件。", file=sys.stderr)
    if UNIT_PATH in created:
        for args in (("stop", SERVICE), ("disable", SERVICE)):
            try:
                systemctl(*args)
            except (subprocess.SubprocessError, OSError) as error:
                print(f"回滚中的 systemctl {' '.join(args)} 失败：{error}", file=sys.stderr)
    for path in reversed(created):
        try:
            if path == UNIT_PATH:
                path.unlink(missing_ok=True)
            else:
                shutil.rmtree(path)
        except OSError as error:
            print(f"无法清理 {path}：{error}", file=sys.stderr)
    if UNIT_PATH in created:
        try:
            systemctl("daemon-reload")
        except (subprocess.SubprocessError, OSError) as error:
            print(f"无法重新加载 systemd：{error}", file=sys.stderr)


def install(address, target):
    if existing_installation(address, target):
        return
    state = subprocess.run(
        ["systemctl", "show", "--property=LoadState", "--value", SERVICE],
        text=True, capture_output=True, timeout=30,
    )
    if not state.stdout.strip() and state.returncode:
        raise RuntimeError(f"无法读取 systemd 服务状态：{state.stderr.strip()}")
    if state.stdout.strip() != "not-found":
        raise RuntimeError(f"systemd 中已经存在 {SERVICE}。")
    with socket.socket() as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("0.0.0.0", PORT))
        except OSError as error:
            raise RuntimeError(f"无法绑定 IPv4 TCP {PORT}：{error}") from error

    print("检查目标站的 TLS 1.3、证书和 HTTP/2……", flush=True)
    check_https(target, 443, target)
    with tempfile.TemporaryDirectory(prefix="xray-reality-") as temporary:
        directory = Path(temporary)
        print(f"下载并校验 Xray {VERSION}……", flush=True)
        binary = fetch_xray(directory)
        server, client, uri = make_configs(binary, address, target)
        for filename, config in (("server.json", server), ("client.json", client)):
            path = directory / filename
            save_json(path, config)
            run(str(binary), "run", "-test", "-config", str(path))
        new_file(directory / "client-uri.txt", uri + "\n")

        created = []
        try:
            for path, mode in ((CONFIG_DIR, 0o700), (INSTALL_DIR, 0o755)):
                path.mkdir(mode=mode)
                created.append(path)
                path.chmod(mode)
            shutil.copy2(binary, INSTALL_DIR / "xray")
            for filename in ("server.json", "client.json", "client-uri.txt"):
                shutil.copy2(directory / filename, CONFIG_DIR / filename)
            new_file(UNIT_PATH, UNIT, 0o644)
            created.append(UNIT_PATH)
            UNIT_PATH.chmod(0o644)
            systemctl("daemon-reload")
            systemctl("start", SERVICE)
            print("验证普通 HTTPS 回落和认证代理连接……", flush=True)
            wait_for_listener(PORT)
            check_https("127.0.0.1", PORT, target)
            check_proxy(binary, directory, client, target)
            systemctl("is-active", "--quiet", SERVICE)
            systemctl("enable", SERVICE)
        except BaseException:
            if created:
                rollback(created)
            raise
    print(f"{SERVICE} 已启动并设为开机启动。")
    show_client_files()


def stop_installation(_signal, _frame):
    raise KeyboardInterrupt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--address", required=True, type=parse_ipv4, help="客户端连接的 VPS 公网 IPv4")
    parser.add_argument(
        "--target",
        default=DEFAULT_TARGET,
        type=parse_hostname,
        help="REALITY 使用的 TLS 1.3 / H2 目标域名（默认 %(default)s）",
    )
    args = parser.parse_args()

    os.umask(0o077)
    signal.signal(signal.SIGTERM, stop_installation)
    try:
        check_platform()
        with Path("/run/lock/xray-reality-install.lock").open("a") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise RuntimeError("已有一个安装进程正在运行。") from error
            install(args.address, args.target)
            enable_bbr_fq()
    except KeyboardInterrupt:
        print("安装已中断。", file=sys.stderr)
        return 130
    except (OSError, ValueError, RuntimeError, KeyError, subprocess.SubprocessError) as error:
        print(f"安装失败：{error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
