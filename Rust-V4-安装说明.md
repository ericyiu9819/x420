# VLESS 单文件安装脚本

上传 vless-install.sh 到使用 systemd 的 Debian 12 或 13。默认使用 Linux amd64 的 Rust Shoes 0.3.8 V4。主机需要可从客户端访问的公网 IPv4。使用 root 执行下列命令，普通账号可在前面加 sudo。

```bash
bash vless-install.sh
```

脚本校验内置包，缺少依赖时通过 apt 安装 Python 3、CA 证书、procps、iproute2 或 kmod。仅有一个公网 IPv4 时自动使用该地址，否则提示输入。按提示输入可从该机器访问、支持 TLS 1.3 和 HTTP/2 的 REALITY 目标站主机名。默认 TCP 443，已占用时停止。请自行在云安全组及防火墙放行所选端口，保留 SSH 管理入口。

也可传入全部参数，先将下面的 IP 和主机名占位符替换成自己的值。NAT 主机请明确指定映射后的公网 IP，内外端口需一致。

```bash
bash vless-install.sh --ip '公网IPv4' --target '目标站主机名' --port 443
```

Rust 入口使用 VLESS、REALITY 和 Vision，启用 SHOES_PACING=adaptive，按连接动态调速。由内置 Rust 程序生成密钥并校验配置，服务为 vless-rust-v4.service，开机自动启动并在失败时重启。不需要下载 Xray 或编译 Rust。终端显示以 IP 命名的链接。链接与 /opt/vless-rust-v4/current/ 下的客户端和服务端配置均含凭据，请勿公开。

## 默认网络设置

安装时自动尝试设置主机默认拥塞控制 BBR、默认队列 FQ，并将 TCP 自动发送缓冲上限提高到至少 8 MiB。保留原最小值、初始值和更高的上限，不设固定单流速率。以上设置影响整台主机。Rust V4 的每连接动态调速仍然开启。

Rust 安装先校验配置，再逐项备份、写入和读回。内核不支持、无权限或对应设置由 Xray 管理时，会提示并跳过相关项。首次服务启动失败时尝试恢复本次修改。安装和 status 会显示当前内核值及 tc 报告的实际网卡队列。只调整默认队列，不强制替换在用队列。实际队列可能仍为 fq_codel、noqueue 或其他类型。重启后建议再检查一次。

Rust 的备份在 /opt/vless-rust-v4/ 下的 sysctl-before.json 和 buffer-before.json。持久设置在 /etc/sysctl.d/ 下的 98-vless-rust-v4.conf 和 98-vless-rust-v4-buffer.conf。重复安装保留首份备份和现有密钥，重新尝试缺失的设置，不自动重启已运行的服务。若要让已有监听套接字重新读取默认拥塞算法，可在低流量时执行 `systemctl restart vless-rust-v4.service`，已有连接会中断。

共享主机可用 `bash vless-install.sh --no-tune` 跳过本次 Rust 主机调优。该选项不撤销已应用的设置。手动撤销后再次普通安装会重新尝试启用。

## 管理

| 命令 | 行为 |
|---|---|
| `bash vless-install.sh status` | 检查服务、主机默认网络参数和实际队列 |
| `bash vless-install.sh check` | 验证程序、配置、目标站和本机监听，不代表公网可达 |
| `bash vless-install.sh link` | 重新显示导入链接 |
| `bash vless-install.sh video-status` | 查看活动连接的 RTT、重传字节比例和窗口限制 |
| `bash vless-install.sh rotate` | 生成新凭据，支持 --ip、--target 和 --port，客户端需要重新导入 |
| `bash vless-install.sh rollback` | 恢复上一版凭据，旧凭据泄露时不要回滚 |
| `bash vless-install.sh bbr-on` 或 `bbr-off` | 单独启用或恢复主机默认 BBR 和 FQ，影响整台主机，不重建现有网卡队列 |
| `bash vless-install.sh buffer-on` 或 `buffer-off` | 提高或恢复 TCP 自动发送缓冲上限 |
| `bash vless-install.sh uninstall` | 尝试恢复本脚本调整的主机网络设置，停用并移除本脚本的 Rust 服务，配置及密钥保存在仅 root 可访问的归档目录 |

重复安装相同参数保留凭据。Rust 与旧版 8443 测试服务、Xray 各自独立，互不自动接管。Rust 不套用 Xray 专用套接字参数。不要让两个安装工具同时管理主机 BBR 和 FQ。

## 可选 Xray

在 amd64 或 arm64 上可明确选择 `bash vless-install.sh --xray`。该入口沿用原来的 xray-vision.service，需在线下载固定版本 Xray 或通过 --archive 指定对应官方 ZIP。安装时会在没有 BBR 管理记录的情况下尝试启用 BBR 和 FQ，并开启 Xray 视频模式，会重启该服务并将主机 TCP 自动发送缓冲上限提高至至少 8 MiB。管理时同样加 --xray，如 `bash vless-install.sh --xray status`。同机并存时请指定不同端口。

## 校验与解包

将随附的 .sha256 文件放在脚本旁，用 `sha256sum -c vless-install.sh.sha256` 核对整个文件。`bash vless-install.sh --verify` 校验内置压缩包。需要查看原始程序、改动补丁、对应源码、重建说明和许可证时，运行 `bash vless-install.sh --extract v4-files` 解到新目录。内置包不含现有 VPS 凭据。安装时请直接运行上传的文件，不要用管道把脚本送给 bash。

## 公开版构建说明

此版将 Rust 二进制只读数据中的本机构建目录替换为等长的通用路径，程序代码段未变。安装检查兼容此前发布的 V4 原始构建。仓库根目录的 install-xray-reality.sh 是原有的独立安装脚本。
