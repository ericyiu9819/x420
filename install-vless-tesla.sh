#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Run the embedded TCP patch in a separate Bash process so its error handling
# and cleanup behave the same during installation and standalone operations.
run_tcp_patch() {
    bash -s -- "$@" <<'XRAY_VLESS_TCP_PATCH'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly service='xray-vless-tesla.service'
readonly directory='/etc/xray-vless-tesla'
readonly config="$directory/config.json"
readonly backup="$directory/.tcp-tuning.json"
readonly host_backup="$directory/.tcp-host.json"
readonly sysctl_file='/etc/sysctl.d/90-xray-vless-tesla.conf'
readonly binary='/usr/local/lib/xray-vless-tesla/xray'
readonly credential="/run/credentials/$service/config.json"
readonly idle=60
readonly interval=30

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

usage() {
    printf '用法：sudo bash %s {apply [公网IPv4]|status|rollback|link 公网IPv4}\n' "${0##*/}"
    printf '用于 install-vless-tesla.sh 已部署的 Xray 服务。\n'
    printf 'apply 自动启用系统 BBR、主 IPv4 出口 fq 和 Xray TCP keepalive。\n'
    printf 'link 仅输出 Shadowrocket 导入链接，节点名称为所填的公网 IPv4。\n'
}

case "${1:-}" in
    --help|-h) usage; exit 0 ;;
    apply) [[ $# -le 2 ]] || die 'apply 最多接受一个公网 IPv4。' ;;
    link) [[ $# == 2 ]] || die 'link 需要一个公网 IPv4。' ;;
    status|rollback) [[ $# == 1 ]] || die '此操作不接受额外参数。' ;;
    *) usage >&2; exit 2 ;;
esac

[[ $(uname -s) == Linux && $EUID == 0 ]] || die '请在 Linux VPS 上以 root 运行。'
[[ -d /run/systemd/system ]] || die '需要运行中的 systemd。'
[[ -f $config && ! -L $config && -x $binary ]] || die '找不到上一版安装脚本部署的 Xray 服务。'

# Share the deployment lock with install-vless-tesla.sh.
exec 9>/run/lock/xray-vless-tesla.lock
flock -n 9 || die '已有部署或调整操作正在运行。'

systemctl cat "$service" >/dev/null || die "服务不存在：$service"
jq -e '
    (.inbounds | length) == 1 and
    (.outbounds | length) == 1 and
    (.inbounds[0] | .protocol == "vless" and .port == 443 and
        (.streamSettings.network == "raw" or .streamSettings.network == "tcp") and
        .streamSettings.security == "reality") and
    .outbounds[0].protocol == "freedom"
' "$config" >/dev/null || die "此补丁只适用于单 VLESS/REALITY 入站、单 Freedom 出站的配置。"

shadowrocket_link() {
    local public_ip=$1 octet uuid port sni client_key short_id flow
    local -a octets
    [[ $public_ip =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] ||
        die '请输入 VPS 公网 IPv4。'
    IFS=. read -r -a octets <<< "$public_ip"
    for octet in "${octets[@]}"; do
        (( octet <= 255 )) || die 'IPv4 每段必须在 0 到 255 之间。'
    done

    local parameters
    parameters=$(jq -er '
        .inbounds[0] |
        [.settings.clients[0].id, .port, .streamSettings.realitySettings.serverNames[0],
         .streamSettings.realitySettings.shortIds[0], .settings.clients[0].flow] |
        if all(.[]; . != null) then @tsv else error("missing VLESS parameter") end
    ' "$config") || die '现有配置缺少 VLESS 导入参数。'
    IFS=$'\t' read -r uuid port sni short_id flow <<< "$parameters"
    [[ -r $directory/client-key ]] || die '找不到安装时保存的 REALITY 客户端密钥。'
    client_key=$(<"$directory/client-key")
    [[ $uuid =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ &&
        $sni =~ ^[a-zA-Z0-9.-]+$ && $short_id =~ ^[[:xdigit:]]{16}$ &&
        $client_key =~ ^[A-Za-z0-9_-]{43}$ && $flow == xtls-rprx-vision ]] ||
        die '现有 VLESS 或 REALITY 参数格式无效。'

    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&flow=%s#%s\n' \
        "$uuid" "$public_ip" "$port" "$sni" "$client_key" "$short_id" "$flow" "$public_ip"
}

if [[ $1 == link ]]; then
    shadowrocket_link "$2"
    exit 0
fi
node_link=''
if [[ $1 == apply && $# == 2 ]]; then
    node_link=$(shadowrocket_link "$2")
fi

fq_running() {
    jq -e '
        . as $qdiscs |
        (map(select(.root == true)) | first) as $root |
        if $root.kind == "fq" then true
        elif $root.kind == "mq" then
            (($root.handle // "0:") | if . == "0:" or . == "none" then ":" else . end) as $parent |
            [$qdiscs[] | select((.parent // "") | startswith($parent))] |
            length > 0 and all(.[]; .kind == "fq")
        else false
        end
    ' >/dev/null
}

if [[ $1 != rollback ]]; then
    # Local route lookup. This does not send traffic to 1.1.1.1.
    egress=$(ip -j -4 route get 1.1.1.1 | jq -er '.[0].dev // empty') ||
        die '无法识别主 IPv4 出口网卡，请检查 ip -4 route get 1.1.1.1。'
    qdiscs=$(tc -j qdisc show dev "$egress") || die "无法读取 ${egress} 上的队列规则。"
fi

if [[ $1 == status ]]; then
    printf '服务状态：'
    systemctl is-active "$service" || true
    printf '系统默认拥塞控制：%s\n' "$(sysctl -n net.ipv4.tcp_congestion_control)"
    printf '系统默认队列：%s\n' "$(sysctl -n net.core.default_qdisc)"
    printf '主 IPv4 出口 %s 的活动队列：%s\n' "$egress" "$(jq -r 'map(.kind) | unique | join(", ")' <<< "$qdiscs")"
    if ! fq_running <<< "$qdiscs"; then
        printf 'FQ 检查未通过。\n'
    fi
    if [[ -f $backup ]]; then
        printf '回滚备份已保存。\n'
    fi
    if [[ -r $credential ]]; then
        printf '服务当前加载的 TCP 参数\n'
        status_config=$credential
    else
        printf '磁盘上的 TCP 参数\n'
        status_config=$config
    fi
    jq -r '
        .inbounds[0].streamSettings.sockopt as $in |
        .outbounds[0].streamSettings.sockopt as $out |
        "入站：拥塞控制 \($in.tcpCongestion // $in.tcpcongestion // "系统默认")，keepalive idle \($in.tcpKeepAliveIdle // "默认")，interval \($in.tcpKeepAliveInterval // "默认")",
        "出站：拥塞控制 \($out.tcpCongestion // $out.tcpcongestion // "系统默认")"
    ' "$status_config"
    printf '检查已有连接的实际算法和定时器：sudo ss -itno state established "( sport = :443 )"\n'
    exit 0
fi

if [[ $1 == rollback && ! -f $backup && ! -f $host_backup ]]; then
    printf '没有待回滚的 TCP 补丁。\n'
    exit 0
fi

temp=$(mktemp -d "$directory/.tcp-tune.XXXXXX")
trap 'rm -rf -- "$temp"' EXIT
cat > "$temp/sysctl.conf" <<'SYSCTL'
# Managed by patch-xray-tcp.sh
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
SYSCTL

snapshot_host() {
    local queues plan old_cc old_qdisc old_allowed
    queues=$(tc -j -d qdisc show dev "$egress") || return 1
    old_qdisc=$(sysctl -n net.core.default_qdisc) || return 1
    plan=$(jq -ce --arg default "$old_qdisc" '
        . as $all |
        (map(select(.root == true)) | first) as $root |
        if $root.kind == "mq" and (($root.handle // "0:") | IN("0:", "none")) then
            [$all[] | select((.parent // "") | startswith(":"))] |
            if length > 0 and all(.[]; .kind == "fq") then []
            elif length > 0 and all(.[]; .kind == $default and ((.handle // "0:") | IN("0:", "none"))) then
                [{kind: "implicit-mq"}]
            else error("无句柄的 mq 叶子队列与系统默认不同，无法自动回滚")
            end
        else
        (if $root.kind == "mq" then
            $root.handle as $parent |
            [$all[] | select((.parent // "") | startswith($parent))]
        elif $root then [$root]
        else []
        end) |
        if length == 0 then error("无法识别出口发送队列") else . end |
        map(select(.kind != "fq") |
            if (.kind | IN("fq_codel", "pfifo_fast", "noqueue")) and
                ((.handle // "0:") | IN("0:", "none")) and
                (.kind != "noqueue" or .root == true) then
                {selector: (if .root then ["root"] else ["parent", .parent] end),
                 kind: .kind, options: (.options // {})}
            else error("发现自定义队列 " + .kind + "，请在保留队列策略的前提下配置 fq")
            end)
        end
    ' <<< "$queues") || return 1
    old_cc=$(sysctl -n net.ipv4.tcp_congestion_control) || return 1
    old_allowed=$(sysctl -n net.ipv4.tcp_allowed_congestion_control) || return 1
    jq -n --arg dev "$egress" --arg cc "$old_cc" --arg qdisc "$old_qdisc"         --arg allowed "$old_allowed" --argjson queues "$plan"         '{device: $dev, cc: $cc, default_qdisc: $qdisc, allowed: $allowed, queues: $queues}'         > "$temp/host.json" || return 1
    mv -T -- "$temp/host.json" "$host_backup"
}

tune_queue() {
    local action=$1 queue=$2 dev=$3 current kind arg
    local -a selector restore
    kind=$(jq -er '.kind' <<< "$queue") || return 1
    if [[ $kind == implicit-mq ]]; then
        current=$(tc -j qdisc show dev "$dev" | jq -er '
            map(select(.root == true and .kind == "mq")) | first | .handle // "0:"
        ') || return 1
        case "$action:$current" in
            apply:0:|apply:none) tc qdisc replace dev "$dev" root handle 7e00: mq ;;
            rollback:7e00:) tc qdisc del dev "$dev" root ;;
            apply:7e00:|rollback:0:|rollback:none) return 0 ;;
            *) return 1 ;;
        esac
        return $?
    fi
    selector=()
    while IFS= read -r arg; do
        selector+=("$arg")
    done < <(jq -r '.selector[]' <<< "$queue")
    current=$(tc -j qdisc show dev "$dev" | jq -er --arg parent "${selector[1]:-}" '
        map(select(if $parent == "" then .root == true else .parent == $parent end)) |
        first | .kind // empty
    ') || return 1
    if [[ $action == apply ]]; then
        if [[ $current == fq ]]; then return 0; fi
        [[ $current == "$kind" ]] || return 1
        tc qdisc replace dev "$dev" "${selector[@]}" fq
        return $?
    fi

    if [[ $current == "$kind" ]]; then return 0; fi
    [[ $current == fq ]] || return 1
    if [[ $kind == noqueue ]]; then
        tc qdisc del dev "$dev" root
        return $?
    fi
    restore=("$kind")
    if [[ $kind == fq_codel ]]; then
        restore=()
        while IFS= read -r arg; do
            restore+=("$arg")
        done < <(jq -r '
            .options as $opt |
            ["fq_codel", (if ($opt.ecn // false) | IN(true, 1) then "ecn" else "noecn" end)] +
            [$opt | to_entries[] |
                if (.key | IN("target", "interval", "ce_threshold")) then
                    .key, (.value | if type == "number" then "\(.)us" else . end)
                elif (.key | IN("limit", "flows", "quantum", "memory_limit", "drop_batch")) then
                    .key, (.value | tostring)
                else empty
                end
            ] +
            (if $opt.ce_threshold_mask != null then
                ["ce_threshold_selector", "\($opt.ce_threshold_selector // 0)/\($opt.ce_threshold_mask)"]
             else [] end) | .[]
        ' <<< "$queue")
    fi
    tc qdisc replace dev "$dev" "${selector[@]}" "${restore[@]}"
}

restore_host() {
    local dev cc qdisc allowed current queue expected_allowed
    [[ -f $host_backup ]] || return 0
    dev=$(jq -er '.device' "$host_backup") || return 1
    cc=$(jq -er '.cc' "$host_backup") || return 1
    qdisc=$(jq -er '.default_qdisc' "$host_backup") || return 1
    allowed=$(jq -er '.allowed' "$host_backup") || return 1
    if [[ -e $sysctl_file ]] && ! cmp -s "$sysctl_file" "$temp/sysctl.conf"; then
        printf '系统调优文件已被修改：%s\n' "$sysctl_file" >&2
        return 1
    fi
    current=$(sysctl -n net.ipv4.tcp_congestion_control) || return 1
    if [[ $current == bbr && $current != "$cc" ]]; then
        sysctl -w "net.ipv4.tcp_congestion_control=$cc" >/dev/null || return 1
    fi
    current=$(sysctl -n net.ipv4.tcp_allowed_congestion_control) || return 1
    expected_allowed=$(printf '%s\n' "$allowed bbr" | tr -s '[:space:]' '\n' | sort -u | paste -sd ' ' -)
    if [[ $(printf '%s\n' "$current" | tr -s '[:space:]' '\n' | sort -u | paste -sd ' ' -) == "$expected_allowed" &&
        ! $allowed =~ (^|[[:space:]])bbr([[:space:]]|$) ]]; then
        sysctl -w "net.ipv4.tcp_allowed_congestion_control=$allowed" >/dev/null || return 1
    fi
    current=$(sysctl -n net.core.default_qdisc) || return 1
    if [[ $current == fq && $current != "$qdisc" ]]; then
        sysctl -w "net.core.default_qdisc=$qdisc" >/dev/null || return 1
    fi
    while IFS= read -r queue; do
        tune_queue rollback "$queue" "$dev" || return 1
    done < <(jq -c '.queues[]' "$host_backup")
    rm -f -- "$sysctl_file" "$host_backup"
}

activate_host() {
    local queue allowed running_queues
    # A modular BBR or FQ can also be autoloaded by the sysctl/tc calls.
    modprobe tcp_bbr 2>/dev/null || true
    modprobe sch_fq 2>/dev/null || true
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null || return 1
    allowed=$(sysctl -n net.ipv4.tcp_allowed_congestion_control) || return 1
    if [[ ! $allowed =~ (^|[[:space:]])bbr([[:space:]]|$) ]]; then
        sysctl -w "net.ipv4.tcp_allowed_congestion_control=$allowed bbr" >/dev/null || return 1
    fi
    sysctl -w net.core.default_qdisc=fq >/dev/null || return 1

    while IFS= read -r queue; do
        tune_queue apply "$queue" "$egress" || return 1
    done < <(jq -c '.queues[]' "$host_backup")

    running_queues=$(tc -j qdisc show dev "$egress") || return 1
    [[ $(sysctl -n net.ipv4.tcp_congestion_control) == bbr ]] || return 1
    fq_running <<< "$running_queues" || return 1
    install -m 0644 "$temp/sysctl.conf" "$sysctl_file"
}

canonicalize() {
    jq -S . "$1"
}

restart_and_check() {
    systemctl restart "$service" || return 1

    local attempt pid
    for ((attempt = 0; attempt < 30; attempt++)); do
        pid=$(systemctl show -p MainPID --value "$service") || return 1
        if [[ $pid =~ ^[1-9][0-9]*$ ]] &&
            ss -H -ltnp 'sport = :443' | grep -F "pid=${pid}," >/dev/null; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

replace_config() {
    local candidate=$1
    "$binary" run -test -config "$candidate" || return 1
    cp -p -- "$config" "$temp/previous.json" || return 1
    mv -T -- "$candidate" "$config" || return 1
    if restart_and_check; then
        return
    fi

    mv -T -- "$temp/previous.json" "$config" || return 1
    if restart_and_check; then
        printf '补丁配置启动失败，已恢复操作前的配置并重启服务。\n' >&2
        return 1
    fi
    printf '已恢复操作前的配置，服务仍未监听 TCP 443。请查看 journalctl -u %s。\n' "$service" >&2
    return 1
}

canonicalize "$config" > "$temp/current.json"
if [[ -f $backup ]]; then
    jq -eS '.before | objects' "$backup" > "$temp/before.json"
    jq -eS '.applied | objects' "$backup" > "$temp/applied.json"
    if ! cmp -s "$temp/current.json" "$temp/before.json" &&
        ! cmp -s "$temp/current.json" "$temp/applied.json"; then
        die "配置在应用补丁后有其他编辑。备份仍在 ${backup}，请合并编辑后重试。"
    fi
else
    cp -- "$temp/current.json" "$temp/before.json"
fi

if [[ $1 == rollback ]]; then
    host_was_tuned=false
    if [[ -f $host_backup ]]; then
        restore_host || die "无法完整恢复系统 TCP 或队列设置，备份已保留在 ${host_backup}。"
        host_was_tuned=true
    fi
    if [[ -f $backup ]]; then
        if [[ $host_was_tuned == true ]] || ! cmp -s "$temp/current.json" "$temp/before.json" ||
            ! cmp -s "$credential" "$config"; then
            replace_config "$temp/before.json" || die '无法恢复 Xray 配置，备份已保留。'
        fi
        rm -- "$backup"
    fi
    printf '已恢复补丁前的配置。\n'
    exit 0
fi

jq -S --argjson idle "$idle" --argjson interval "$interval" '
    .inbounds[0].streamSettings.sockopt += {
        tcpKeepAliveIdle: $idle,
        tcpKeepAliveInterval: $interval
    } |
    .inbounds[0].streamSettings.sockopt |= (del(.tcpcongestion) + {tcpCongestion: "bbr"}) |
    .outbounds[0].streamSettings.sockopt |= (del(.tcpcongestion) + {tcpCongestion: "bbr"})
' "$temp/before.json" > "$temp/next.json"

if [[ -f $backup ]] && ! cmp -s "$temp/applied.json" "$temp/next.json"; then
    die '当前备份来自不同的补丁设置。请先运行 rollback，再重新 apply。'
fi
"$binary" run -test -config "$temp/next.json" || die 'Xray 配置校验失败。'

if [[ -f $host_backup ]]; then
    [[ $(jq -er '.device' "$host_backup") == "$egress" ]] ||
        die '主出口网卡已改变，请先回滚原出口的补丁。'
    if [[ -e $sysctl_file ]] && ! cmp -s "$sysctl_file" "$temp/sysctl.conf"; then
        die "系统调优文件已有其他编辑：$sysctl_file"
    fi
else
    [[ ! -e $sysctl_file && ! -L $sysctl_file ]] || die "系统调优文件已存在：$sysctl_file"
    snapshot_host || die '无法保存可回滚的系统配置，未修改系统。'
fi

if ! activate_host; then
    restore_host || die "自动配置失败且未能完整恢复系统，请检查 ${host_backup}。"
    die '系统无法启用 BBR 或 FQ，已恢复操作前保存的系统设置。'
fi

if ! cmp -s "$temp/current.json" "$temp/next.json" || ! cmp -s "$credential" "$config"; then
    if [[ ! -f $backup ]]; then
        jq -n --slurpfile before "$temp/before.json" --slurpfile applied "$temp/next.json" \
            '{before: $before[0], applied: $applied[0]}' > "$temp/backup.json"
        mv -T -- "$temp/backup.json" "$backup"
    fi
    if ! replace_config "$temp/next.json"; then
        restore_host || die "Xray 启动失败且未能完整恢复系统，请检查 ${host_backup}。"
        die 'Xray 补丁应用失败，已恢复系统 TCP 和队列设置。'
    fi
fi

printf '已为系统启用 BBR，并将 %s 的发送队列设为 fq。\n' "$egress"
printf 'Xray 入站 TCP keepalive：空闲 %s 秒开始探测，未应答时每隔 %s 秒重试。\n' "$idle" "$interval"
if [[ -n $node_link ]]; then
    printf 'Shadowrocket 导入链接\n%s\n' "$node_link"
fi
XRAY_VLESS_TCP_PATCH
}

run_stability_patch() {
    bash -s -- "$@" <<'XRAY_VLESS_STABILITY_PATCH'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly service='xray-vless-tesla.service'
readonly key='net.ipv4.tcp_mtu_probing'
readonly managed='/etc/sysctl.d/99-xray-vless-stability.conf'
readonly managed_contents=$'# Managed by patch-vless-stability.sh\n# Previous live value: 0\nnet.ipv4.tcp_mtu_probing = 1'

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

usage() {
    printf '用法：sudo bash %s {status|apply|rollback}\n' "${0##*/}"
    printf '在启用现有 VLESS 服务的 VPS 上添加 TCP 路径 MTU 黑洞恢复。\n'
}

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    status|apply|rollback) [[ $# == 1 ]] || die '只接受一个操作参数。' ;;
    *) usage >&2; exit 2 ;;
esac

[[ $(uname -s) == Linux && $EUID == 0 ]] || die '请在 Linux VPS 上以 root 运行。'
exec 9>/run/lock/xray-vless-tesla.lock
flock -n 9 || die '已有部署或调优操作正在运行。'

if [[ -L $managed || ( -e $managed && ! -f $managed ) ]]; then
    die "系统配置路径已被占用：$managed"
fi

present=false
if [[ -f $managed ]]; then
    [[ $(<"$managed") == "$managed_contents" ]] ||
        die "系统配置文件已有其他内容：$managed"
    present=true
fi

current=$(sysctl -n "$key") || die '内核未提供 TCP MTU 探测设置。'
case "$current" in
    0|1|2) ;;
    *) die "内核返回了未知的 TCP MTU 探测模式：$current" ;;
esac

case "$1" in
    status)
        printf '%s = %s\n' "$key" "$current"
        printf '补丁持久化配置：%s\n' "$present"
        systemctl show "$service" -p ActiveState -p NRestarts -p Restart
        ;;
    apply)
        systemctl is-active --quiet "$service" || die '当前 VLESS 服务未运行。'
        if [[ $current != 0 ]]; then
            printf '当前已启用 TCP MTU 探测（模式 %s）。\n' "$current"
            exit 0
        fi

        if [[ $present == false ]]; then
            temp=$(mktemp "${managed%/*}/.xray-vless-stability.XXXXXXXX")
            trap '[[ ! -e $temp ]] || unlink -- "$temp"' EXIT
            printf '%s\n' "$managed_contents" > "$temp"
            chmod 0644 "$temp"
            # Publish atomically and leave any file created by another process intact.
            ln -T -- "$temp" "$managed" || die "无法创建系统配置：$managed"
        fi
        if ! sysctl -w "$key=1" >/dev/null; then
            if [[ $present == false ]]; then
                unlink -- "$managed"
            fi
            die '内核拒绝启用 TCP MTU 黑洞恢复。'
        fi
        [[ $(sysctl -n "$key") == 1 ]] || die '当前系统值校验失败，可通过 rollback 撤销补丁。'
        printf 'TCP MTU 黑洞恢复已启用并写入系统配置。Xray 保持运行。\n'
        ;;
    rollback)
        if [[ $present == false ]]; then
            printf '没有本补丁生成的配置需要回滚。\n'
            exit 0
        fi
        if [[ $current == 1 ]]; then
            sysctl -w "$key=0" >/dev/null || die '无法恢复原先的 TCP MTU 探测值。'
        fi
        unlink -- "$managed"
        printf '已撤销补丁，当前 TCP MTU 探测模式：%s。Xray 保持运行。\n' "$(sysctl -n "$key")"
        ;;
esac
XRAY_VLESS_STABILITY_PATCH
}

readonly target='www.tesla.com'
readonly port=443
readonly version='v26.11.9'
readonly service='xray-vless-tesla.service'
readonly state='/etc/xray-vless-tesla'
readonly binary='/usr/local/lib/xray-vless-tesla/xray'
readonly unit="/etc/systemd/system/${service}"

die() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

usage() {
    printf '用法：sudo bash %s <VPS 公网 IPv4>\n' "${0##*/}"
    printf '安装时自动应用 BBR、FQ、TCP keepalive 和 MTU 黑洞恢复，并输出 Shadowrocket 链接。\n'
    printf 'TCP 管理：sudo bash %s tcp {status|rollback|apply [公网IPv4]|link 公网IPv4}\n' "${0##*/}"
    printf '稳定性管理：sudo bash %s stability {status|apply|rollback}\n' "${0##*/}"
    printf '适用系统：Debian 12+、Ubuntu 22.04+，x86_64 或 ARM64，使用 systemd。\n'
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
case "${1:-}" in
    tcp|stability)
        operation=$1
        shift
        if [[ $# == 0 || $1 == --help || $1 == -h ]]; then
            usage
            exit 0
        fi
        if [[ $operation == tcp ]]; then
            run_tcp_patch "$@"
        else
            run_stability_patch "$@"
        fi
        exit 0
        ;;
esac
if [[ $# != 1 ]]; then
    usage >&2
    exit 2
fi

public_ip=$1
[[ $public_ip =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] ||
    die '请输入 VPS 公网 IPv4。'
IFS=. read -r -a octets <<< "$public_ip"
for octet in "${octets[@]}"; do
    (( octet <= 255 )) || die 'IPv4 每段必须在 0 到 255 之间。'
done

[[ $(uname -s) == Linux && $EUID == 0 ]] || die '请在 Linux VPS 上以 root 运行。'
[[ -d /run/systemd/system ]] || die '此脚本需要运行中的 systemd。'
systemd_version=$(systemctl --version | awk 'NR == 1 {print $2}')
[[ $systemd_version =~ ^[0-9]+$ ]] && (( systemd_version >= 247 )) ||
    die '需要 systemd 247 或更新版本。'

case $(uname -m) in
    x86_64)
        archive='Xray-linux-64.zip'
        sha256='b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82'
        ;;
    aarch64)
        archive='Xray-linux-arm64-v8a.zip'
        sha256='64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be'
        ;;
    *) die '目前支持 x86_64 和 ARM64。' ;;
esac

exec 9>/run/lock/xray-vless-tesla.lock
flock -n 9 || die '已有一份部署脚本正在运行。'

packages=()
for dependency in 'curl:curl' 'jq:jq' 'openssl:openssl' 'unzip:unzip' 'ss:iproute2'; do
    command -v "${dependency%%:*}" >/dev/null || packages+=("${dependency#*:}")
done
[[ -s /etc/ssl/certs/ca-certificates.crt ]] || packages+=(ca-certificates)
if (( ${#packages[@]} )); then
    command -v apt-get >/dev/null || die '缺少依赖，请安装 curl、jq、openssl、unzip、iproute2 和 ca-certificates。'
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${packages[@]}"
fi

temp_dir=$(mktemp -d)
state_stage=''
cleanup() {
    rm -rf -- "$temp_dir"
    if [[ -n $state_stage ]]; then
        rm -rf -- "$state_stage"
    fi
}
trap cleanup EXIT

cat > "$temp_dir/service" <<UNIT
[Unit]
Description=Xray VLESS REALITY (Tesla)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
LoadCredential=config.json:${state}/config.json
ExecStart=${binary} run -config %d/config.json
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
UNIT

if [[ -e $unit || -L $unit ]]; then
    cmp -s "$unit" "$temp_dir/service" || die "已有不同的服务文件：$unit"
fi
if ! systemctl is-active --quiet "$service" && [[ -n $(ss -H -ltn "sport = :$port") ]]; then
    die "TCP ${port} 已被占用，请检查 sudo ss -ltnp 'sport = :${port}'。"
fi

# Check from the VPS itself. A successful TLS handshake need not return HTTP 200.
printf '正在验证 %s 的证书、TLS 1.3 和 HTTP/2 ALPN。\n' "$target" >&2
if ! timeout 15 openssl s_client -connect "${target}:443" -servername "$target" \
        -alpn h2 -tls1_3 -verify_hostname "$target" -verify_return_error \
        -CAfile /etc/ssl/certs/ca-certificates.crt </dev/null >"$temp_dir/tls.log" 2>&1 ||
        ! grep -Fxq 'ALPN protocol: h2' "$temp_dir/tls.log"; then
    tail -n 16 "$temp_dir/tls.log" >&2
    die "从这台 VPS 未能验证 ${target} 的 TLS 1.3、证书和 h2，部署已停止。"
fi

if [[ ! -x $binary ]]; then
    curl -fLSs --retry 3 --connect-timeout 10 --max-time 180 \
        "https://github.com/XTLS/Xray-core/releases/download/${version}/${archive}" \
        -o "$temp_dir/$archive"
    printf '%s  %s\n' "$sha256" "$temp_dir/$archive" | sha256sum --check --status ||
        die 'Xray 安装包 SHA-256 校验失败。'
    unzip -p "$temp_dir/$archive" xray > "$temp_dir/xray"
    install -d -m 0755 "${binary%/*}"
    install -m 0755 "$temp_dir/xray" "$binary"
fi

if [[ ! -e $state && ! -L $state ]]; then
    uuid=$("$binary" uuid)
    key_pair=$("$binary" x25519)
    private_key=$(awk -F ': *' '$1 == "PrivateKey" || $1 == "Private key" {print $2}' <<< "$key_pair")
    client_key=$(awk -F ': *' '$1 == "Password" || $1 == "Password (PublicKey)" || $1 == "PublicKey" || $1 == "Public key" {print $2}' <<< "$key_pair")
    [[ $private_key =~ ^[A-Za-z0-9_-]{43}$ && $client_key =~ ^[A-Za-z0-9_-]{43}$ ]] ||
        die '无法读取 Xray 生成的 REALITY 密钥对。'

    short_id=$(openssl rand -hex 8)
    state_stage=$(mktemp -d "${state}.XXXXXX")
    # Expand generated values into the file with the shell, keeping secrets out of argv.
    cat > "$state_stage/config.json" <<CONFIG
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${port},
      "protocol": "vless",
      "settings": {
        "clients": [{"id": "${uuid}", "flow": "xtls-rprx-vision"}],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "raw",
        "security": "reality",
        "realitySettings": {
          "target": "${target}:443",
          "serverNames": ["${target}"],
          "privateKey": "${private_key}",
          "shortIds": ["${short_id}"]
        }
      }
    }
  ],
  "outbounds": [{"protocol": "freedom"}]
}
CONFIG
    printf '%s\n' "$client_key" > "$state_stage/client-key"
    "$binary" run -test -config "$state_stage/config.json"
    mv -T -- "$state_stage" "$state"
    state_stage=''
fi

[[ -d $state && ! -L $state && -f $state/config.json && -f $state/client-key ]] ||
    die "已有配置不完整，请检查 $state。"
"$binary" run -test -config "$state/config.json"
jq -e --arg target "$target" --argjson port "$port" '
    .inbounds[0] |
    .port == $port and .protocol == "vless" and
    .settings.clients[0].flow == "xtls-rprx-vision" and
    .streamSettings.security == "reality" and
    .streamSettings.realitySettings.target == ($target + ":443") and
    .streamSettings.realitySettings.serverNames[0] == $target
' "$state/config.json" >/dev/null || die "现有配置已更改，请检查 $state/config.json。"
uuid=$(jq -er '.inbounds[0].settings.clients[0].id' "$state/config.json")
short_id=$(jq -er '.inbounds[0].streamSettings.realitySettings.shortIds[0]' "$state/config.json")
client_key=$(<"$state/client-key")
[[ $uuid =~ ^[[:xdigit:]-]{36}$ && $short_id =~ ^[[:xdigit:]]{16}$ && $client_key =~ ^[A-Za-z0-9_-]{43}$ ]] ||
    die '现有客户端参数格式无效。'

if [[ ! -e $unit ]]; then
    install -m 0644 "$temp_dir/service" "$unit"
fi
systemctl daemon-reload
systemctl reset-failed "$service" 2>/dev/null || true
systemctl enable --now "$service"

listening=false
for ((attempt = 0; attempt < 15; attempt++)); do
    pid=$(systemctl show -p MainPID --value "$service")
    if [[ $pid =~ ^[1-9][0-9]*$ ]] && ss -H -ltnp "sport = :$port" | grep -F "pid=${pid}," >/dev/null; then
        listening=true
        break
    fi
    sleep 1
done
if [[ $listening != true ]]; then
    journalctl -u "$service" -n 20 --no-pager >&2 || true
    die "Xray 未在 TCP ${port} 监听。修复日志中的错误后可重跑脚本，已有凭据会保留。"
fi

printf '\n已启动 %s，握手 SNI 为 %s。\n' "$service" "$target"
printf '请确认云安全组及 VPS 防火墙允许 TCP %s。Shadowrocket 链接含凭据，请妥善保管。\n' "$port"

# Installation is complete. Each embedded patch takes the lock for its own changes.
exec 9>&-
tuning_status=0
if run_tcp_patch apply; then
    :
else
    tuning_status=$?
    printf '自动 BBR/FQ 和 TCP keepalive 调优失败（退出码 %s）。\n' "$tuning_status" >&2
fi

if ! systemctl is-active --quiet "$service"; then
    die 'Xray 安装后未保持运行，请检查上面的调优错误和服务日志。'
fi
if run_stability_patch apply; then
    :
else
    stability_status=$?
    printf '自动 MTU 稳定性补丁应用失败（退出码 %s）。\n' "$stability_status" >&2
    if (( tuning_status == 0 )); then
        tuning_status=$stability_status
    fi
fi

printf 'Shadowrocket 导入链接\n'
run_tcp_patch link "$public_ip"
exit "$tuning_status"
