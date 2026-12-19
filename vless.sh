#!/usr/bin/env bash
# Debian 12/13, Ubuntu 22.04/24.04 or newer · amd64/arm64 · systemd
set -euo pipefail
umask 077
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    cat <<'USAGE'
sudo bash vless.sh [--ip 公网IPv4] [--port 443] [--sni www.tesla.com]
sudo bash vless.sh --show     # 重显 Shadowrocket 链接和二维码
sudo bash vless.sh --check    # 查看服务、BBR、fq 和当前队列
首次安装自动识别出口 IPv4。已安装时重跑不会重置密钥，可用 --ip 更新链接。
本脚本不修改防火墙。BBR 和 fq 是全机设置，重启时由 vless-tune.service 应用。
USAGE
    exit
fi
[[ $(uname -s) == Linux && -d /run/systemd/system && -f /etc/os-release ]] || { echo '请在使用 systemd 的 Linux VPS 上运行。' >&2; exit 1; }
[[ $EUID == 0 ]] || { echo '请使用 sudo bash vless.sh 运行。' >&2; exit 1; }
. /etc/os-release
case "$ID" in
    debian) [[ ${VERSION_ID%%.*} -ge 12 ]] || exit 1 ;;
    ubuntu) [[ ${VERSION_ID%%.*} -ge 22 ]] || exit 1 ;;
    *) echo '仅支持 Debian 12+ 或 Ubuntu 22.04+。' >&2; exit 1 ;;
esac
if [[ ${1:-} != --show && ${1:-} != --check ]]; then
    packages=(ca-certificates curl python3 iproute2 procps kmod qrencode)
    missing=()
    for pkg in "${packages[@]}"; do
        if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null || true) != 'install ok installed' ]]; then
            missing+=("$pkg")
        fi
    done
    if (( ${#missing[@]} )); then
        apt-get update
        DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${missing[@]}"
    fi
fi
exec /usr/bin/python3 -I - "$@" <<'PYTHON'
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
import socket
import ssl
import subprocess as sp
import sys
import tempfile
import time
import urllib.parse
import uuid
import zipfile

VERSION = "v26.11.9"
ASSETS = {
    "x86_64": ("64", "b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"),
    "aarch64": ("arm64-v8a", "64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"),
}
BASE = Path("/opt/vless-reality")
PRIVATE = BASE / "private"
CONF = PRIVATE / "config.json"
LINK = PRIVATE / "shadowrocket.txt"
BIN = BASE / "xray"
TUNE = BASE / "tune.py"
UNITS = Path("/etc/systemd/system")
SERVICE = "vless-reality.service"
NET = "vless-tune.service"
DEFAULT_SNI = "www.tesla.com"
FLOW = "xtls-rprx-vision"
# 仅在每次开机时执行一次。保留 mq 根队列，不覆盖已有手工配置。
TUNER = r'''import json
import subprocess as sp
import sys

def call(*args):
    return sp.run(args, text=True, stdout=sp.PIPE, stderr=sp.PIPE)

def output(*args):
    return call(*args).stdout.strip()

def report(message):
    print("提示：" + message, flush=True)

def tune(apply):
    for module, key, value in [
        ("tcp_bbr", "net.ipv4.tcp_congestion_control", "bbr"),
        ("sch_fq", "net.core.default_qdisc", "fq")
    ]:
        if apply:
            call("modprobe", module)
            if output("sysctl", "-n", key) != value:
                result = call("sysctl", "-w", key + "=" + value)
                if result.returncode:
                    report(result.stderr.strip() or key + " 写入失败")
        now = output("sysctl", "-n", key) or "不可用"
        print(key + " = " + now + (" ✓" if now == value else "（未启用 " + value + "）"))
    route = output("ip", "-4", "route", "get", "1.1.1.1").split()
    if "dev" not in route:
        report("未发现 IPv4 出口网卡，无法验证实际队列。")
        return
    dev = route[route.index("dev")+1]
    def queues():
        data = output("tc", "-j", "qdisc", "show", "dev", dev)
        return json.loads(data or "[]")
    def select(rows):
        root = next((x for x in rows if x.get("root")), {})
        if root.get("kind") == "mq":
            return [x for x in rows if x.get("parent","").startswith(":")]
        return [root] if root else []
    rows = queues()
    targets = select(rows)
    if apply and targets and all(
        x["kind"] == "fq" or (x["kind"] in ("fq_codel", "pfifo_fast") and x.get("handle") == "0:")
        for x in targets
    ) and len(rows) == len(targets) + int(any(x.get("root") and x["kind"] == "mq" for x in rows)):
        for x in targets:
            if x["kind"] == "fq":
                continue
            parent = ["root"] if x.get("root") else ["parent", x["parent"]]
            r = call("tc", "qdisc", "replace", "dev", dev, *parent, "fq")
            if r.returncode:
                report(r.stderr.strip() or "队列切换失败")
        targets = select(queues())
    summary = sorted({x["kind"] for x in targets})
    print("出口网卡 " + dev + " 实际队列：" + (", ".join(summary) or "未知"))
    if summary != ["fq"]:
        report("实际队列未全部启用 fq。保留 noqueue、自定义或无法确认的队列，请检查 tc qdisc show dev " + dev)

if __name__ == "__main__":
    tune("--apply" in sys.argv)
'''

UNIT_TEXT = """[Unit]
Description=VLESS REALITY (Xray)
Wants=network-online.target vless-tune.service
After=network-online.target vless-tune.service

[Service]
DynamicUser=yes
User=vless-reality
LoadCredential=config.json:/opt/vless-reality/private/config.json
ExecStart=/opt/vless-reality/xray run -c %d/config.json
Restart=on-failure
RestartSec=4
LimitNOFILE=65536
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
RestrictSUIDSGID=yes
UMask=0077

[Install]
WantedBy=multi-user.target
"""
NET_TEXT = """[Unit]
Description=Apply BBR and fq for VLESS host
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I /opt/vless-reality/tune.py --apply
RemainAfterExit=yes
"""

def run(*args):
    return sp.check_output(args, text=True).strip()

def write(path, text, mode=0o600):
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as tmp:
        tmp.write(text + "\n")
        os.fchmod(tmp.fileno(), mode)
    os.replace(tmp.name, path)

def public(ip):
    v = ipaddress.IPv4Address(ip)
    if not v.is_global or v.is_multicast or v.is_reserved:
        raise ValueError("需要可从公网访问的 IPv4 地址")
    return str(v)

def discover():
    for url in ("https://api.ipify.org", "https://checkip.amazonaws.com"):
        try:
            return public(run("curl", "-q", "-4fsS", "--noproxy", "*", "--max-time", "8", url))
        except (ValueError, sp.CalledProcessError):
            pass
    raise RuntimeError("无法识别公网 IPv4，请指定 --ip 公网IPv4")

def preflight(host, ip, port):
    if (len(host) > 253 or "." not in host or host.split(".")[-1].isdigit() or
            not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
                    for label in host.split("."))):
        raise ValueError("请用 --sni 指定合法的目标主机名，不要带协议或端口")
    with socket.socket() as probe:
        probe.bind(("0.0.0.0", port))
    ctx = ssl.create_default_context()
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["h2"])
    try:
        ips = {i[4][0] for i in socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)}
        if ip in ips or any(not ipaddress.ip_address(i).is_global for i in ips):
            raise ValueError("REALITY 目标指向本机或非公网地址，请更换 --sni")
        with socket.create_connection((host, 443), timeout=8) as conn:
            with ctx.wrap_socket(conn, server_hostname=host) as tls:
                if tls.selected_alpn_protocol() != "h2":
                    raise ValueError("REALITY 目标不支持 h2，请更换 --sni")
    except OSError as err:
        raise RuntimeError(f"无法验证 {host} 的 TLS 1.3 连接，请检查网络、时间或更换 --sni：{err}") from err

def fetch(folder):
    arch, digest = ASSETS[platform.machine()]
    url = f"https://github.com/XTLS/Xray-core/releases/download/{VERSION}/Xray-linux-{arch}.zip"
    pack = folder / "xray.zip"
    print("下载并校验 Xray " + VERSION + " …", flush=True)
    if os.environ.get("VLESS_ARCHIVE"):
        shutil.copyfile(os.environ["VLESS_ARCHIVE"], pack)
    else:
        sp.run(["curl", "-q", "-fLsS", "--proto", "=https", "--retry", "3", "--max-time", "240",
                "-o", pack, url], check=True)
    if hashlib.sha256(pack.read_bytes()).hexdigest() != digest:
        raise RuntimeError("Xray 压缩包 SHA-256 校验失败，已停止")
    with zipfile.ZipFile(pack) as archive:
        with archive.open("xray") as src, (folder / "xray").open("xb") as dst:
            shutil.copyfileobj(src, dst)
    (folder / "xray").chmod(0o755)

def build(binary, host, port):
    keys = {}
    for row in run(binary, "x25519").splitlines():
        name, _, value = row.partition(":")
        keys[name.strip().lower().replace(" ", "")] = value.strip()
    secret = keys.get("privatekey", "")
    pub = keys.get("password(publickey)") or keys.get("publickey") or keys.get("password", "")
    if not all(re.fullmatch(r"[a-zA-Z0-9_-]{43}", k) for k in (secret, pub)) or secret == pub:
        raise RuntimeError("无法解析 Xray 的 X25519 密钥")
    user = {"id": str(uuid.uuid4()), "flow": FLOW}
    reality = {"show": False, "target": host + ":443", "serverNames": [host],
               "privateKey": secret, "shortIds": [secrets.token_hex(8)]}
    inbound = {"listen": "0.0.0.0", "port": port, "protocol": "vless",
               "settings": {"users": [user], "decryption": "none"},
               "streamSettings": {"method": "raw", "security": "reality", "realitySettings": reality}}
    return {"log": {"loglevel": "warning", "access": "none"},
            "inbounds": [inbound], "outbounds": [{"protocol": "freedom"}]}, pub

def make_link(config, ip, pub):
    inbound = config["inbounds"][0]
    user = inbound["settings"]["users"][0]
    reality = inbound["streamSettings"]["realitySettings"]
    query = urllib.parse.urlencode({"encryption":"none", "type":"tcp", "security":"reality",
        "flow":user["flow"], "sni":reality["serverNames"][0], "fp":"chrome",
        "pbk":pub, "sid":reality["shortIds"][0]})
    return f"vless://{user['id']}@{ip}:{inbound['port']}?{query}#{ip}"

def show():
    link = LINK.read_text().strip()
    print("Shadowrocket 导入链接（含访问凭据，请勿公开）\n" + link, flush=True)
    if sys.stdout.isatty() and shutil.which("qrencode"):
        sp.run(["qrencode", "-t", "ANSIUTF8", "-m", "2"], input=link.encode())
    print("链接保存在 " + str(LINK) + "（仅 root 可读）")

def ready(port):
    if sp.run(["systemctl", "is-active", "--quiet", SERVICE]).returncode:
        return False
    pid = run("systemctl", "show", "-p", "MainPID", "--value", SERVICE)
    return pid.isdigit() and pid != "0" and "pid=" + pid + "," in run(
        "ss", "-H", "-lntp", "sport", "=", ":" + str(port))

def status(port):
    up = ready(port)
    print(f"{SERVICE} TCP {port}：" + ("已监听" if up else "未监听"), flush=True)
    sp.run(["/usr/bin/python3", "-I", TUNE], check=True)
    if not up:
        raise RuntimeError("请查看 journalctl -u vless-reality -n 40 --no-pager")

def install(ip, host, port):
    for name in (SERVICE, NET):
        state = sp.run(["systemctl", "show", "-p", "LoadState", "--value", name],
                       stdout=sp.PIPE, text=True).stdout.strip()
        if (UNITS / name).is_symlink() or state != "not-found":
            raise RuntimeError(name + " 已存在，不覆盖")
    preflight(host, ip, port)
    if not BASE.parent.exists():
        BASE.parent.mkdir(mode=0o755)
        BASE.parent.chmod(0o755)
    with tempfile.TemporaryDirectory(dir=BASE.parent) as tmp:
        stage = Path(tmp)
        fetch(stage)
        config, pub = build(stage / "xray", host, port)
        private = stage / "private"
        private.mkdir(mode=0o700)
        write(private / CONF.name, json.dumps(config, indent=2))
        write(private / LINK.name, make_link(config, ip, pub))
        write(stage / TUNE.name, TUNER)
        sp.run([stage / "xray", "run", "-test", "-c", private / CONF.name], check=True)
        stage.chmod(0o755)
        stage.rename(BASE)
    # 仅删除本次新建的文件，保留已有代理服务与防火墙。
    created = []
    try:
        for name, body in ((NET, NET_TEXT), (SERVICE, UNIT_TEXT)):
            path = UNITS / name
            with path.open("x") as unit:
                created.append(path)
                unit.write(body)
                os.fchmod(unit.fileno(), 0o644)
        sp.run(["systemctl", "daemon-reload"], check=True)
        sp.run(["systemctl", "enable", "--now", SERVICE], check=True)
        for _ in range(30):
            time.sleep(0.3)
            if ready(port):
                break
        else:
            raise RuntimeError("Xray 未正常监听，请查看 journalctl -u vless-reality -n 40")
    except BaseException:
        if UNITS / SERVICE in created:
            sp.run(["systemctl", "disable", "--now", SERVICE])
        if UNITS / NET in created:
            sp.run(["systemctl", "stop", NET])
        for path in created:
            path.unlink(missing_ok=True)
        sp.run(["systemctl", "daemon-reload"])
        shutil.rmtree(BASE)
        print("已清理本次服务文件。已生效的内核调优可能持续到重启。", file=sys.stderr)
        raise

def main():
    parser = argparse.ArgumentParser(prog="vless.sh")
    parser.add_argument("--ip", type=public)
    parser.add_argument("--port", type=int)
    parser.add_argument("--sni", type=str.lower)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--show", action="store_true")
    mode.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.port is not None and not 1 <= args.port <= 65535:
        parser.error("端口应为 1–65535")
    if (args.show or args.check) and any(v is not None for v in (args.ip,args.sni,args.port)):
        parser.error("查看模式不能修改安装参数")
    with open("/run/vless-reality-install.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if BASE.exists() or BASE.is_symlink():
            if BASE.is_symlink() or not all(p.is_file() for p in (BIN, TUNE, CONF, LINK, UNITS / SERVICE, UNITS / NET)):
                raise RuntimeError(str(BASE) + " 已存在但文件不全，为避免覆盖已停止")
            config = json.loads(CONF.read_text())
            inbound = config["inbounds"][0]
            port = inbound["port"]
            host = inbound["streamSettings"]["realitySettings"]["serverNames"][0]
            if (args.port and port != args.port) or (args.sni and host != args.sni):
                raise RuntimeError("已有节点，已保留现有端口、目标和密钥")
            if args.show:
                show()
                return
            if args.ip:
                parsed = urllib.parse.urlsplit(LINK.read_text().strip())
                pub = urllib.parse.parse_qs(parsed.query)["pbk"][0]
                write(LINK, make_link(config, args.ip, pub))
        else:
            if args.check or args.show:
                raise RuntimeError("尚未安装，请先执行 sudo bash vless.sh")
            if platform.machine() not in ASSETS:
                raise RuntimeError("仅支持 x86_64 和 aarch64")
            ip = args.ip or discover()
            port = args.port or 443
            host = args.sni or DEFAULT_SNI
            print(f"节点 {ip}:{port}，REALITY 目标 {host}:443", flush=True)
            install(ip, host, port)
        status(port)
        if not args.check:
            print(f"请确认云安全组和主机防火墙允许入站 TCP {port}。")
            show()

if __name__ == "__main__":
    try:
        main()
    except sp.CalledProcessError as err:
        print(f"失败：{err.cmd[0]} 返回 {err.returncode}，请查看上方错误。", file=sys.stderr)
        sys.exit(1)
    except (OSError, RuntimeError, ValueError, KeyError, zipfile.BadZipFile) as err:
        print("失败：" + str(err), file=sys.stderr)
        sys.exit(1)
PYTHON
