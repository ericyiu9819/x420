#!/usr/bin/env bash
set -euo pipefail
umask 077
export LC_ALL=C

readonly XRAY_VERSION=v26.11.9
readonly REALITY_HOST=www.nvidia.com
readonly FLOW=xtls-rprx-vision
readonly SERVICE=xray-reality.service
readonly BIN_DIR=/usr/local/lib/xray-reality
readonly CONFIG_DIR=/etc/xray-reality
readonly UNIT_PATH=/etc/systemd/system/$SERVICE
readonly SYSCTL_PATH=/etc/sysctl.d/99-xray-reality-bbr-fq.conf

usage() {
    cat <<'EOF'
用法
  sudo bash install-xray-reality.sh <服务器 IP 或域名> [TCP 端口]

示例
  sudo bash install-xray-reality.sh vpn.example.com
  sudo bash install-xray-reality.sh vpn.example.com 8443

环境要求
  Debian 或 Ubuntu，使用 systemd 247 或更高版本，支持 x86_64 和 arm64。
  服务器地址用于客户端连接，支持 IPv4、IPv6 和 ASCII 域名。
  TCP 端口默认 443，需在主机防火墙和云安全组中允许入站。
  安装需要访问系统软件源、GitHub 和 www.nvidia.com:443。
  内核需要支持 BBR 和 FQ，并允许修改 sysctl 网络参数。

安装时启用并持久化 BBR 和 FQ。客户端导入链接的名称为服务器 IP。
传入域名时通过 api64.ipify.org 查询公网出口 IP，连接地址仍为该域名。
安装后可用 sudo cat /etc/xray-reality/client-uri.txt 读取导入链接。
EOF
}

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

apply_fq_to_default_routes() {
    local routes4 routes6 devices device qdiscs targets target
    local -a attachment

    routes4=$(ip -o -4 route show default) || routes4=''
    routes6=$(ip -o -6 route show default) || routes6=''
    devices=$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i+1)}' \
        <<<"$routes4"$'\n'"$routes6" | sort -u)
    [[ -n $devices ]] || return 1

    while IFS= read -r device; do
        if ! qdiscs=$(tc qdisc show dev "$device"); then
            printf '提示：无法读取 %s 的当前队列。\n' "$device" >&2
            continue
        fi

        # 句柄为 0: 的默认 mq 不能直接引用其叶队列，需要重新创建 mq 根队列。
        targets=$(awk '
            $1 == "qdisc" && $4 == "root" && $2 == "mq" { mq_handle = $3 }
            $1 == "qdisc" && $4 == "root" && $3 == "0:" && $2 != "fq" && $2 != "mq" { print "root" }
            $1 == "qdisc" && $4 == "parent" && $3 == "0:" && $2 != "fq" { parents[++count] = $5 }
            END {
                if (count && mq_handle == "0:") print "mq"
                else if (mq_handle != "") for (i = 1; i <= count; i++) print parents[i]
            }
        ' <<<"$qdiscs")
        while IFS= read -r target; do
            [[ -n $target ]] || continue
            case $target in
                root) attachment=(root fq) ;;
                mq) attachment=(root handle 1: mq) ;;
                *) attachment=(parent "$target" fq) ;;
            esac
            if tc qdisc replace dev "$device" "${attachment[@]}"; then
                printf '已在 %s 的 %s 队列上启用 FQ。\n' "$device" "$target"
            else
                printf '提示：无法切换 %s 的 %s 队列，系统默认 FQ 已配置。\n' "$device" "$target" >&2
            fi
        done <<<"$targets"
    done <<<"$devices"
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
if (( $# < 1 || $# > 2 )); then
    usage >&2
    exit 2
fi

server_address=$1
port=${2-443}
[[ $port =~ ^[1-9][0-9]{0,4}$ ]] && (( port <= 65535 )) || die '端口必须是 1–65535 的整数。'
[[ $(uname -s) == Linux ]] || die '请在 Debian 或 Ubuntu 服务器上运行。'
(( EUID == 0 )) || die '请使用 sudo 或 root 运行。'
[[ -r /etc/os-release ]] || die '无法识别 Linux 发行版。'
# shellcheck disable=SC1091
os_id=$(source /etc/os-release && printf '%s\n' "${ID:-}")
[[ $os_id == debian || $os_id == ubuntu ]] || die '此脚本支持 Debian 和 Ubuntu。'
[[ -d /run/systemd/system ]] || die '系统需要由 systemd 启动。'
read -r _ systemd_version _ < <(systemctl --version)
[[ $systemd_version =~ ^[0-9]+$ ]] && (( systemd_version >= 247 )) || die '需要 systemd 247 或更高版本。'

case $(uname -m) in
    x86_64)
        asset=Xray-linux-64.zip
        sha256=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82
        ;;
    aarch64 | arm64)
        asset=Xray-linux-arm64-v8a.zip
        sha256=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be
        ;;
    *) die '此脚本支持 x86_64 和 arm64。' ;;
esac

exec 9>/run/lock/xray-reality-install.lock
flock -n 9 || die '已有 Xray REALITY 安装正在运行。'
for path in "$BIN_DIR" "$CONFIG_DIR" "$UNIT_PATH" "$SYSCTL_PATH"; do
    [[ ! -e $path && ! -L $path ]] || die "路径已存在，安装已停止：$path"
done
if systemctl cat "$SERVICE" >/dev/null 2>&1; then
    die "服务已存在：$SERVICE"
fi

printf '安装所需依赖。\n'
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl iproute2 kmod openssl procps python3 unzip

address_info=$(python3 - "$server_address" <<'PY'
import ipaddress
import re
import subprocess
import sys
from urllib.parse import quote

address = sys.argv[1]
bracketed = address.startswith("[") and address.endswith("]")
host = address[1:-1] if bracketed else address

try:
    ip = ipaddress.ip_address(host)
except ValueError:
    domain = host.removesuffix(".")
    label = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
    if (bracketed or len(domain) > 253 or re.fullmatch(r"[0-9.]+", domain)
            or not all(label.fullmatch(part) for part in domain.split("."))):
        sys.exit("错误：请输入服务器 IP 或 ASCII 域名，端口请单独填写。")
    url_host = domain
    try:
        response = subprocess.run(
            ["curl", "-q", "--fail", "--silent", "--show-error", "--noproxy", "*",
             "--proto", "=https", "--connect-timeout", "5", "--max-time", "10",
             "https://api64.ipify.org"],
            check=True, stdout=subprocess.PIPE,
        )
        ip = ipaddress.ip_address(response.stdout.decode("ascii").strip())
    except (subprocess.CalledProcessError, ValueError):
        sys.exit("错误：无法查询 VPS 的公网 IP。可直接传入 VPS 的公网 IP 再运行。")
    if not ip.is_global or ip.is_multicast or "%" in str(ip):
        sys.exit("错误：公网 IP 查询结果无效。可直接传入 VPS 的公网 IP 再运行。")
else:
    if "%" in host or (bracketed and ip.version != 6):
        sys.exit("错误：请输入有效的服务器 IP 地址。")
    url_host = f"[{ip}]" if ip.version == 6 else str(ip)

print(url_host, quote(str(ip), safe=""))
PY
) || exit 1
read -r url_host node_name <<<"$address_info"

listeners=$(ss -H -ltn "sport = :$port") || die '无法检查 TCP 监听端口。'
[[ -z $listeners ]] || die "TCP $port 已被占用，请选择其他端口。"

stage=$(mktemp -d /usr/local/lib/.xray-reality.XXXXXXXX)
created_bin_dir=0
created_config_dir=0
created_unit=0
created_sysctl=0
changed_congestion=0
changed_qdisc=0
installation_complete=0

cleanup() {
    local status=$?
    trap - EXIT
    if (( status != 0 && ! installation_complete )); then
        set +e
        if (( created_unit )); then
            systemctl disable --now "$SERVICE" >/dev/null 2>&1
            rm -f -- "$UNIT_PATH"
            systemctl daemon-reload
            systemctl reset-failed "$SERVICE" >/dev/null 2>&1
        fi
        if (( created_config_dir )); then
            rm -f -- "$CONFIG_DIR/config.json" "$CONFIG_DIR/client-uri.txt"
            rmdir -- "$CONFIG_DIR"
        fi
        if (( created_bin_dir )); then
            rm -f -- "$BIN_DIR/xray"
            rmdir -- "$BIN_DIR"
        fi
        if (( created_sysctl )); then
            rm -f -- "$SYSCTL_PATH"
        fi
        if (( changed_congestion )) && [[ $(sysctl -n net.ipv4.tcp_congestion_control) != "$previous_congestion" ]]; then
            sysctl -q -w "net.ipv4.tcp_congestion_control=$previous_congestion"
        fi
        if (( changed_qdisc )) && [[ $(sysctl -n net.core.default_qdisc) != "$previous_qdisc" ]]; then
            sysctl -q -w "net.core.default_qdisc=$previous_qdisc"
        fi
    fi
    rm -rf -- "$stage"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '检查服务器到 %s 的 TLS 1.3 和 HTTP/2 握手。\n' "$REALITY_HOST"
if ! timeout 15s openssl s_client -connect "$REALITY_HOST:443" \
        -servername "$REALITY_HOST" -verify_hostname "$REALITY_HOST" \
        -verify_return_error -tls1_3 -alpn h2 </dev/null >"$stage/handshake.log" 2>&1; then
    tail -n 12 "$stage/handshake.log" >&2
    die "服务器无法与 $REALITY_HOST 完成通过证书验证的 TLS 1.3 握手。"
fi
grep -Fxq 'ALPN protocol: h2' "$stage/handshake.log" || die "$REALITY_HOST 未协商 HTTP/2。"

printf '下载并校验 Xray-core %s。\n' "$XRAY_VERSION"
curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --retry 3 --connect-timeout 15 --max-time 120 \
    --output "$stage/$asset" "https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$asset"
printf '%s  %s\n' "$sha256" "$stage/$asset" | sha256sum --check --status || die '安装包 SHA-256 校验失败。'
unzip -p "$stage/$asset" xray >"$stage/xray"
chmod 0755 "$stage/xray"

uuid=$("$stage/xray" uuid)
key_pair=$("$stage/xray" x25519)
private_key=$(awk '$1 == "PrivateKey:" {print $2}' <<<"$key_pair")
public_key=$(awk '$1 == "Password" && $2 == "(PublicKey):" {print $3}' <<<"$key_pair")
short_id=$(openssl rand -hex 8)
[[ $uuid =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]] || die '生成 UUID 失败。'
[[ $private_key =~ ^[A-Za-z0-9_-]{43}$ && $public_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die '生成 REALITY 密钥失败。'
[[ $short_id =~ ^[0-9a-f]{16}$ ]] || die '生成 REALITY Short ID 失败。'

cat >"$stage/config.json" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "port": $port,
      "protocol": "vless",
      "settings": {
        "clients": [{"id": "$uuid", "flow": "$FLOW"}],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "sockopt": {
          "tcpKeepAliveIdle": 30,
          "tcpKeepAliveInterval": 15
        },
        "realitySettings": {
          "show": false,
          "target": "$REALITY_HOST:443",
          "serverNames": ["$REALITY_HOST"],
          "privateKey": "$private_key",
          "shortIds": ["$short_id"],
          "xver": 0
        }
      }
    }
  ],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
EOF

printf 'vless://%s@%s:%s?encryption=none&type=tcp&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&flow=%s#%s\n' \
    "$uuid" "$url_host" "$port" "$REALITY_HOST" "$public_key" "$short_id" "$FLOW" "$node_name" >"$stage/client-uri.txt"
unset key_pair private_key public_key uuid short_id
"$stage/xray" run -test -config "$stage/config.json"

cat >"$stage/$SERVICE" <<'EOF'
[Unit]
Description=Xray VLESS with REALITY
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
DynamicUser=yes
LoadCredential=config.json:/etc/xray-reality/config.json
ExecStart=/usr/local/lib/xray-reality/xray run -config ${CREDENTIALS_DIRECTORY}/config.json
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
Restart=on-failure
RestartSec=2s

[Install]
WantedBy=multi-user.target
EOF

mkdir -m 0755 -- "$BIN_DIR"
created_bin_dir=1
mkdir -m 0700 -- "$CONFIG_DIR"
created_config_dir=1
install -m 0755 -- "$stage/xray" "$BIN_DIR/xray"
install -m 0600 -- "$stage/config.json" "$stage/client-uri.txt" "$CONFIG_DIR/"
created_unit=1
install -m 0644 -- "$stage/$SERVICE" "$UNIT_PATH"

printf '启用 BBR 和默认 FQ 队列。\n'
previous_congestion=$(sysctl -n net.ipv4.tcp_congestion_control) || die '无法读取 TCP 拥塞控制参数。'
previous_qdisc=$(sysctl -n net.core.default_qdisc) || die '无法读取默认队列参数。'
if [[ $previous_congestion != bbr ]]; then
    modprobe -q tcp_bbr || true
    changed_congestion=1
    sysctl -q -w net.ipv4.tcp_congestion_control=bbr || die '无法启用 BBR，请检查 VPS 内核和权限。'
fi
if [[ $previous_qdisc != fq ]]; then
    modprobe -q sch_fq || true
    changed_qdisc=1
    sysctl -q -w net.core.default_qdisc=fq || die '无法启用默认 FQ 队列，请检查 VPS 内核和权限。'
fi
[[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr && $(sysctl -n net.core.default_qdisc) == fq ]] \
    || die 'BBR 或默认 FQ 队列未生效。'
cat >"$stage/bbr-fq.conf" <<'EOF'
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
EOF
created_sysctl=1
install -m 0644 -- "$stage/bbr-fq.conf" "$SYSCTL_PATH"

systemctl daemon-reload
if ! systemctl enable --now "$SERVICE"; then
    journalctl -u "$SERVICE" -n 20 --no-pager >&2 || true
    die 'Xray 服务启动失败。'
fi

for (( attempt = 1; attempt <= 10; attempt++ )); do
    pid=$(systemctl show --property=MainPID --value "$SERVICE")
    listeners=$(ss -H -ltnp "sport = :$port")
    if [[ $pid =~ ^[1-9][0-9]*$ && $listeners == *"pid=$pid,"* ]] && systemctl is-active --quiet "$SERVICE"; then
        installation_complete=1
        if ! apply_fq_to_default_routes; then
            printf '提示：无法确定当前默认出口网卡，系统默认 FQ 已配置。\n' >&2
        fi
        printf '\nXray-core %s 已启动并监听 TCP %s。握手域名为 %s。\n' "$XRAY_VERSION" "$port" "$REALITY_HOST"
        printf '已启用 BBR 和默认 FQ，配置已写入 %s。\n' "$SYSCTL_PATH"
        printf '读取客户端导入链接：sudo cat %s/client-uri.txt\n' "$CONFIG_DIR"
        printf '如有防火墙或云安全组，请允许 TCP %s 入站。\n' "$port"
        exit 0
    fi
    sleep 1
done

journalctl -u "$SERVICE" -n 20 --no-pager >&2 || true
die "Xray 未能监听 TCP $port。"
