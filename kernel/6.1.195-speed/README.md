# Linux 6.1.195-speed

适用于 x86-64、传统 BIOS、VirtIO 块设备与网卡、ext4 根分区的精简 Linux 内核。镜像为 bzImage，文件名为 `vmlinuz-6.1.195-speed`。切换成功后，`uname -r` 应显示 `6.1.195-speed`。

默认 TCP 拥塞控制为 BBR，队列为 fq。补丁包含 FQ 单流额度补充优化，以及 mq-deadline 的可选混合写批次限制，后者默认值为 0。此次更名只调整了 `CONFIG_LOCALVERSION`，没有引入新的性能调优。

已在隔离的 QEMU 来宾中验证 systemd、ext4、VirtIO、SSH、nftables、BBR 和 fq。此配置未包含通用发行版的全部驱动。使用 UEFI、NVMe、SCSI 根盘或依赖第三方模块的系统请勿直接切换。请保留原内核和控制台恢复入口，先做一次性启动测试。安全更新需要自行重新构建。

## 下载和校验

在本目录执行 `sha256sum -c SHA256SUMS` 可校验所有文件。若只下载镜像，可在空目录使用以下命令，无需 root。命令只下载和检查文件。

```bash
curl -fLO https://raw.githubusercontent.com/ericyiu9819/x420/main/kernel/6.1.195-speed/vmlinuz-6.1.195-speed
echo '678e104e5c48946b2b8483a47ee261d85efeff318bd3a429b90c2ff662195d67  vmlinuz-6.1.195-speed' | sha256sum -c -
```

## 源码和重建

基础源码为 [Debian linux-source-6.1 6.1.195-1](https://security.debian.org/debian-security/pool/updates/main/l/linux/linux-source-6.1_6.1.195-1_all.deb)，亦可从 [Debian Snapshot](https://snapshot.debian.org/package/linux/6.1.195-1/) 查找同版本。完整改动见 `proxy.patch`，内核配置见 `config-6.1.195-speed`。许可见 [COPYING](COPYING) 和 [GPL-2.0](LICENSES/preferred/GPL-2.0)。

在 Debian 12 amd64 上准备 build-essential、bc、bison、flex、libelf-dev、libssl-dev、openssl、xz-utils、patch 和 dpkg。以普通用户运行以下命令。

```bash
bash rebuild.sh
```

脚本会校验源包、解包、应用补丁并构建镜像，不写入 /boot 或 GRUB。如果 APT 已移除该版本，请把同名 .deb 源包放在脚本旁。编译时间、工具链和自动生成的签名材料可能导致镜像哈希不同。此配置没有单独的可加载模块，空的 modules.order 符合预期。
