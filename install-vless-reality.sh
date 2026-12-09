#!/usr/bin/env bash
# 单节点 VLESS + REALITY + Vision，适用于 Debian 12+ / Ubuntu 22.04+ 的 systemd VPS。
# 官方二进制及校验值：https://github.com/XTLS/Xray-core/releases/expanded_assets/v26.11.9
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 077

readonly version='v26.11.9'
readonly service='vless-reality.service'
readonly install_dir='/opt/vless-reality'
readonly unit_path="/etc/systemd/system/$service"

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'HELP'
用法
  sudo bash install-vless-reality.sh <VPS公网IPv4> <回落站点域名>
  sudo bash install-vless-reality.sh --show
  bash install-vless-reality.sh --help

回落站点可用第三方 HTTPS 网站。只填写主机名，不加 https://、端口或路径。
请选支持 TLS 1.3 和 HTTP/2 的站点，优先选择与 VPS 同一 ASN 的站点，
避免使用共享 CDN 入口。脚本会从 VPS 检查 TLS 和证书。
脚本监听 IPv4 TCP 443。请在云安全组及使用中的主机防火墙放行此端口。
脚本会立即设置 BBR 和默认 fq，并保存到 /etc/sysctl.d/99-vless-reality-bbr.conf。
在默认 IPv4 出口使用系统自动创建的普通队列时，也会立即切换出口队列。
部署成功后输出可导入 Shadowrocket 的 vless:// 链接，节点名称为 VPS 公网 IPv4。
Xray 客户端 JSON 保存到
/opt/vless-reality/client.json（本地 SOCKS5 监听 127.0.0.1:10808）。
HELP
}

print_client_uri() {
    local uri
    IFS= read -r uri < "$install_dir/client-uri.txt" || die '无法读取已保存的分享链接。'
    [[ "$uri" =~ ^vless://[^@]+@([0-9.]+):443[?] ]] || die '已保存的分享链接格式不正确。'
    printf '%s#%s\n' "${uri%%#*}" "${BASH_REMATCH[1]}"
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
esac

if [[ "${1:-}" == --show && $# -eq 1 ]]; then
    [[ $EUID -eq 0 ]] || die '请用 sudo 执行 --show。'
    [[ -f "$install_dir/client-uri.txt" ]] || die '未找到已安装节点的分享链接。'
    print_client_uri
    exit 0
fi

if [[ $# -ne 2 ]]; then
    usage >&2
    exit 2
fi

[[ $EUID -eq 0 ]] || die '请用 sudo 执行安装。'
[[ -d /run/systemd/system && -r /etc/os-release ]] || die '请在使用 systemd 的 Debian 或 Ubuntu VPS 上运行。'
# shellcheck disable=SC1091
source /etc/os-release
os_version=${VERSION_ID:-}
os_major=${os_version%%.*}
case "${ID:-}" in
    debian) [[ "$os_major" =~ ^[0-9]+$ && "$os_major" -ge 12 ]] || die '需要 Debian 12 或更新版本。' ;;
    ubuntu) [[ "$os_major" =~ ^[0-9]+$ && "$os_major" -ge 22 ]] || die '需要 Ubuntu 22.04 或更新版本。' ;;
    *) die '此脚本支持 Debian 和 Ubuntu。' ;;
esac

case "$(uname -m)" in
    x86_64)
        archive='Xray-linux-64.zip'
        sha256='b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82'
        ;;
    aarch64)
        archive='Xray-linux-arm64-v8a.zip'
        sha256='64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be'
        ;;
    *) die '此脚本支持 64 位 x86 和 ARM。' ;;
esac
readonly archive sha256

vps_ip="$1"
target="${2,,}"
[[ "$vps_ip" =~ ^[0-9.]+$ && "$target" =~ ^[a-z0-9.-]+$ ]] || die '请填写公网 IPv4 和回落站点的纯域名。'

exec 9>/run/vless-reality.install.lock
flock -n 9 || die '已有一个安装过程在运行。'

show_connection() {
    printf '\nShadowrocket 导入链接（复制整行，含连接凭据）\n'
    print_client_uri
    printf '\n客户端配置：%s/client.json\n' "$install_dir"
    printf '检查服务：sudo systemctl status %s\n' "$service"
    printf '请确认云安全组及使用中的防火墙已放行入站 TCP 443。\n'
}

already_installed=0
if [[ -e "$install_dir" || -L "$install_dir" || -e "$unit_path" || -L "$unit_path" ]]; then
    if [[ -f "$install_dir/inputs.txt" && -f "$install_dir/client-uri.txt" && -f "$unit_path" ]] &&
        [[ "$(cat "$install_dir/inputs.txt")" == "$(printf '%s\n%s' "$vps_ip" "$target")" ]]; then
        systemctl is-active --quiet "$service" ||
            die "已保留原配置。请用 sudo systemctl start $service 启动服务，或用 --show 查看链接。"
        already_installed=1
    else
        die '检测到同名安装或不同的部署参数，已保留现有配置。可用 --show 查看原链接。'
    fi
else
    [[ "$(systemctl show -p LoadState --value "$service")" == 'not-found' ]] ||
        die "检测到系统中已有 $service。"
fi

required=()
command -v curl >/dev/null || required+=(curl)
command -v python3 >/dev/null || required+=(python3)
if ! command -v ss >/dev/null || ! command -v ip >/dev/null || ! command -v tc >/dev/null; then
    required+=(iproute2)
fi
command -v sysctl >/dev/null || required+=(procps)
[[ -s /etc/ssl/certs/ca-certificates.crt ]] || required+=(ca-certificates)
if (( ${#required[@]} )); then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${required[@]}"
fi

enable_bbr_fq() {
    if ! python3 - <<'PY'
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def run(*args):
    result = subprocess.run(args, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or f"{' '.join(args)} 退出码 {result.returncode}")
    return result.stdout.strip()


config = Path("/etc/sysctl.d/99-vless-reality-bbr.conf")
values = {"net.core.default_qdisc": "fq", "net.ipv4.tcp_congestion_control": "bbr"}
content = "".join(f"{key} = {value}\n" for key, value in values.items())
changed = {}
try:
    # 内核可在写入对应 sysctl 时自动加载 sch_fq 和 tcp_bbr。
    for key, value in values.items():
        previous = run("sysctl", "-n", key)
        if previous != value:
            run("sysctl", "-q", "-w", f"{key}={value}")
            changed[key] = previous
        if run("sysctl", "-n", key) != value:
            raise RuntimeError(f"{key} 的实际值不是 {value}")

    config.parent.mkdir(parents=True, exist_ok=True)
    if not config.is_file() or config.read_bytes() != content.encode("utf-8"):
        with tempfile.NamedTemporaryFile(
            mode="w", dir=config.parent, prefix=".vless-reality.", encoding="utf-8", delete=False
        ) as staged:
            pending = Path(staged.name)
            try:
                staged.write(content)
                staged.flush()
                os.replace(pending, config)
            finally:
                pending.unlink(missing_ok=True)
except (OSError, RuntimeError) as error:
    for key, previous in reversed(list(changed.items())):
        try:
            run("sysctl", "-q", "-w", f"{key}={previous}")
        except (OSError, RuntimeError) as restore_error:
            print(f"警告：无法恢复 {key}：{restore_error}", file=sys.stderr)
    raise SystemExit(f"BBR/fq 设置失败：{error}")

print(f"已启用 BBR，默认队列已设为 fq。开机配置：{config}")


def active_fq(root, children):
    return root["kind"] == "fq" or (
        root["kind"] == "mq" and bool(children) and all(q["kind"] == "fq" for q in children)
    )


try:
    device = json.loads(run("ip", "-j", "-4", "route", "get", "1.1.1.1"))[0]["dev"]
    show = ("tc", "-j", "qdisc", "show", "dev", device)
    queues = json.loads(run(*show))
    root = next(q for q in queues if q.get("root"))
    children = [q for q in queues if q.get("parent")]
    if not active_fq(root, children):
        defaults = {"fq", "fq_codel", "pfifo_fast"}
        can_replace = root["handle"] == "0:" and (
            root["kind"] in defaults or (
                root["kind"] == "mq" and children and
                all(q["handle"] == "0:" and q["kind"] in defaults for q in children)
            )
        )
        if not can_replace:
            raise RuntimeError(f"{device} 当前队列为 {root['kind']}，保留现有队列配置")
        kind = "mq" if root["kind"] == "mq" else "fq"
        run("tc", "qdisc", "replace", "dev", device, "root", kind)
        queues = json.loads(run(*show))
        root = next(q for q in queues if q.get("root"))
        if not active_fq(root, [q for q in queues if q.get("parent")]):
            raise RuntimeError(f"{device} 未报告启用 fq")
    print(f"{device} 的出口队列已使用 fq。")
except (OSError, RuntimeError, ValueError, KeyError, IndexError, StopIteration) as error:
    print(f"提示：默认 fq 已保存，无法确认当前出口使用 fq（{error}）。", file=sys.stderr)
PY
    then
        printf '警告：未能启用 BBR/fq。请检查内核支持及修改 sysctl 的权限。\n' >&2
    fi
}

if (( already_installed )); then
    printf '节点已安装，继续使用现有凭据。\n'
    enable_bbr_fq
    show_connection
    exit 0
fi

listeners="$(ss -H -ltn 'sport = :443')"
[[ -z "$listeners" ]] || die 'TCP 443 已被占用，请先检查现有服务：sudo ss -ltnp "sport = :443"。'

# 用真实 SNI 验证证书以及 TLS 1.3 / h2。部署后用同一个检查验证本地回落。
check_https() {
    timeout 25s python3 - "$vps_ip" "$target" "$1" <<'PY'
import ipaddress
import re
import socket
import ssl
import sys

public_ip, host, address = sys.argv[1:]

try:
    ip = ipaddress.IPv4Address(public_ip)
    if not ip.is_global or ip.is_multicast or ip.is_reserved:
        raise ValueError("VPS 地址必须是公网单播 IPv4")
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if len(host) > 253 or not re.fullmatch(rf"(?:{label}\.)+{label}", host):
        raise ValueError("回落站点必须填写完整域名")
    if address == host:
        records = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
        for record in records:
            resolved = ipaddress.ip_address(record[4][0])
            if not resolved.is_global or resolved.is_multicast or resolved == ip:
                raise ValueError(f"回落站点解析到了本机入口或非公网地址 {resolved}")

    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.set_alpn_protocols(["h2", "http/1.1"])
    with socket.create_connection((address, 443), timeout=8) as tcp:
        with context.wrap_socket(tcp, server_hostname=host) as tls:
            if tls.selected_alpn_protocol() != "h2":
                raise ValueError("站点未协商 HTTP/2")
except (OSError, ValueError) as error:
    sys.exit(f"HTTPS 检查失败（{address}，SNI {host}）：{error}")
PY
}

printf '正在验证回落站点 %s…\n' "$target"
check_https "$target" || die '请选择证书有效、从 VPS 可达并支持 TLS 1.3 和 HTTP/2 的回落站点。'

stage="$(mktemp -d /opt/.vless-reality.XXXXXXXX)"
published=0
unit_written=0
installed=0
cleanup() {
    local status=$?
    trap - EXIT
    if [[ "$installed" -eq 0 ]]; then
        if [[ "$unit_written" -eq 1 ]]; then
            systemctl disable --now "$service" >/dev/null 2>&1 || :
            rm -f -- "$unit_path"
            systemctl daemon-reload >/dev/null 2>&1 || :
        fi
        if [[ "$published" -eq 1 ]]; then
            rm -rf -- "$install_dir"
        fi
    fi
    rm -rf -- "$stage"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '正在下载并验证 Xray %s…\n' "$version"
curl --fail --silent --show-error --location --retry 2 --connect-timeout 15 --max-time 120 \
    --proto '=https' --proto-redir '=https' --output "$stage/xray.zip" \
    "https://github.com/XTLS/Xray-core/releases/download/$version/$archive"
printf '%s  %s\n' "$sha256" "$stage/xray.zip" | sha256sum --check --status ||
    die 'Xray 压缩包的 SHA-256 与已核对的官方校验值不符。'

install -d -m 0755 "$stage/files"
python3 - "$stage" "$vps_ip" "$target" <<'PY'
import json
import re
import secrets
import shutil
import subprocess
import sys
import uuid
import zipfile
from pathlib import Path
from urllib.parse import urlencode

stage, public_ip, host = sys.argv[1:]
stage = Path(stage)
files = stage / "files"
xray = files / "xray"

with zipfile.ZipFile(stage / "xray.zip") as archive:
    with archive.open("xray") as source, xray.open("wb") as binary:
        shutil.copyfileobj(source, binary)
xray.chmod(0o755)

key_output = subprocess.check_output([str(xray), "x25519"], text=True)
keys = {}
for line in key_output.splitlines():
    name, _, value = line.partition(":")
    keys[name.lower().replace(" ", "")] = value.strip()
private_key = keys.get("privatekey", "")
public_key = keys.get("password(publickey)") or keys.get("password") or keys.get("publickey", "")
if not all(re.fullmatch(r"[A-Za-z0-9_-]{43}", key) for key in (private_key, public_key)):
    sys.exit("Xray x25519 返回了无法识别的密钥格式")

user_id = str(uuid.uuid4())
short_id = secrets.token_hex(8)
flow = "xtls-rprx-vision"
server = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "listen": "0.0.0.0",
        "port": 443,
        "protocol": "vless",
        "settings": {
            "clients": [{"id": user_id, "flow": flow}],
            "decryption": "none",
        },
        "streamSettings": {
            "network": "raw",
            "security": "reality",
            "realitySettings": {
                "target": f"{host}:443",
                "serverNames": [host],
                "privateKey": private_key,
                "shortIds": [short_id],
            },
        },
    }],
    "outbounds": [{"protocol": "freedom"}],
}
client = {
    "log": {"loglevel": "warning"},
    "inbounds": [{
        "listen": "127.0.0.1",
        "port": 10808,
        "protocol": "socks",
        "settings": {"udp": False},
    }],
    "outbounds": [{
        "protocol": "vless",
        "settings": {
            "vnext": [{
                "address": public_ip,
                "port": 443,
                "users": [{"id": user_id, "flow": flow, "encryption": "none"}],
            }],
        },
        "streamSettings": {
            "network": "raw",
            "security": "reality",
            "realitySettings": {
                "fingerprint": "chrome",
                "serverName": host,
                "password": public_key,
                "shortId": short_id,
            },
        },
    }],
}
query = urlencode({
    "type": "tcp",
    "encryption": "none",
    "security": "reality",
    "flow": flow,
    "sni": host,
    "fp": "chrome",
    "pbk": public_key,
    "sid": short_id,
})
for name, config in (("server.json", server), ("client.json", client)):
    (files / name).write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
(files / "client-uri.txt").write_text(
    f"vless://{user_id}@{public_ip}:443?{query}#{public_ip}\n", encoding="utf-8"
)
(files / "inputs.txt").write_text(f"{public_ip}\n{host}\n", encoding="utf-8")
PY

"$stage/files/xray" run -test -c "$stage/files/server.json"
"$stage/files/xray" run -test -c "$stage/files/client.json"

cat > "$stage/$service" <<'SYSTEMD'
[Unit]
Description=Xray VLESS REALITY
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
LoadCredential=server.json:/opt/vless-reality/server.json
ExecStart=/opt/vless-reality/xray run -c ${CREDENTIALS_DIRECTORY}/server.json
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
SYSTEMD

mv -T -- "$stage/files" "$install_dir"
published=1
install -m 0644 "$stage/$service" "$unit_path"
unit_written=1
systemctl daemon-reload
if ! systemctl start "$service"; then
    journalctl --unit "$service" -n 20 --no-pager >&2 || :
    die 'Xray 启动失败。'
fi

for _ in {1..25}; do
    listeners="$(ss -H -ltn 'sport = :443')"
    [[ -n "$listeners" ]] && break
    sleep 0.2
done
if [[ -z "$listeners" ]] || ! systemctl is-active --quiet "$service"; then
    journalctl --unit "$service" -n 20 --no-pager >&2 || :
    die 'Xray 未成功监听 TCP 443。'
fi

printf '正在检查普通 HTTPS 回落…\n'
check_https 127.0.0.1 || die '本机 HTTPS 回落未通过验证，此次服务安装将回退。'
systemctl enable "$service"
installed=1
enable_bbr_fq
show_connection
