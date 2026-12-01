#!/bin/bash
# Boot Linux with an initramfs that runs rvbench, then power off.
#   Tools/bench/run.sh <rvemu> <kernel Image> <rootfs dir> [extra rvemu args...]
# The rootfs dir is an unpacked Alpine minirootfs (busybox); rvbench is built here.
set -euo pipefail
EMU=$1; KERNEL=$2; ROOT=$3; shift 3
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-/tmp/swiftlinux-bench}
rm -rf "$WORK/root"; mkdir -p "$WORK"
cp -a "$ROOT" "$WORK/root"
riscv64-linux-gnu-gcc -O2 -static -march=rv64gc -o "$WORK/root/rvbench" "$HERE/rvbench.c"
riscv64-linux-gnu-gcc -O2 -static -march=rv64gc -pthread -o "$WORK/root/rvsmp" "$HERE/rvsmp.c"
cat > "$WORK/root/init" <<'INIT'
#!/bin/sh
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev 2>/dev/null
n=$(grep -c ^processor /proc/cpuinfo)
echo "BENCH-START cpus=$n uptime=$(cut -d' ' -f1 /proc/uptime)"
/rvbench ${BENCH_SCALE:-3}
if [ "$n" -gt 1 ]; then
  /rvsmp; /rvsmp
  echo "parallel x$n:"
  i=0
  while [ $i -lt $n ]; do /rvbench ${BENCH_SCALE:-3} > /tmp/out$i & i=$((i+1)); done
  wait
  i=0
  while [ $i -lt $n ]; do grep total /tmp/out$i; i=$((i+1)); done
fi
echo "BENCH-END uptime=$(cut -d' ' -f1 /proc/uptime)"
poweroff -f
INIT
chmod +x "$WORK/root/init"
(cd "$WORK/root" && find . | cpio -o -H newc 2>/dev/null | gzip -1 > "$WORK/bench.cpio.gz")
"$EMU" -kernel "$KERNEL" -initrd "$WORK/bench.cpio.gz" -m 512 -nonet \
  -append "console=ttyS0 quiet" -time ${BENCH_TIMEOUT:-900} "$@" < /dev/null
