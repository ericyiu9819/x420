#!/usr/bin/env bash
# VLESS / XTLS Vision / REALITY，单节点、无面板。请在目标 Linux VPS 上运行。
# 先执行 bash vless-reality.sh --check。--auto 会部署服务并在兼容的主机上重启。
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077
unset CDPATH PYTHONPATH PYTHONHOME SSL_CERT_FILE SSL_CERT_DIR CURL_CA_BUNDLE
unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
usage() {
  cat <<'HELP'
用法
  sudo bash vless-reality.sh --auto             部署或复用节点，切换 6.1.195-speed，自动重启
  sudo bash vless-reality.sh --check-kernel     只读检查内核切换条件
  sudo bash vless-reality.sh --restore-kernel   取消本脚本的内核续启，运行 speed 时重启回 Debian
  bash vless-reality.sh --check                 只读预检，不写系统配置
  sudo bash vless-reality.sh --install          首次部署，默认启用 BBR，优先使用 fq
  sudo bash vless-reality.sh --install --no-optimize  仅部署节点，不调优主机
  bash vless-reality.sh --check-tcp             只读检查内核、算法、出口队列和建议
  bash vless-reality.sh --check-tcp --sample 20 观察 20 秒已有 443 连接，无主动测速
  sudo bash vless-reality.sh --optimize         在现有 VPS 上独立应用同一调优策略
  sudo bash vless-reality.sh --restore-tcp      仅撤销本脚本的 TCP 调整
  sudo bash vless-reality.sh --verify           校验文件、服务及本机代理链路
  sudo bash vless-reality.sh --link             显示敏感链接，节点名为公网入口 IP
  sudo bash vless-reality.sh --rollback         备份凭据并撤销本脚本创建的服务

--auto 仅适用于专用 Debian 12 amd64 KVM、BIOS、GRUB、单块 VirtIO 磁盘、
ext4 直接分区、VirtIO 网卡、IPv4 默认路由和 ssh.service。需有控制台恢复入口。
首次部署验证成功后立即重启，SSH 和代理会中断。原内核保留。已运行 speed 不再重启。
已有本脚本的节点时 --auto 不接受配置参数，不改链接。卸载前请先 --restore-kernel。

预检和首次部署可追加
  --target 域名       只测试指定的 HTTPS 主机，不含协议、端口或路径
  --public-ip IP      指定客户端连接的公网 IPv4 或 IPv6，IPv6 不加方括号
  --bind-ip IP        只绑定本机的指定网卡地址，适用于多网卡或一对一 NAT
  --public-port 端口  NAT 的外部 TCP 端口，必须已经映射到本机 443

不带参数时仅预检。不覆盖已有 Xray，不修改 SSH、防火墙、路由或系统代理。
要求 Linux x86_64/arm64、systemd >= 247、Python >= 3.8、curl 支持 HTTP/2 和 TLS 1.3。
安装时可能从系统已配置的软件仓库补齐基础工具，不运行远程安装脚本。
--install 会监听所选地址的 TCP 443。默认调优影响整台 VPS，先备份再持久化。
遇到不支持的功能、现有管理策略或复杂队列时保留对应设置。不会替换在线队列或重启网卡。
--install --optimize 兼容旧版。--check 和 --check-tcp 都不会修改系统。
--rollback 同时撤销本脚本管理的 TCP 设置。只想恢复网络参数请使用 --restore-tcp。
HELP
}
fail() { printf '错误：%s\n' "$*" >&2; exit 1; }
if [[ $# -eq 0 ]]; then set -- --check; fi
auto_kernel=0
if [[ $1 == --auto ]]; then
  (( EUID == 0 )) || fail '--auto 需要 root。'
  auto_kernel=1
  if [[ -e /etc/xray-vision/installed.json ]]; then
    (( $# == 1 )) || fail '已有节点，请直接使用 --auto，不需要再次指定参数。'
  else
    set -- --install "${@:2}"
  fi
  printf '%s\n' '自动模式会在兼容主机上更换内核并重启，SSH 和代理可能短暂中断。' >&2
fi
case "$1" in
  --help|-h) usage; exit 0 ;;
  --auto|--check-kernel|--restore-kernel|--install|--check|--verify|--link|--rollback|--check-tcp|--optimize|--restore-tcp) action=$1 ;;
  *) usage >&2; exit 2 ;;
esac
[[ $(uname -s) == Linux ]] || fail '请把脚本上传到 Linux VPS，不要在本地 macOS 或 Windows 上部署。'
if [[ $action != --check && $action != --check-tcp && $EUID -ne 0 ]]; then fail '此操作需要 root。请使用 sudo bash 运行。'; fi
if [[ $action == --install || $action == --check ]]; then
  validate_options() {
    local profile=''
    while (( $# )); do
      case "$1" in
        --optimize|--no-optimize)
          [[ $action == --install ]] || fail '要预览调优建议，请单独使用 --check-tcp。'
          [[ -z $profile || $profile == "$1" ]] || fail '不能同时指定开启和关闭 TCP 调优。'
          profile=$1
          [[ $profile != --no-optimize ]] || tune=0
          shift ;;
        --public-ip|--bind-ip|--target|--public-port)
          [[ $# -ge 2 && -n $2 && $2 != -* ]] || fail "缺少 $1 的取值。"
          shift 2 ;;
        *) fail "未识别的参数 $1。请查看 --help。" ;;
      esac
    done
  }
  tune=1
  validate_options "${@:2}"
  (( !auto_kernel || tune )) || fail "自动内核模式不能禁用调优。"
  if [[ $action == --install && $tune == 1 ]]; then
    printf '%s\n' '默认调优会更改整台主机的 TCP 默认设置。仅部署节点请使用 --install --no-optimize。' >&2
  fi
  [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null || fail '仅支持由 systemd 管理的 Linux 主机。'
  case "$(uname -m)" in x86_64|aarch64|arm64) ;; *) fail '当前仅支持 x86_64 和 ARM64。';; esac
  sdversion=$(systemctl --version | awk 'NR==1 {print $2}')
  [[ $sdversion =~ ^[0-9]+$ ]] && ((sdversion >= 247)) || fail '本脚本的 LoadCredential 功能需要 systemd 247 或更高版本。'
  if [[ -r /etc/os-release ]]; then
    # 只取操作系统 ID，不执行配置文件。
    distro=$(awk -F= '$1=="ID" {gsub(/"/, "", $2); print $2; exit}' /etc/os-release)
    awk -F= '$1=="PRETTY_NAME" {print "OS " substr($0,13)}' /etc/os-release
  else distro=unknown; fi
  printf '内核 %s  架构 %s  systemd %s\n' "$(uname -r)" "$(uname -m)" "$sdversion"
  if command -v systemd-detect-virt >/dev/null; then
    printf '虚拟化环境 '; systemd-detect-virt || true
  fi
  if [[ $action == --install ]]; then
    # 即使最小化系统尚未安装 ss，也先通过 /proc 排除已有监听。
    for table in /proc/net/tcp /proc/net/tcp6; do
      if [[ -r $table ]] && awk '$2 ~ /:01BB$/ && $4=="0A" {found=1} END {exit !found}' "$table"; then
        if command -v ss >/dev/null; then ss -H -lntp 'sport = :443' >&2 || true; fi
        fail 'TCP 443 已占用，不会停止已有服务。已部署过可使用 --verify 或 --link。'
      fi
    done
    for path in /etc/xray-vision /usr/local/bin/xray-vision /etc/systemd/system/xray-vision.service \
                /etc/xray /usr/local/etc/xray /etc/systemd/system/xray.service /usr/local/bin/xray /usr/bin/xray; do
      [[ ! -e $path && ! -L $path ]] || fail "发现 $path，拒绝覆盖。已部署过可使用 --verify 或 --link。"
    done
  fi
  # 仅安装缺失的工具。检查模式、回滚、读取链接都不调用包管理器。
  missing=()
  [[ -x /usr/bin/python3 ]] || missing+=(python3)
  command -v curl >/dev/null || missing+=(curl)
  if ! command -v ss >/dev/null || ! command -v ip >/dev/null; then missing+=(iproute2); fi
  if [[ ! -s /etc/ssl/certs/ca-certificates.crt && ! -s /etc/pki/tls/certs/ca-bundle.crt && ! -s /etc/ssl/cert.pem ]]; then
    missing+=(ca-certificates)
  fi
  if (( ${#missing[@]} )); then
    printf '缺少基础工具或证书包 %s\n' "${missing[*]}" >&2
    [[ $action == --install ]] || fail '预检不会安装依赖。可先补齐工具，或在支持的发行版使用 --install。'
    case "$distro" in
      debian|ubuntu)
        (umask 022; export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
         apt-get update && apt-get install -y --no-remove --no-install-recommends "${missing[@]}") ;;
      rocky|almalinux|rhel|centos|fedora)
        (umask 022; dnf -y install "${missing[@]/iproute2/iproute}") ;;
      arch)
        (umask 022; pacman -S --needed --noconfirm "${missing[@]/python3/python}") ;;
      *) fail '请通过本发行版的官方仓库安装上述工具后重新运行。' ;;
    esac
  fi
fi
[[ -x /usr/bin/python3 ]] || fail '需要 /usr/bin/python3。'
# Python 仅使用标准库。隔离当前目录和用户包，凭据不经过 shell 参数或环境变量。
export X420_AUTO="$auto_kernel"
exec /usr/bin/python3 -I -B -X utf8 - "$@" <<'PY_MAIN'
import sys
if sys.version_info < (3, 8):
    sys.exit("需要 Python 3.8 或更高版本。")
import argparse, contextlib, fcntl, hashlib, io, ipaddress, json, os, platform, statistics
import re, secrets, signal, socket, stat, subprocess, tarfile, tempfile, time, uuid, zipfile
from pathlib import Path
from urllib.parse import urlsplit, parse_qs, urlencode

VERSION = "v26.12.22"
# GitHub 官方发行包的 SHA-256，升级时版本与两个摘要必须一起复核。
BUILDS = {
    "x86_64": ("64", "70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e"),
    "aarch64": ("arm64-v8a", "8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6"),
}
CANDIDATES = ("www.apple.com", "www.microsoft.com", "www.icloud.com", "www.oracle.com", "www.ibm.com")
BASE = Path("/etc/xray-vision")
BIN = Path("/usr/local/bin/xray-vision")
SERVICE = "xray-vision.service"
UNIT = Path("/etc/systemd/system") / SERVICE
CONFIG, LINK, MANIFEST = BASE/"server.json", BASE/"vless.txt", BASE/"installed.json"
FILES = (CONFIG, LINK, BIN, UNIT)
FLOW = "xtls-rprx-vision"
CURL = ["curl", "-q", "--noproxy", "*", "--proto", "=https", "--proto-redir", "=https",
        "-sS", "--connect-timeout", "6"]
UNIT_TEXT = """[Unit]
Description=Xray VLESS REALITY Vision
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
User=xray-vision
LoadCredential=server.json:/etc/xray-vision/server.json
ExecStart=/usr/local/bin/xray-vision run -c ${CREDENTIALS_DIRECTORY}/server.json
Restart=on-failure
RestartSec=5s
RestartPreventExitStatus=23
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectSystem=strict
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictSUIDSGID=yes
LockPersonality=yes
UMask=0077
LimitCORE=0

[Install]
WantedBy=multi-user.target
"""

class Problem(Exception):
    pass

def require(ok, message):
    if not ok:
        raise Problem(message)

def info(message):
    print(message, file=sys.stderr, flush=True)

def run(args, timeout=20, check=True, data=None):
    # 不向控制台转储子进程输出，避免配置错误时意外泄露密钥。
    try:
        proc = subprocess.run(args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              timeout=timeout, check=False)
    except subprocess.TimeoutExpired:
        raise Problem("{} 超时".format(Path(args[0]).name))
    if check and proc.returncode:
        raise Problem("{} 执行失败，退出码 {}".format(Path(args[0]).name, proc.returncode))
    return proc

def output(*args):
    return run(args).stdout.decode("utf-8", "replace").strip()

def exists(path):
    return os.path.lexists(path)

def is_public(ip):
    return ip.is_global and not (ip.is_multicast or ip.is_loopback or ip.is_link_local or
                                   ip.is_reserved or ip.is_unspecified or getattr(ip, "ipv4_mapped", None))

def parse_ip(value):
    require(isinstance(value, str) and "%" not in value, "IP 地址格式无效。")
    try:
        return ipaddress.ip_address(value)
    except ValueError:
        raise Problem("IP 地址格式无效，请使用不带方括号的 IPv4 或 IPv6。")

def endpoint(ip):
    return "[{}]".format(ip) if ":" in str(ip) else str(ip)

def addresses():
    result = set()
    for interface in json.loads(output("ip", "-j", "address", "show", "up")):
        for rec in interface.get("addr_info", []):
            if rec.get("scope") != "global" or any(rec.get(k) for k in ("temporary", "deprecated", "tentative", "dadfailed")):
                continue
            ip = parse_ip(rec["local"])
            if not (ip.is_loopback or ip.is_multicast or ip.is_link_local or ip.is_unspecified):
                result.add(ip)
    return result

def choose_address(local, public_arg, bind_arg):
    public = parse_ip(public_arg) if public_arg else None
    bind = parse_ip(bind_arg) if bind_arg else None
    if bind:
        require(bind in local, "--bind-ip 必须是当前已启用网卡的稳定地址。")
    if public:
        require(is_public(public), "--public-ip 必须是有效的公网单播 IP。")
        if not bind:
            if public in local:
                bind = public
            else:
                raise Problem("公网地址未直接配置在网卡上。请核对 NAT，并同时指定 --public-ip 和 --bind-ip。")
    elif bind:
        require(is_public(bind), "内网监听地址还需指定 NAT 的 --public-ip。")
        public = bind
    else:
        v4 = [a for a in local if a.version == 4 and is_public(a)]
        v6 = [a for a in local if a.version == 6 and is_public(a)]
        choices = v4 or v6
        require(len(choices) == 1, "无法唯一确定公网入口。多 IP 请用 --bind-ip，NAT 请同时提供 --public-ip 和 --bind-ip。")
        bind = public = choices[0]
    return str(bind), str(public)

def free_port():
    listeners = output("ss", "-H", "-lntp", "sport = :443")
    if listeners:
        info(listeners)
        raise Problem("TCP 443 正在监听，未停止任何服务。")
    info("TCP 443 当前未发现监听。")

def conflicts():
    for path in (BASE, BIN, UNIT, Path("/etc/xray"), Path("/usr/local/etc/xray"),
                 Path("/usr/local/bin/xray"), Path("/usr/bin/xray"),
                 Path(str(UNIT)+".d"), UNIT.parent/"multi-user.target.wants"/SERVICE):
        require(not exists(path), "已有 {}，请先检查，脚本不会覆盖。".format(path))
    for name in (SERVICE, "xray.service"):
        result = run(["systemctl", "show", "--property=LoadState", "--value", name], check=False)
        require(result.returncode in (0, 4) and result.stdout.strip() == b"not-found",
                "发现现有 {} 或无法确认单元状态，已停止。".format(name))

def valid_name(name):
    domain = name.lower().rstrip(".")
    label = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    require(len(domain) <= 253 and re.fullmatch(r"(?:" + label + r"\.)+[a-z]{2,63}", domain),
            "目标必须是单个有效域名，不含协议、路径或端口。")
    return domain

def timeout_dns(_signum, _frame):
    raise Problem("DNS 解析超时")

def resolve(name, excluded):
    # 排除私网、保留地址及本机地址。探测和服务端使用同一个已验证的地址。
    previous = signal.signal(signal.SIGALRM, timeout_dns)
    signal.alarm(7)
    try:
        records = socket.getaddrinfo(name, 443, type=socket.SOCK_STREAM)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, previous)
    results = {}
    for record in records:
        addr = parse_ip(record[4][0])
        if is_public(addr) and addr not in excluded:
            results.setdefault(addr.version, str(addr))
    require(results, "未解析到可用的外部公网地址")
    return list(results.values())

def probe(name, addr, via=None):
    # 强制直连并校验证书。无 -k，拒绝跳转，要求两端均支持 h2。
    how = (["--connect-to", "{}:443:127.0.0.1:{}".format(name, via)] if via else
           ["--resolve", "{}:443:{}".format(name, endpoint(addr))])
    cmd = CURL + ["--tlsv1.3", "--tls-max", "1.3", "--http2", "-I", "--max-time", "13",
                  "-o", "/dev/null", "-w", "%{http_version} %{http_code} %{time_appconnect}"] + how
    p = run(cmd + ["https://"+name+"/"], check=False, timeout=16)
    reasons = {4: "curl 后端不支持所需功能", 6: "DNS 解析失败", 7: "连接失败",
               28: "连接或请求超时", 35: "TLS 握手失败", 60: "证书或系统时间异常"}
    require(p.returncode == 0, "curl 错误码 {} {}".format(p.returncode, reasons.get(p.returncode, "")))
    version, code, seconds = p.stdout.decode("ascii").strip().split()
    require(version in ("2", "2.0"), "未协商 HTTP/2")
    require(200 <= int(code) < 300, "HTTP "+code)
    return float(seconds) * 1000

def candidates(preferred, excluded):
    passed = []
    for name in ([valid_name(preferred)] if preferred else CANDIDATES):
        try:
            for addr in resolve(name, excluded):
                try:
                    times = [probe(name, addr) for _ in range(2)]
                    info("  {}  TLS 1.3 / h2  两次握手 {:.0f}、{:.0f} ms".format(name, *times))
                    passed.append((max(times), name, addr))
                    break
                except Problem as err:
                    info("  {}  IPv{}  {}".format(name, parse_ip(addr).version, err))
        except (OSError, Problem) as err:
            info("  {}  {}".format(name, err))
    require(passed, "没有通过两次 HTTPS 验证的目标。请排查时间、DNS、CA、出口或用 --target 指定其他主机。")
    return sorted(passed)

def preflight(opts):
    free_port()
    conflicts()
    require("HTTP2" in output("curl", "--version").split(), "curl 未启用 HTTP/2，请安装本发行版支持 HTTP/2 的 curl。")
    local = addresses()
    info("稳定网卡地址数量 {}".format(len(local)))
    bind, public = choose_address(local, opts.public_ip, opts.bind_ip)
    info("拟监听 {}:443，客户端入口 {}:{}".format(endpoint(bind), endpoint(public), opts.public_port))
    if ":" in public:
        info("入口是 IPv6，客户端网络需要具备 IPv6 连通性。")
    if bind != public or opts.public_port != 443:
        info("请确认公网端口已映射到上述本机地址的 TCP 443。")
    choices = candidates(opts.target, local | {parse_ip(public)})
    info("首选目标 {}。公网入站可达性须从客户端验证。".format(choices[0][1]))
    return bind, public, choices

def download():
    arch = platform.machine()
    build, digest = BUILDS["aarch64" if arch == "arm64" else arch]
    url = "https://github.com/XTLS/Xray-core/releases/download/{}/Xray-linux-{}.zip".format(VERSION, build)
    info("正在下载官方 Xray {} 并核对 SHA-256…".format(VERSION))
    p = run(CURL + ["-fL", "--retry", "2", "--max-time", "100", "--max-filesize", "83886080", url],
            timeout=325, check=False)
    require(not p.returncode, "下载失败，curl 错误码 {}。检查 GitHub 访问及系统 CA。".format(p.returncode))
    require(hashlib.sha256(p.stdout).hexdigest() == digest, "官方包摘要不匹配，未执行该文件。")
    with zipfile.ZipFile(io.BytesIO(p.stdout)) as z:
        require(0 < z.getinfo("xray").file_size <= 128*1024*1024, "发行包未包含预期大小的 xray。")
        return z.read("xray")

def keypair():
    keys = output(str(BIN), "x25519")
    priv = re.search(r"(?m)^PrivateKey:\s*([A-Za-z0-9_-]{43})$", keys)
    pub = re.search(r"(?m)^Password \(PublicKey\):\s*([A-Za-z0-9_-]{43})$", keys)
    require(priv and pub and priv[1] != pub[1], "无法读取当前版本的 REALITY 密钥对。")
    return priv[1], pub[1]

def name_by_ip(link):
    # NAT 使用客户端连接的公网地址。IPv6 名称不带方括号。
    parts = urlsplit(link)
    return parts._replace(fragment=str(parse_ip(parts.hostname))).geturl()

def build_config(bind, public, port, name, addr):
    private, password = keypair()
    identity = str(uuid.uuid4())
    sid = secrets.token_hex(8)
    reality = {"target": endpoint(addr)+":443", "serverNames": [name],
               "privateKey": private, "shortIds": [sid], "show": False}
    # 仅限制未通过 REALITY 认证的回落连接，不能代替总流量监控。
    for direction in ("Upload", "Download"):
        rate = 262144 + secrets.randbelow(524288)
        reality["limitFallback"+direction] = {"afterBytes": 4194304 + secrets.randbelow(4194304),
            "bytesPerSec": rate, "burstBytesPerSec": 2*rate}
    inbound = {"listen": bind, "port": 443, "protocol": "vless",
               "settings": {"clients": [{"id": identity, "flow": FLOW}], "decryption": "none"},
               "streamSettings": {"method": "raw", "security": "reality", "realitySettings": reality}}
    config = {"log": {"loglevel": "warning", "access": "none"}, "inbounds": [inbound],
              "outbounds": [{"protocol": "freedom"}]}
    query = urlencode({"encryption": "none", "security": "reality", "type": "tcp", "flow": FLOW,
                       "sni": name, "fp": "chrome", "pbk": password, "sid": sid})
    link = "vless://{}@{}:{}?{}".format(identity, endpoint(public), port, query)
    return config, name_by_ip(link)

def test_config(config):
    p = run([str(BIN), "run", "-test", "-format", "json", "-c", "stdin:"],
            data=json.dumps(config).encode(), check=False)
    require(not p.returncode, "Xray 配置自检失败，已隐藏可能包含凭据的错误内容。")

def client_config(config, link, port):
    # 从最终链接反向读取节点参数。仅测试时将公网入口替换为本机实际监听地址，兼容 NAT。
    inbound = config["inbounds"][0]
    reality = inbound["streamSettings"]["realitySettings"]
    u = urlsplit(link)
    q = {k: v[0] for k, v in parse_qs(u.query, strict_parsing=True).items()}
    require(u.scheme == "vless" and u.port and is_public(parse_ip(u.hostname)) and
            q["security"] == "reality" and q["type"] == "tcp" and q["flow"] == FLOW and
            q["sni"] in reality["serverNames"] and q["sid"] in reality["shortIds"] and
            u.username == inbound["settings"]["clients"][0]["id"], "分享链接与服务端配置不匹配。")
    addr = urlsplit("//"+reality["target"]).hostname
    dest = {"protocol": "vless", "settings": {"address": inbound["listen"], "port": inbound["port"],
            "id": u.username, "encryption": q["encryption"], "flow": q["flow"]},
            "streamSettings": {"method": "raw", "security": q["security"], "realitySettings": {
                "serverName": q["sni"], "fingerprint": q["fp"], "password": q["pbk"], "shortId": q["sid"]}}}
    local = {"listen": "127.0.0.1", "port": port, "protocol": "tunnel",
             "settings": {"allowedNetwork": "tcp", "rewriteAddress": addr, "rewritePort": 443}}
    return {"log": {"loglevel": "none"}, "inbounds": [local], "outbounds": [dest]}, q["sni"], addr

def self_test(config, link):
    # 临时端口只绑定回环且只转发到已选的单一 HTTPS 地址，不开放公共 SOCKS。
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    client, name, addr = client_config(config, link, port)
    test_config(client)
    with subprocess.Popen([str(BIN), "run", "-format", "json", "-c", "stdin:"],
                          stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as child:
        try:
            child.stdin.write(json.dumps(client).encode())
            child.stdin.close()
            for i in range(3):
                time.sleep(0.45 + i)
                require(child.poll() is None, "临时验证客户端未能启动。")
                try:
                    probe(name, addr, via=port)
                    require(child.poll() is None, "临时验证客户端提前退出。")
                    info("本机 VLESS / REALITY / Vision 握手与 HTTPS 转发验证通过。")
                    return
                except Problem as err:
                    if i == 2:
                        raise Problem("本机端到端测试失败，{}。请检查目标站和服务器出站网络。".format(err))
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=4)
                except subprocess.TimeoutExpired:
                    child.kill()

def checked_service():
    require(output("systemctl", "show", "-p", "FragmentPath", "--value", SERVICE) == str(UNIT),
            "systemd 实际加载的单元文件与预期不符。")
    # 保留发行版对所有服务生效的全局策略，例如 Fedora 的 service.d 超时策略。
    drops = output("systemctl", "show", "-p", "DropInPaths", "--value", SERVICE).split()
    require(all(Path(p).parent.name == "service.d" for p in drops),
            "检测到此服务专用的 systemd 覆盖文件，请先检查 systemctl cat xray-vision。")

def running():
    for _ in range(25):
        pid = output("systemctl", "show", "--property=MainPID", "--value", SERVICE)
        listener = output("ss", "-H", "-lntp", "sport = :443")
        if pid.isdigit() and int(pid) and ("pid="+pid+",") in listener:
            return
        time.sleep(0.2)
    raise Problem("服务没有成功监听 443。请检查 journalctl -u xray-vision -n 30 及 SELinux 日志。")

def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()

def hashes():
    return {str(p): sha(p) for p in FILES}

def read_managed():
    require(BASE.is_dir() and not BASE.is_symlink() and BASE.stat().st_uid == 0 and
            stat.S_IMODE(BASE.stat().st_mode) == 0o700, "没有找到本脚本管理的安全配置目录。")
    for p in FILES + (MANIFEST,):
        require(p.is_file() and not p.is_symlink() and p.stat().st_uid == 0 and
                stat.S_IMODE(p.stat().st_mode) == (0o755 if p == BIN else 0o644 if p == UNIT else 0o600),
                "缺失文件、属主或权限不符，已停止。请检查 {}".format(p))
    record = json.loads(MANIFEST.read_text())
    require(record.get("service") == SERVICE and record.get("hashes") == hashes(),
            "部署文件已被修改，拒绝自动操作。请先核对配置及备份。")
    return json.loads(CONFIG.read_text()), LINK.read_text().strip()

# 主机调优只设置拥塞控制与默认队列，保留在线队列及管理员策略。
CC = "net.ipv4.tcp_congestion_control"
QD = "net.core.default_qdisc"
AVAILABLE = "net.ipv4.tcp_available_congestion_control"
ALLOWED = "net.ipv4.tcp_allowed_congestion_control"
DESIRED = {CC: "bbr", QD: "fq"}
TCP_STATE = Path("/etc/.xray-vision-tcp.json")
TCP_CONF = Path("/etc/sysctl.d/99-zz-xray-vision-tcp.conf")
TCP_DIRS = (Path("/etc/sysctl.d"), Path("/run/sysctl.d"), Path("/usr/local/lib/sysctl.d"),
            Path("/usr/lib/sysctl.d"), Path("/lib/sysctl.d"))
PROC_SYS = Path("/proc/sys")

def tcp_read(key):
    return (PROC_SYS / key.replace(".", "/")).read_text().strip()

def tcp_write(key, value):
    require(key in (CC, QD, ALLOWED) and re.fullmatch(r"[a-zA-Z0-9_ -]+", value),
            "无效的 TCP 恢复值。")
    # 不执行 sysctl --system 或 sysctl -p，避免重新加载无关网络配置。
    with (PROC_SYS / key.replace(".", "/")).open("w") as f:
        f.write(value+"\n")
    actual = tcp_read(key)
    ok = set(actual.split()) == set(value.split()) if key == ALLOWED else actual == value
    require(ok, "{} 写入后读回不一致。".format(key))

def optional(*args):
    try:
        return output(*args)
    except (OSError, Problem):
        return ""

def module_support(module, symbol):
    if Path("/sys/module", module).is_dir():
        return True
    if optional("modinfo", "-F", "filename", module):
        return True
    # 一些精简镜像没有 modinfo。仅把明确内建的功能识别为支持。
    try:
        config = Path("/boot/config-"+platform.release()).read_text()
        return "CONFIG_"+symbol+"=y" in config.splitlines()
    except OSError:
        return False

def tcp_policy():
    # 保留本地管理员配置。仅允许在常见的发行版出厂默认值上叠加本脚本的配置。
    blocked = set()
    paths = {TCP_CONF.parent.parent/"sysctl.conf"}
    for folder in TCP_DIRS:
        if not folder.exists():
            continue
        for p in folder.glob("*.conf"):
            if p.name == TCP_CONF.name and p != TCP_CONF:
                return {CC, QD}
            if p != TCP_CONF:
                paths.add(p)
    for p in paths:
        if not p.is_file():
            continue
        try:
            for line in p.read_text(errors="replace").splitlines():
                raw_key, _, raw_val = re.split(r"[#;]", line, 1)[0].partition("=")
                key = raw_key.strip().lstrip("-").strip().replace("/", ".")
                if key in (CC, QD, ALLOWED):
                    if p.parent in (Path("/usr/lib/sysctl.d"), Path("/lib/sysctl.d")):
                        defaults = {CC: ("cubic", "reno"), QD: ("pfifo_fast", "fq_codel")}
                        if raw_val.strip() in defaults.get(key, ()) and p.name < TCP_CONF.name:
                            continue
                    blocked.add(CC if key == ALLOWED else key)
        except OSError:
            info("无法核对已有配置 {}，保留原值。".format(p))
            return {CC, QD}
    return blocked

def tcp_interfaces(default):
    # 不猜网卡名，不向外部地址发包。多出口、复杂路由和不明队列均不切换默认 qdisc。
    try:
        routes = []
        for family in ("-4", "-6"):
            routes += json.loads(output("ip", "-j", family, "route", "show", "default"))
        if not routes or any("dev" not in r or r.get("nexthops") for r in routes):
            info("没有可唯一判断的默认出口，跳过默认队列调整。")
            return False
        devices = sorted({r["dev"] for r in routes})
        eligible = len(devices) == 1
        for dev in devices:
            require(re.fullmatch(r"[a-zA-Z0-9_.:-]{1,15}", dev), "网卡名无法安全识别。")
            links = json.loads(output("ip", "-j", "link", "show", "dev", dev))
            mtu = links[0].get("mtu", "?")
            queues = json.loads(output("tc", "-j", "qdisc", "show", "dev", dev))
            types = [q.get("kind", "?") for q in queues]
            info("默认出口 {}  MTU {}  实际队列 {}".format(dev, mtu, ", ".join(sorted(set(types))) or "未知"))
            # 单队列或 mq 的所有叶队列都需要与系统原默认值匹配。
            roots = [q.get("kind") for q in queues if q.get("root")]
            simple = (roots == [default] and len(queues) == 1)
            multi = (roots == ["mq"] and types.count("mq") == 1 and
                     set(types) == {"mq", default})
            eligible &= (simple or multi) and all(q.get("handle") in ("0:", "0:0") for q in queues)
            if default == "fq" and any(q not in ("mq", "fq") for q in types):
                info("提示：系统默认已为 fq，网卡当前仍有其他队列。脚本不强制切换在线队列。")
        return eligible
    except (OSError, Problem, ValueError, IndexError, KeyError, TypeError, AttributeError):
        info("无法确认出口或队列，保留队列设置。请检查 ip 和 tc 是否可用。")
        return False

def tcp_is_host():
    if Path("/.dockerenv").exists() or Path("/run/.containerenv").exists():
        return False
    try:
        p = run(["systemd-detect-virt", "--container"], check=False)
        return p.returncode == 1 and p.stdout.strip() == b"none"
    except (Problem, OSError):
        return False

def tcp_snapshot():
    current = {k: tcp_read(k) for k in (CC, AVAILABLE, ALLOWED)}
    try:
        current[QD] = tcp_read(QD)
    except FileNotFoundError:
        current[QD] = ""
    return current

def tcp_plan():
    try:
        current = tcp_snapshot()
    except (FileNotFoundError, PermissionError):
        info("内核未公开必要的 TCP 参数或读取受限，跳过调优。")
        return {}, {}
    release = platform.release()
    version = re.match(r"^(\d+)\.(\d+)", release)
    bbr = "bbr" in current[AVAILABLE].split() or module_support("tcp_bbr", "TCP_CONG_BBR")
    fq = current[QD] == "fq" or module_support("sch_fq", "NET_SCH_FQ")
    info("Linux {}  默认拥塞控制 {}  已注册算法 {}".format(release, current[CC], current[AVAILABLE]))
    info("默认队列 {}  BBR {}  fq {}".format(
        current[QD] or "不可见", "可用或可加载" if bbr else "未确认", "可用或可加载" if fq else "未确认"))
    simple = tcp_interfaces(current[QD])
    if not tcp_is_host():
        info("容器或无法确认宿主机环境，不更改内核设置。")
        return current, {}
    if not version or tuple(map(int, version.groups())) < (4, 20):
        info("无法确认内核具备较新的 TCP pacing 支持，保留原值。")
        return current, {}
    blocked = tcp_policy()
    plan = {}
    if current[CC] == "bbr":
        info("已使用 BBR，无需切换。")
    elif CC in blocked:
        info("已有拥塞控制或权限配置，保留现有策略。")
    elif not hasattr(socket, "TCP_CONGESTION"):
        info("当前 Python 无法验证 TCP 算法，保留原值。")
    elif current[CC] not in ("cubic", "reno") or not bbr:
        info("当前为其他算法或未确认 BBR 支持，保留原算法。")
    else:
        plan[CC] = "bbr"
    if current[QD] == "fq":
        info("默认队列已经是 fq。请同时查看实际队列。")
    elif (plan.get(CC, current[CC]) == "bbr" and current[QD] in ("pfifo_fast", "fq_codel")
          and QD not in blocked and simple and fq):
        plan[QD] = "fq"
    elif QD in blocked:
        info("保留管理员或发行版已有队列策略。")
    elif not fq:
        info("未确认 fq 支持，保留默认队列。")
    else:
        info("保留原队列。仅为启用 BBR 且单出口使用普通内核默认队列的主机设置 fq。")
    for key, value in plan.items():
        info("建议 {}  {} → {}".format(key, current[key], value))
    return current, plan

def tcp_resources():
    # 资源快照只用于排查瓶颈。访存上限、FD 限制均不按固定档位写入。
    proc = PROC_SYS.parent
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or "未知"
    info("当前可用逻辑 CPU 数 {}".format(cpus))
    try:
        ram = dict(re.findall(r"^(MemTotal|MemAvailable):\s+(\d+) kB", (proc/"meminfo").read_text(), re.M))
        info("系统内存 {} MiB  当前可用 {} MiB".format(int(ram["MemTotal"])//1024, int(ram["MemAvailable"])//1024))
    except (OSError, KeyError, ValueError):
        info("无法读取系统可用内存。")
    try:
        caps = [int(tcp_read("net.ipv4.tcp_"+name).split()[2]) for name in ("rmem", "wmem")]
        auto = tcp_read("net.ipv4.tcp_moderate_rcvbuf")
        info("TCP 接收 / 发送缓冲区上限 {} / {} KiB  接收自动调节 {}".format(
            caps[0]//1024, caps[1]//1024, "开启" if auto == "1" else "关闭"))
    except (OSError, ValueError, IndexError):
        info("未能读取完整 TCP 缓冲区信息。")
    if not exists(UNIT):
        return
    pid = optional("systemctl", "show", "-p", "MainPID", "--value", SERVICE)
    if not pid.isdigit() or int(pid) < 1:
        return
    try:
        base = proc/pid
        m = re.search(r"^Max open files\s+(\d+|unlimited)\s+", (base/"limits").read_text(), re.M)
        opened = sum(1 for _ in (base/"fd").iterdir())
        if m:
            info("Xray 文件描述符  已用 {}  进程软限制 {}".format(opened, m[1]))
            if m[1].isdigit() and opened >= 0.8*int(m[1]):
                info("提示：FD 占用达到软限制的 80%，请检查并发和连接释放情况。")
    except OSError:
        info("无权读取 Xray 进程资源或进程已退出，可用 sudo 重试只读检查。")

def tcp_sample(seconds):
    # 只读 socket 统计，不输出地址或凭据。只比较两个快照中都存在的连接。
    def observe():
        data = output("ss", "-HntieO", "state", "established", "sport = :443")
        rows = {}
        for line in data.splitlines():
            cookie = re.search(r"\bsk:([0-9a-fA-F]+)\b", line)
            acked = re.search(r"\bbytes_acked:(\d+)", line)
            rtt = re.search(r"\brtt:([0-9.]+)/", line)
            if cookie and acked and rtt and int(cookie[1], 16):
                limited = re.search(r"\bsndbuf_limited:(\d+)ms", line)
                remote = re.search(r"\brwnd_limited:(\d+)ms", line)
                rows[cookie[1]] = (int(acked[1]), float(rtt[1]),
                                   bool(re.search(r"(?:^|\s)bbr(?:\s|$)", line)),
                                   int(limited[1]) if limited else 0,
                                   int(remote[1]) if remote else 0)
        return rows
    info("正在观察本机 TCP 443，请在客户端保持同一下载任务。不会主动发送测速流量。")
    first = observe()
    start = time.monotonic()
    time.sleep(seconds)
    last = observe()
    elapsed = time.monotonic() - start
    keys = [k for k in first.keys() & last.keys() if last[k][0] > first[k][0]]
    if not keys:
        info("没有可比较的持续发送连接，无法评估。请在下载期间重新采样。")
        return
    mbps = sum(last[k][0]-first[k][0] for k in keys)*8/elapsed/1e6
    rtt = statistics.median(last[k][1] for k in keys)
    info("持续发送连接 {} 条，其中 BBR {} 条。合计已确认发送速率 {:.2f} Mbps，期末 RTT 中位数 {:.1f} ms。".format(
        len(keys), sum(last[k][2] for k in keys), mbps, rtt))
    local_ms, remote_ms = [sum(max(0, last[k][i]-first[k][i]) for k in keys) for i in (3, 4)]
    if local_ms:
        info("观察到本机发送缓冲受限，按连接累计 {} ms。可结合内存余量、并发和重复采样评估。".format(local_ms))
    if remote_ms:
        info("观察到对端接收窗口受限，按连接累计 {} ms。优先检查客户端接收能力。".format(remote_ms))
    if not (local_ms or remote_ms):
        info("本次未观察到窗口或发送缓冲受限计数增长，部分内核不提供这些计数。")
    info("统计范围是本机 TCP 443 的持续连接，结果受负载影响，不能视作链路带宽上限。")

def tcp_config(plan):
    lines = ["# Managed by vless-reality.sh --optimize"]
    lines += ["{} = {}".format(k, plan[k]) for k in DESIRED if k in plan]
    return ("\n".join(lines)+"\n").encode("ascii")

def tcp_create(path, data, mode, expected=None):
    # 首次发布不覆盖。旧版升级只允许替换已核对过的本脚本文件。
    fd, tmp = tempfile.mkstemp(dir=str(path.parent), prefix=".xray-tcp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fchmod(f.fileno(), mode)
            os.fsync(f.fileno())
        if expected is None:
            os.link(tmp, path)
        else:
            require(path.is_file() and not path.is_symlink() and path.read_bytes() == expected,
                    "调优文件发生变化，停止更新。")
            os.replace(tmp, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(tmp)

def tcp_record():
    require(TCP_STATE.is_file() and not TCP_STATE.is_symlink() and
            TCP_STATE.stat().st_uid == 0 and stat.S_IMODE(TCP_STATE.stat().st_mode) == 0o600,
            "TCP 备份缺失或权限异常，停止自动操作。")
    data = json.loads(TCP_STATE.read_text())
    plan, old = data["plan"], data["old"]
    require(data["format"] == "xray-vision-tcp-v1" and plan and
            all(k in DESIRED and DESIRED[k] == val for k, val in plan.items()) and
            all(old[k] in ("cubic", "reno") if k == CC else old[k] in ("pfifo_fast", "fq_codel") for k in plan)
            and re.fullmatch(r"[a-zA-Z0-9_ -]+", old[ALLOWED]), "TCP 备份内容不符合预期。")
    if exists(TCP_CONF):
        allowed = [tcp_config(plan)]
        # 旧版仅启用了 BBR 时，更新过程中可根据备份撤销尚未完成的队列切换。
        if data.get("adding_fq") is True and plan == DESIRED:
            allowed.append(tcp_config({CC: "bbr"}))
        require(TCP_CONF.is_file() and not TCP_CONF.is_symlink() and
                TCP_CONF.read_bytes() in allowed,
                "调优配置已被改动，拒绝覆盖或撤销。请检查 {}".format(TCP_CONF))
    return old, plan

def tcp_check_applied():
    old, plan = tcp_record()
    require(exists(TCP_CONF) and TCP_CONF.read_bytes() == tcp_config(plan)
            and all(tcp_read(k) == v for k, v in plan.items()),
            "调优记录与系统不一致，请检查 sysctl 覆盖项或运行 --restore-tcp。")
    info("已核对本脚本持久化的 TCP 默认值，保留最初备份。")

def tcp_restore():
    if not exists(TCP_STATE):
        require(not exists(TCP_CONF), "存在同名配置却无备份，保留原文件。")
        info("没有本脚本需要恢复的 TCP 设置。")
        return
    old, plan = tcp_record()
    current = tcp_snapshot()
    for k, val in plan.items():
        require(current[k] in (val, old[k]), "{} 已被其他程序改动，保留当前值和备份。".format(k))
    for k in reversed(list(plan)):
        if current[k] != old[k]:
            tcp_write(k, old[k])
    # 切换默认拥塞算法可能附带允许非特权进程使用 BBR。仅撤销这一个可归因的差异。
    if CC in plan and "bbr" not in old[ALLOWED].split():
        before = set(old[ALLOWED].split())
        now = set(tcp_read(ALLOWED).split())
        if now == before | {"bbr"}:
            tcp_write(ALLOWED, old[ALLOWED])
        elif now != before:
            info("可用算法权限已另有调整，保留当前权限列表。")
    if exists(TCP_CONF):
        TCP_CONF.unlink()
    TCP_STATE.unlink()
    info("已还原 TCP 默认值，移除本脚本的持久化文件。已建立的套接字和在线队列保持原状。")

def tcp_add_fq():
    # 兼容旧版只管理 BBR 的记录。保留首次备份，故障时回到升级前的 BBR 配置。
    old, previous = tcp_record()
    if previous != {CC: "bbr"}:
        return False
    current, additional = tcp_plan()
    if additional != {QD: "fq"}:
        return False
    require(current[QD] == old[QD], "默认队列已由其他程序调整，保留当前设置。")
    original = TCP_STATE.read_bytes()
    new = json.loads(original)
    new["plan"] = dict(DESIRED)
    final = json.dumps(new).encode("ascii")
    pending = json.dumps(dict(new, adding_fq=True)).encode("ascii")
    tcp_create(TCP_STATE, pending, 0o600, expected=original)
    try:
        require(tcp_read(QD) == current[QD], "队列设置已发生变化。")
        tcp_write(QD, "fq")
        tcp_create(TCP_CONF, tcp_config(DESIRED), 0o644, expected=tcp_config(previous))
        tcp_check_applied()
        tcp_create(TCP_STATE, final, 0o600, expected=pending)
    except BaseException:
        if tcp_read(QD) == "fq":
            tcp_write(QD, current[QD])
        if TCP_CONF.read_bytes() == tcp_config(DESIRED):
            tcp_create(TCP_CONF, tcp_config(previous), 0o644, expected=tcp_config(DESIRED))
        tcp_create(TCP_STATE, original, 0o600, expected=pending)
        raise
    info("已在原 BBR 配置上追加 fq 默认值，首次备份保留。下次正常重启后请核对实际队列。")
    return True

def tcp_optimize(extend=False, allow_queue=True):
    if exists(TCP_STATE):
        tcp_check_applied()
        return tcp_add_fq() if extend else False
    require(not exists(TCP_CONF), "存在同名 sysctl 文件，拒绝覆盖。")
    current, plan = tcp_plan()
    if not allow_queue:
        plan.pop(QD, None)
    if not plan:
        info("本次无需调整，未写入任何 TCP 配置。")
        return False
    require(TCP_CONF.parent.is_dir() and Path("/run/systemd/system").is_dir(),
            "没有可用的 systemd / sysctl.d 环境，已停止调优。")
    record = {"format": "xray-vision-tcp-v1", "old": current, "plan": plan}
    tcp_create(TCP_STATE, json.dumps(record).encode("ascii"), 0o600)
    info("TCP 原值已备份到 {}。恢复命令 sudo bash vless-reality.sh --restore-tcp".format(TCP_STATE))
    try:
        for k, val in plan.items():
            require(tcp_read(k) == current[k], "TCP 设置在检测后发生变化，停止写入。")
            tcp_write(k, val)
        if CC in plan:
            # 只新建一个未连接的本机套接字，验证内核实际采用的算法。
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
                actual = sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_CONGESTION, 64)
                require(actual.split(b"\0")[0] == b"bbr", "新建 TCP 套接字未使用 BBR。")
        tcp_create(TCP_CONF, tcp_config(plan), 0o644)
        tcp_check_applied()
    except BaseException:
        info("调优失败，正在恢复原值。若恢复受阻，请保留备份并检查 --check-tcp。")
        tcp_restore()
        raise
    if CC in plan:
        info("BBR 已在新建套接字上验证。已有监听服务需重新创建监听套接字才会采用新默认值。")
    if QD in plan:
        info("fq 已设为默认队列，未替换运行中的队列。下次正常重启后请用 --check-tcp 核对。")
    return True

def tcp_for_install():
    # 可选组件不可用时，不让首次安装被无关的内核限制阻断。
    if exists(TCP_STATE):
        tcp_check_applied()
        return False
    if exists(TCP_CONF):
        info("同名 sysctl 文件已有内容，本次仅安装节点。")
        return False
    for allow_queue in (True, False):
        try:
            return tcp_optimize(allow_queue=allow_queue)
        except (OSError, Problem) as err:
            if exists(TCP_STATE) or exists(TCP_CONF):
                raise Problem("调优未能安全结束，保留备份。请检查 --check-tcp 和 --restore-tcp。") from err
            info("本次调优未生效，原有设置保留。原因：{}".format(err))
            if allow_queue:
                info("跳过队列调整，单独尝试 BBR。")
    info("无法启用主机调优，继续使用原有 TCP 配置安装节点。")
    return False


def stop_service(disable):
    if disable:
        run(["systemctl", "disable", SERVICE], timeout=60)
    run(["systemctl", "stop", SERVICE], timeout=60)
    require(output("systemctl", "show", "-p", "MainPID", "--value", SERVICE) == "0",
            "无法确认服务已停止，保留文件以便检查。")

def rollback():
    read_managed()
    checked_service()
    require(set(BASE.iterdir()) == {CONFIG, LINK, MANIFEST}, "配置目录里有额外文件，拒绝自动删除。")
    fd, backup = tempfile.mkstemp(prefix="xray-vision-backup-", suffix=".tar.gz", dir="/var/backups"
                                  if Path("/var/backups").is_dir() else "/var")
    with os.fdopen(fd, "wb") as archive:
        with tarfile.open(fileobj=archive, mode="w:gz") as tar:
            for path in (CONFIG, LINK, MANIFEST, UNIT):
                tar.add(str(path), arcname=path.name, recursive=False)
    info("已备份配置、凭据和单元文件至 {}（仅 root 可读）。".format(backup))
    if exists(TCP_STATE) and not json.loads(MANIFEST.read_text()).get("retain_tcp", False):
        tcp_restore()
    stop_service(True)
    read_managed()
    for path in (UNIT, BIN, CONFIG, LINK, MANIFEST):
        path.unlink()
    BASE.rmdir()
    run(["systemctl", "daemon-reload"], timeout=60)
    info("已撤销服务、监听及开机启动。保留备份和基础软件包，未改动防火墙。")

def install(opts, bind, public, choices):
    image = download()
    free_port()
    conflicts()
    created = []
    loaded = started = enabled = tuned = False
    retain_tcp = exists(TCP_STATE)

    def create(path, data, mode=0o600):
        # 独占创建，不跟随现有符号链接，也不覆盖已有文件。
        with path.open("xb") as handle:
            created.append(path)
            handle.write(data)
            os.fchmod(handle.fileno(), mode)

    try:
        BASE.mkdir(mode=0o700)
        created.append(BASE)
        if not BIN.parent.exists():
            BIN.parent.mkdir(mode=0o755)
            created.append(BIN.parent)
            BIN.parent.chmod(0o755)
        create(BIN, image, 0o755)
        del image
        require(output(str(BIN), "version").startswith("Xray "+VERSION[1:]+" "), "Xray 版本不匹配。")
        create(UNIT, UNIT_TEXT.encode(), 0o644)
        loaded = True
        run(["systemctl", "daemon-reload"], timeout=60)
        checked_service()
        if opts.optimize:
            # 在创建监听套接字之前应用；安装失败时只恢复本次做过的调整。
            tuned = tcp_for_install()
        else:
            info("已选择仅部署节点，保留主机 TCP 设置。")
        for index, (_, name, addr) in enumerate(choices):
            info("正在验证 {} 的实际代理链路…".format(name))
            config, link = build_config(bind, public, opts.public_port, name, addr)
            test_config(config)
            create(CONFIG, (json.dumps(config, indent=2)+"\n").encode())
            started = True
            run(["systemctl", "start", SERVICE], timeout=60)
            running()
            try:
                self_test(config, link)
                break
            except Problem as err:
                if index + 1 == len(choices):
                    raise
                info("{} 尝试下一个已通过预检的目标。".format(err))
                stop_service(False)
                started = False
                CONFIG.unlink()
                created.remove(CONFIG)
        create(LINK, (link+"\n").encode("ascii"))
        create(MANIFEST, json.dumps({"service": SERVICE, "version": VERSION, "hashes": hashes(),
                                    "retain_tcp": retain_tcp}).encode())
        read_managed()
        enabled = True
        run(["systemctl", "enable", SERVICE], timeout=60)
        require(output("systemctl", "is-enabled", SERVICE) == "enabled", "开机启动验证失败。")
        running()
    except BaseException:
        # 只清理由本次事务新建的路径。无法停服务时不强删配置。
        info("安装未完成，正在撤销本次创建的文件和服务…")
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        try:
            if started:
                stop_service(enabled)
            for path in reversed(created):
                if path == BIN.parent:
                    with contextlib.suppress(OSError):
                        path.rmdir()
                elif path == BASE:
                    path.rmdir()
                elif exists(path):
                    path.unlink()
            if loaded:
                run(["systemctl", "daemon-reload"], timeout=60)
        except Exception as err:
            info("自动撤销未完全成功，请检查 {}、{} 和 {}。原因：{}".format(BASE, BIN, UNIT, err))
        if tuned:
            tcp_restore()
        raise
    info("已成功部署 {}，开机启动已启用。".format(SERVICE))
    info("链接已保存到 {}。请勿转发链接、服务器配置或密钥。".format(LINK))
    if sys.stdout.isatty():
        print(link, flush=True)
    else:
        info("非交互环境不打印凭据。请在私密终端使用 sudo bash vless-reality.sh --link。")
    info("未修改防火墙。请核对云安全组、主机防火墙，并从外部客户端实际测试。")

# --auto 是显式授权的重启路径。普通部署不会触碰引导器。
import shutil
KVER = "6.1.195-speed"
KID = "x420-speed-61195"
KBASE = Path("/boot/x420-speed")
KMOD = Path("/lib/modules") / KVER
KUNIT = Path("/etc/systemd/system/x420-speed.service")
GRUB = Path("/boot/grub")
CUSTOM = GRUB / "custom.cfg"
ENTRY = "x420_speed=1"
KURL = "https://raw.githubusercontent.com/ericyiu9819/x420/5bd535a575d167ac144c54b8a757067f855ff5de/kernel/" + KVER + "/"
KHASH = {
    "vmlinuz-"+KVER: "678e104e5c48946b2b8483a47ee261d85efeff318bd3a429b90c2ff662195d67",
    "config-"+KVER: "4a2d98d24d3400889041bc76f1908be53c3e0de3b5f019c15a5937abfef532f5",
    "modules.builtin": "ab8b53013b68c3413b7148722f2fcdf74a1a0cd6989f63a93713ac852489e76a",
    "modules.builtin.modinfo": "378e6f43a9ff4b08c99026070d6fb91dd05181a498631d0a9d9c7e429274c224",
    "modules.order": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
}

KUNIT_DATA = b"""[Unit]
Description=Verify x420 kernel, SSH and proxy before requesting the next boot
DefaultDependencies=no
ConditionKernelCommandLine=x420_speed=1
Before=sysinit.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=simple
ExecStart=/bin/bash /boot/x420-speed/guard
Restart=on-failure
RestartSec=5
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
"""

# 早期启动守护进程不依赖外站。确认 GRUB 消耗了一次性条目后才允许续启。
KGUARD = r"""#!/bin/bash
set -u
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
umask 077
cd /boot/x420-speed || exit 1
grep -qw x420_speed=1 /proc/cmdline || exit 0
healthy() {
    [[ $(uname -r) == @VER@ ]] || return 1
    systemctl is-active --quiet ssh.service || return 1
    systemctl is-active --quiet xray-vision.service || return 1
    ss -H -lntp 'sport = :@SSH@' | grep -q '"sshd"' || return 1
    local pid
    pid=$(systemctl show -p MainPID --value xray-vision.service)
    [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
    ss -H -lntp 'sport = :443' | grep -qF "pid=$pid," || return 1
    ip -4 route show default dev @DEV@ | grep -q '^default ' || return 1
    [[ $(cat /proc/sys/net/ipv4/tcp_congestion_control) == bbr ]] || return 1
    [[ $(cat /proc/sys/net/core/default_qdisc) == fq ]] || return 1
    tc qdisc show dev @DEV@ | grep -q '^qdisc fq '
}
for ((i=0; i<120; i++)); do
    if healthy; then
        exec 9>/run/x420-speed.lock
        flock -w 15 9 || exit 1
        [[ -e keep ]] || exit 0
        envlist=$(grub-editenv /boot/grub/grubenv list) || exit 1
        if grep -q '^next_entry=.' <<<"$envlist"; then
            echo 'A boot selection is already pending. Leaving it unchanged.'
            exit 0
        fi
        sha256sum -c --quiet checksums && grub-script-check /boot/grub/custom.cfg &&
        grub-reboot @ID@ && grub-editenv /boot/grub/grubenv list | grep -qx next_entry=@ID@ || exit 1
        sync
        echo 'x420 speed confirmed. Next boot armed.'
        exit 0
    fi
    sleep 2
done
echo 'x420 health check failed. Returning to the distribution kernel.'
sync
systemctl --no-block reboot
"""

def next_kernel():
    return dict(line.split("=", 1) for line in output("grub-editenv", str(GRUB/"grubenv"),
                "list").splitlines() if "=" in line).get("next_entry", "")

def grub_menu(fs, part, args):
    require(re.fullmatch(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}", fs) and
            re.fullmatch(r"(?:[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}|[0-9a-f]{8}-[0-9a-f]{2})", part),
            "无法安全识别 ext4 UUID 和 PARTUUID。")
    # 保留当前机器的命名、控制台和安全参数，拒绝 GRUB 特殊字符。
    keep = []
    for arg in args:
        if arg in ("ro","rw","quiet") or arg.startswith(("BOOT_IMAGE=", "root=", "rootfstype=", "panic=", "oops=")):
            continue
        require(re.fullmatch(r"[a-zA-Z0-9_.:/=,+-]+", arg) and
                not arg.startswith(("init=", "rd.", "resume=", "rootflags=", "systemd.unit=", "proxy_trial=")),
                "当前引导参数需要人工核对，拒绝自动更换内核。")
        keep.append(arg)
    return ('''# x420 managed, one boot only
if [ "$default" = "@ID@" ]; then
  set default=0
  set next_entry=not_cleared
  if load_env next_entry; then
    if [ -z "$next_entry" ]; then
      set default=@ID@
      set fallback=0
      menuentry 'Linux @VER@' --id @ID@ {
        insmod ext2
        search --no-floppy --fs-uuid --set=root @FS@
        linux /boot/x420-speed/vmlinuz-@VER@ root=PARTUUID=@PART@ rootfstype=ext4 ro @ARGS@ panic=15 oops=panic x420_speed=1
      }
    fi
  fi
fi
'''.replace("@ID@", KID).replace("@VER@", KVER).replace("@FS@", fs)
        .replace("@PART@", part).replace("@ARGS@", " ".join(keep))).encode()

def speed_grub_check(cfg, release):
    require(all(s in cfg for s in ('set default="${next_entry}"', 'save_env next_entry',
            'set default="0"', 'source ${config_directory}/custom.cfg')), "GRUB 不符合 Debian 标准的一次性引导布局。")
    first = re.search(r"(?ms)^menuentry .*?^}", cfg)
    require(first and first[0].startswith("menuentry 'Debian GNU/Linux'") and
            re.search(r"(?m)^\s*linux\s+/boot/vmlinuz-"+re.escape(release)+r"\s", first[0]) and
            re.search(r"(?m)^\s*initrd\s+[^\n]*/initrd\.img-"+re.escape(release)+r"\s", first[0]),
            "GRUB 首项必须能启动当前 Debian 内核和 initrd。若刚升级内核，请先正常重启确认。")

def speed_plan():
    require(platform.machine()=="x86_64" and tcp_is_host() and
            optional("systemd-detect-virt","--vm") in ("kvm","qemu") and not Path("/sys/firmware/efi").exists(),
            "speed 自动切换仅支持 x86_64 KVM/QEMU 传统 BIOS 虚拟机。")
    release = platform.release()
    osinfo = Path("/etc/os-release").read_text()
    require(re.search(r'(?m)^ID="?debian"?$', osinfo) and re.search(r'(?m)^VERSION_ID="?12"?$', osinfo)
            and re.fullmatch(r"6\.1\.0-\d+-(?:cloud-)?amd64",release), "需要 Debian 12 原版 amd64 内核。")
    require(1 <= (os.cpu_count() or 0) <= 8, "当前镜像最多支持 8 个 vCPU。")
    for cmd in ("grub-probe","grub-script-check","grub-reboot","grub-editenv","depmod","lsblk","findmnt",
                "flock","sha256sum","tc","ss","curl","ip","systemctl","blkid"):
        require(shutil.which(cmd), "缺少工具 "+cmd)
    require(not exists(Path("/run/reboot-required")), "系统已有待重启变更，请先完成原系统更新。")
    require(not next_kernel(), "GRUB 已有待启动项，不覆盖。")
    require(not any(key in tcp_policy() and tcp_read(key)!=val for key,val in DESIRED.items()),
            "已有 TCP 管理策略与 BBR 或 fq 不兼容，未更换内核。")
    require(not exists(Path("/boot/proxy-trial")) and not exists(Path("/etc/systemd/system/proxy-trial.service")),
            "已有独立的内核试启动管理，拒绝覆盖。")
    require(not exists(CUSTOM) or exists(KBASE/"checksums"), "检测到已有 custom.cfg，不会覆盖。")
    require(Path("/boot/grub/i386-pc").is_dir() and all(p.is_file() and not p.is_symlink() for p in
            (GRUB/"grub.cfg", GRUB/"grubenv", Path("/boot/vmlinuz-"+release), Path("/boot/initrd.img-"+release))),
            "缺少 GRUB BIOS 文件、原内核或 initrd。")
    cfg = (GRUB/"grub.cfg").read_text()
    speed_grub_check(cfg, release)
    run(["grub-script-check",str(GRUB/"grub.cfg")])
    require((GRUB/"grubenv").stat().st_size==1024 and
            not output("grub-probe","--target=abstraction",str(GRUB/"grubenv")),
            "无法确认普通磁盘上的 GRUB 环境块。")
    root = output("findmnt","-n","-o","MAJ:MIN","-T","/")
    require(all(output("findmnt","-n","-o","TARGET","-T",p)=="/" for p in
            ("/boot","/boot/grub","/usr","/lib/modules","/etc")) and
            output("findmnt","-n","-o","FSTYPE","-T","/")=="ext4", "需要同一 ext4 根卷，不能分离 /boot 或 /usr。")
    disks = [row.split() for row in output("lsblk","-nr","-o","KNAME,MAJ:MIN,TYPE").splitlines()]
    parts = [d for d,num,t in disks if num==root and t=="part" and re.fullmatch(r"vda[0-9]+",d)]
    require(len(parts)==1 and [d for d,num,t in disks if t=="disk"]==["vda"] and
            Path("/sys/block/vda/device/driver").resolve().name=="virtio_blk",
            "仅支持单块 VirtIO 磁盘上的直接分区，不支持 LVM、RAID、加密卷、SCSI 或 NVMe。")
    require(not any(Path(p).exists() for p in ("/var/lib/docker","/var/lib/kubelet","/var/lib/libvirt","/etc/crypttab.d")),
            "检测到容器、虚拟化或加密配置，精简内核可能破坏现有业务。")
    info("此内核不提供嵌套 KVM 支持，第三方内核模块也不能直接沿用。")
    require(shutil.disk_usage("/boot").free >= 96*1024**2, "引导分区空间不足 96 MiB。")
    devs = {r.get("dev") for r in json.loads(output("ip","-j","-4","route","show","default"))}
    require(len(devs)==1 and re.fullmatch(r"[a-zA-Z0-9_-]{1,15}",next(iter(devs)) or ""),
            "未检测到唯一的 IPv4 默认出口。")
    dev = devs.pop()
    require(Path("/sys/class/net",dev,"device/driver").resolve().name=="virtio_net", "默认网卡并非 VirtIO。")
    ssh = {int(m[1]) for line in output("ss","-H","-lntp").splitlines() if '"sshd"' in line
           for m in [re.search(r":(\d+)$",line.split()[3])] if m}
    require(len(ssh)==1 and optional("systemctl","is-enabled","ssh.service")=="enabled" and
            optional("systemctl","is-active","ssh.service")=="active", "无法确认唯一的 SSH 端口或 ssh.service 开机启动。")
    guard = (KGUARD.replace("@VER@",KVER).replace("@ID@",KID).replace("@DEV@",dev)
             .replace("@SSH@",str(ssh.pop()))).encode()
    def disk_id(key):
        return output("blkid","-s",key,"-o","value","/dev/"+parts[0]).lower()
    menu = grub_menu(disk_id("UUID"),disk_id("PARTUUID"),Path("/proc/cmdline").read_text().split())
    run(["grub-script-check"],data=menu)
    run(["bash","-n"],data=guard)
    info("speed 预检通过，已核对原内核、引导器、根分区、SSH 和 VirtIO 网卡。")
    return menu, guard

def speed_files(menu, guard):
    return {CUSTOM:menu, KUNIT:KUNIT_DATA, KBASE/"guard":guard}

def kernel_digest(files):
    items = {str(p): hashlib.sha256(b).hexdigest() for p,b in files.items()}
    for name, digest in KHASH.items():
        items[str((KMOD if name.startswith("modules.") else KBASE)/name)] = digest
    return "".join(f"{digest}  {path}\n" for path,digest in items.items()).encode()

def speed_download():
    data = {}
    for name, digest in KHASH.items():
        info("核对 "+name)
        raw = b""
        if name != "modules.order":
            raw = run(CURL+["-fL","--retry","2","--max-time","60","--max-filesize","8388608",KURL+name],
                      timeout=200).stdout
        require(hashlib.sha256(raw).hexdigest()==digest, "内核文件摘要不匹配，停止部署。")
        data[name] = raw
    return data

def speed_existing(plan):
    if not exists(KBASE):
        require(not any(exists(p) for p in (CUSTOM,KMOD,KUNIT)) and
                not optional("systemctl","show","-p","FragmentPath","--value",KUNIT.name),
                "发现已有同名文件、模块或服务，拒绝覆盖。")
        return False
    check = KBASE/"checksums"
    require(not KBASE.is_symlink() and not KMOD.is_symlink() and check.is_file() and
            check.read_bytes()==kernel_digest(speed_files(*plan)), "已有内核状态与本机不匹配，拒绝覆盖。")
    run(["sha256sum","-c","--quiet",str(check)])
    return True

def speed_stage(plan, data):
    files = speed_files(*plan)
    require(speed_plan()==plan, "引导或网络状态发生变化，未切换内核。")
    if not speed_existing(plan):
        require(data and {k:hashlib.sha256(raw).hexdigest() for k,raw in data.items()}==KHASH,
                "下载文件校验失败，未更换内核。")
        made = []
        def put(p,b,mode=0o600):
            tcp_create(p,b,mode)
            made.append(p)
        try:
            KBASE.mkdir(mode=0o700)
            made.append(KBASE)
            for name in ("grub.cfg","grubenv"):
                put(KBASE/(name+".before"),(GRUB/name).read_bytes())
            KMOD.mkdir(mode=0o755)
            made.append(KMOD)
            KMOD.chmod(0o755)
            for name, raw in data.items():
                if name.startswith("modules."):
                    put(KMOD/name, raw, 0o644)
                else:
                    put(KBASE/name, raw)
            run(["depmod","-a",KVER],timeout=60)
            for path, raw in files.items():
                put(path,raw,0o644 if path in (CUSTOM,KUNIT) else 0o600)
            put(KBASE/"checksums",kernel_digest(files))
            speed_existing(plan)
            run(["systemctl","daemon-reload"],timeout=60)
            require(output("systemctl","show","-p","FragmentPath","--value",KUNIT.name)==str(KUNIT)
                    and not output("systemctl","show","-p","DropInPaths","--value",KUNIT.name),
                    "启动保护服务路径或覆盖配置异常。")
            run(["systemctl","enable",KUNIT.name],timeout=60)
        except BaseException:
            if KUNIT in made:
                with contextlib.suppress(Exception):
                    run(["systemctl","disable",KUNIT.name])
            for p in reversed(made):
                with contextlib.suppress(OSError):
                    if p==KMOD:
                        for idx in p.glob("modules.*"):
                            if idx.is_file() and not idx.is_symlink():
                                idx.unlink()
                    p.rmdir() if p in (KBASE,KMOD) else p.unlink()
            with contextlib.suppress(Exception):
                run(["systemctl","daemon-reload"])
            raise
    require(output("systemctl","is-enabled",KUNIT.name)=="enabled" and
            output("systemctl","show","-p","FragmentPath","--value",KUNIT.name)==str(KUNIT)
            and not output("systemctl","show","-p","DropInPaths","--value",KUNIT.name),
            "启动保护未正常启用，不重启。")
    run(["grub-script-check",str(CUSTOM)])
    run(["sha256sum","-c","--quiet",str(KBASE/"checksums")])

def speed_reboot():
    info("即将重启，SSH 和代理会短暂中断。重连后用 uname -r 检查内核。")
    os.sync()
    run(["systemctl","--no-block","reboot"],timeout=30)

def speed_unarm():
    pending = next_kernel()
    require(pending in ("",KID), "发现其他待启动项，不改动。")
    if pending:
        run(["grub-editenv",str(GRUB/"grubenv"),"unset","next_entry"])
    require(not next_kernel(), "无法确认取消下次启动，不重启。")
    if exists(KBASE/"keep"):
        (KBASE/"keep").unlink()

def speed_switch(plan,data):
    require(optional("systemctl","is-active",SERVICE)=="active" and
            optional("systemctl","is-enabled",SERVICE)=="enabled","代理服务未就绪，不切换。")
    speed_stage(plan,data)
    require(not next_kernel(), "已有其他引导请求，不改动。")
    if not exists(KBASE/"keep"):
        tcp_create(KBASE/"keep",b"",0o600)
    try:
        run(["grub-reboot",KID])
        require(next_kernel()==KID, "未能设置一次性引导。")
        speed_reboot()
    except BaseException:
        speed_unarm()
        raise

def speed_restore():
    require((KBASE/"checksums").is_file() and KUNIT.is_file() and KUNIT.read_bytes()==KUNIT_DATA,
            "没有本脚本管理的内核切换记录。")
    current = platform.release()==KVER
    if current:
        require(ENTRY in Path("/proc/cmdline").read_text().split(),"当前 speed 内核由其他方式管理。")
    cfg = (GRUB/"grub.cfg").read_text()
    old = re.search(r"(?m)^\s*linux\s+/boot/vmlinuz-(6\.1\.0-\d+-(?:cloud-)?amd64)\s",cfg)
    require(old and all(Path("/boot/"+p+old[1]).is_file() for p in ("vmlinuz-","initrd.img-")),
            "找不到 Debian 回退内核和 initrd，停止。")
    speed_grub_check(cfg,old[1])
    run(["grub-script-check",str(GRUB/"grub.cfg")])
    speed_unarm()
    info("已取消 speed 续启，保留镜像、备份和 VLESS 配置。")
    if current:
        speed_reboot()

def speed_auto(opts, fresh):
    with open("/run/x420-speed.lock","a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        active = platform.release()==KVER
        if not active:
            plan = speed_plan()
            data = None if speed_existing(plan) else speed_download()
        if fresh:
            install(opts,*preflight(opts))
        else:
            config,link = read_managed()
            checked_service()
            running()
            test_config(config)
            self_test(config,link)
            require(output("systemctl","is-enabled",SERVICE)=="enabled","代理未开启自启动。")
            info("原节点验证通过，保留配置和链接。")
        if active:
            info("已运行 "+KVER+"，不接管原引导设置，不重复重启。")
            return
        try:
            speed_switch(plan,data)
        except Exception:
            info("节点已部署，内核切换未完成。用 --verify 验证节点，--auto 可重试。")
            raise


def interrupted(_sig, _frame):
    raise KeyboardInterrupt()

def main():
    action = sys.argv[1]
    parser = argparse.ArgumentParser(prog="vless-reality.sh "+action, allow_abbrev=False)
    if action == "--install":
        mode = parser.add_mutually_exclusive_group()
        mode.add_argument("--optimize", dest="optimize", action="store_true")
        mode.add_argument("--no-optimize", dest="optimize", action="store_false")
        parser.set_defaults(optimize=True)
    if action == "--check-tcp":
        parser.add_argument("--sample", type=int)
    if action in ("--check", "--install"):
        parser.add_argument("--bind-ip")
        parser.add_argument("--public-ip")
        parser.add_argument("--target")
        parser.add_argument("--public-port", type=int, default=443)
    opts = parser.parse_args(sys.argv[2:])
    if action == "--check-tcp":
        require(opts.sample is None or 1 <= opts.sample <= 300, "采样时间应在 1 到 300 秒之间。")
        tcp_resources()
        tcp_plan()
        if exists(TCP_STATE) and os.geteuid() == 0:
            tcp_check_applied()
        if opts.sample is not None:
            tcp_sample(opts.sample)
        info("只读 TCP 检查结束，未修改系统。")
        return
    if action in ("--check", "--install"):
        require(1 <= opts.public_port <= 65535, "外部端口应在 1 到 65535 之间。")
        require(opts.public_port == 443 or opts.public_ip, "端口映射需显式指定 --public-ip。")
        if opts.target is not None:
            valid_name(opts.target)
    if action == "--check":
        tcp_resources()
        tcp_plan()
        preflight(opts)
        info("预检通过。没有创建文件、下载核心或修改系统配置。")
        return
    require(os.geteuid() == 0, "此操作需要 root。")
    if action == "--check-kernel":
        if platform.release()==KVER:
            info("已运行 "+KVER+"，无需切换。")
        else:
            speed_existing(speed_plan())
        return
    # /run 仅由管理员写入。锁文件不包含凭据，系统重启时自动清理。
    with open("/run/xray-vision-deploy.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Problem("已有部署任务运行中。")
        if action == "--restore-kernel":
            with open("/run/x420-speed.lock","a") as guard_lock:
                fcntl.flock(guard_lock,fcntl.LOCK_EX)
                speed_restore()
        elif action == "--auto" or (action=="--install" and os.getenv("X420_AUTO")=="1"):
            speed_auto(opts,action=="--install")
        elif action == "--install":
            install(opts, *preflight(opts))
        elif action == "--optimize":
            tcp_optimize(extend=True)
        elif action == "--restore-tcp":
            tcp_restore()
        elif action == "--rollback":
            require(not exists(KBASE/"keep") and ENTRY not in Path("/proc/cmdline").read_text().split()
                    and not exists(Path("/boot/proxy-trial/keep")),
                    "内核启动依赖代理，请先切回原内核再撤销服务。")
            rollback()
        elif action == "--link":
            # 旧版节点只在输出时更新名称，保留已校验的原始文件和凭据。
            print(name_by_ip(read_managed()[1]))
        elif action == "--verify":
            config, link = read_managed()
            checked_service()
            test_config(config)
            running()
            self_test(config, link)
            require(output("systemctl", "is-enabled", SERVICE) == "enabled", "服务未开启自启动。")
            if exists(TCP_STATE) and not json.loads(MANIFEST.read_text()).get("retain_tcp", False):
                tcp_check_applied()
            tcp_resources()
            with contextlib.suppress(OSError):
                current = tcp_snapshot()
                info("当前系统默认算法 {}  默认队列 {}".format(current[CC], current[QD] or "不可见"))
                tcp_interfaces(current[QD])
            info("文件校验、监听进程、开机启动和本机代理测试通过。仍需从外网测试入口。")

if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except KeyboardInterrupt:
        sys.exit("操作被中断。")
    except (Problem, OSError, zipfile.BadZipFile) as err:
        sys.exit("错误：{}".format(err))
    except (KeyError, ValueError, TypeError, IndexError):
        sys.exit("错误：系统输出或配置格式异常，已隐藏详细信息以免泄露凭据。")
PY_MAIN
