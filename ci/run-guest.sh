#!/bin/sh
# Usage: run-guest.sh <bzImage> <initramfs> <log> <disk size> <memory> <timeout>
set -eu
kernel=$1 initrd=$2 log=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
drives=
for n in a b c d e f; do
	size=$4
	case $n in e|f) size=10G ;; esac
	truncate -s $size "$work/vd$n.img"
	drives="$drives -drive file=$work/vd$n.img,if=virtio,format=raw,cache=none,aio=native,discard=unmap"
done
[ -w /dev/kvm ] || { echo "no kvm"; exit 1; }
# shellcheck disable=SC2086
timeout "$6" qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m "$5" \
	-nographic -no-reboot -kernel "$kernel" -initrd "$initrd" \
	-append "console=ttyS0 panic=-1 quiet loglevel=4 log_buf_len=16M hung_task_timeout_secs=60" \
	$drives | tee "$log"
grep -q 'GUEST-DONE' "$log" || { echo "guest did not finish"; exit 1; }
! grep '^FAIL: ' "$log" && grep -q '^RESULT: ALL PASS' "$log"
