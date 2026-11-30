#!/bin/bash
# Build the bundled Alpine Linux disk image for SwiftLinux.
#
#   scripts/build-alpine-image.sh <kernel Image> <alpine-minirootfs.tar.gz>
#
# Produces SwiftLinux.swiftpm/Resources/alpine.svmz: a GPT disk with
#   p1  EFI system partition (FAT32) with \EFI\BOOT\BOOTRISCV64.EFI = kernel
#   p2  ext4 root file system "alpine-root"
# Packages are installed by booting the image once in the emulator itself.
set -euo pipefail
KERNEL=$1
MINIROOTFS=$2
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-/tmp/swiftlinux-image}
DISK_MB=${DISK_MB:-4096}
ESP_MB=64
OUT=$REPO/SwiftLinux.swiftpm/Resources/alpine.svmz

rm -rf "$WORK"
mkdir -p "$WORK/rootfs"
tar xzf "$MINIROOTFS" -C "$WORK/rootfs"
cp -a "$REPO/guest/alpine/overlay/." "$WORK/rootfs/"
cp /etc/resolv.conf "$WORK/rootfs/etc/resolv.conf" 2>/dev/null || true

# Root partition (ext4)
ROOT_MB=$((DISK_MB - ESP_MB - 2))
truncate -s ${ROOT_MB}M "$WORK/root.img"
mke2fs -q -t ext4 -L alpine-root -E lazy_itable_init=1,lazy_journal_init=1 -d "$WORK/rootfs" "$WORK/root.img"

# EFI system partition (FAT32) with the kernel as the removable-media boot loader
truncate -s ${ESP_MB}M "$WORK/esp.img"
mkfs.fat -F 32 -s 1 -n SWIFTLINUX "$WORK/esp.img" >/dev/null
mmd -i "$WORK/esp.img" ::/EFI ::/EFI/BOOT
mcopy -i "$WORK/esp.img" "$KERNEL" ::/EFI/BOOT/BOOTRISCV64.EFI

# GPT disk
truncate -s ${DISK_MB}M "$WORK/disk.img"
sgdisk -o \
  -n 1:2048:+${ESP_MB}M -t 1:ef00 -c 1:"EFI System" \
  -n 2:0:0 -t 2:8300 -c 2:alpine-root \
  "$WORK/disk.img" >/dev/null
P1=$(sgdisk -i 1 "$WORK/disk.img" | awk '/First sector/ {print $3}')
P2=$(sgdisk -i 2 "$WORK/disk.img" | awk '/First sector/ {print $3}')
dd if="$WORK/esp.img" of="$WORK/disk.img" bs=512 seek=$P1 conv=notrunc,sparse status=none
dd if="$WORK/root.img" of="$WORK/disk.img" bs=512 seek=$P2 conv=notrunc,sparse status=none
rm -f "$WORK/root.img" "$WORK/esp.img"

# Provision: boot once in the emulator and install packages from the network.
(cd "$REPO" && swift build -c release --product rvemu >/dev/null)
"$REPO/.build/release/rvemu" -kernel "$KERNEL" -m 1024 -drive "$WORK/disk.img" \
  -append "console=ttyS0 root=/dev/vda2 rw init=/sbin/swiftvm-provision" -time 1800 | tee "$WORK/provision.log"
grep -q "provisioning done" "$WORK/provision.log"
grep -q "APK FAILED" "$WORK/provision.log" && { echo "package installation failed"; exit 1; }

mkdir -p "$(dirname "$OUT")"
python3 "$REPO/scripts/svmz.py" pack "$WORK/disk.img" "$OUT"
ls -la "$OUT"
