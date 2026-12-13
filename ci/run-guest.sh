#!/bin/sh
# Boot the kernel with four zeroed virtio disks and run the guest test.
# Usage: run-guest.sh <bzImage> <initramfs> <log>
set -eu
kernel=$1 initrd=$2 log=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
drives=
for n in a b c d; do
	truncate -s 64M "$work/vd$n.img"
	drives="$drives -drive file=$work/vd$n.img,if=virtio,format=raw,cache=unsafe"
done
accel=tcg
[ -w /dev/kvm ] && accel=kvm
# shellcheck disable=SC2086
timeout 900 qemu-system-x86_64 -machine q35,accel=$accel -cpu max -smp 2 -m 1024 \
	-nographic -no-reboot \
	-kernel "$kernel" -initrd "$initrd" \
	-append "console=ttyS0 panic=-1 quiet loglevel=4" \
	$drives | tee "$log"
grep -q '^GUEST-DONE' "$log" || { echo "guest did not finish"; exit 1; }
grep -q '^RESULT: ALL PASS' "$log"
