#!/bin/bash
# Run as a normal user on Debian 12 x86-64. No /boot or GRUB changes.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID != 0 && $(uname -m) == x86_64 ]] || { echo 'Use a normal user on x86_64.' >&2; exit 1; }
pkg=linux-source-6.1_6.1.195-1_all.deb
want=974572b78ac55c6f32067270b9e9cf5b59e39e998e561454dfffb530bcdb3b6f
if [[ ! -f "$pkg" ]]; then
    apt-get download linux-source-6.1=6.1.195-1 || {
      echo "Place $pkg from the Debian archive next to this script. Its digest must match." >&2
      exit 1
    }
fi
echo "$want  $pkg" | sha256sum -c -
dir=$(mktemp -d "$PWD/rebuild.XXXXXXXX")
echo "Working in $dir"
dpkg-deb -x "$pkg" "$dir/pkg"
tar -C "$dir" -xf "$dir/pkg/usr/src/linux-source-6.1.tar.xz"
base=$PWD
cd "$dir/linux-source-6.1"
patch --fuzz=0 -p1 < "$base/proxy.patch"
cp "$base/config-6.1.195-speed" .config
export KBUILD_BUILD_USER=builder KBUILD_BUILD_HOST=proxy-lab
make olddefconfig
for key in TCP_CONG_BBR NET_SCH_FQ VIRTIO_PCI VIRTIO_BLK VIRTIO_NET EXT4_FS MQ_IOSCHED_DEADLINE SECCOMP NF_TABLES CPU_MITIGATIONS; do
    grep -qx "CONFIG_$key=y" .config || { echo "Missing $key"; exit 1; }
done
grep -qx 'CONFIG_DEFAULT_TCP_CONG="bbr"' .config
grep -qx 'CONFIG_DEFAULT_NET_SCH="fq"' .config
nice -n 12 make -j"${JOBS:-2}" bzImage modules
test "$(cat include/config/kernel.release)" = 6.1.195-speed
sha256sum arch/x86/boot/bzImage
echo "Built $PWD/arch/x86/boot/bzImage, no installation."

