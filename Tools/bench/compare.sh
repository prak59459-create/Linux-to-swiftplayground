#!/bin/bash
# Run the benchmark several times per emulator binary and report the best total.
#   Tools/bench/compare.sh <kernel Image> <rootfs dir> <runs> <rvemu>...
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
KERNEL=$1; ROOT=$2; RUNS=$3; shift 3
for emu in "$@"; do
  best=999; all=""
  for i in $(seq "$RUNS"); do
    t=$("$HERE/run.sh" "$emu" "$KERNEL" "$ROOT" 2>&1 | grep -a "^  total" | awk '{print $2}')
    all="$all $t"
    best=$(echo "$t $best" | awk '{print ($1 < $2) ? $1 : $2}')
  done
  echo "$emu: best $best s (runs:$all)"
done
