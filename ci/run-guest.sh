#!/bin/sh
# Boot the kernel with seven zeroed virtio disks and run the guest test.
# vdb is smaller than the others, to be a short data column; vdf is the
# same size as vdb, and vdg smaller still.
# QEMU_SYSTEM overrides the machine (an arm64 guest, run locally).
# Usage: run-guest.sh <bzImage> <initramfs> <log>
set -eu
kernel=$1 initrd=$2 log=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
drives=
for n in a b c d e f g; do
	size=64M
	case $n in b|f) size=40M ;; g) size=24M ;; esac
	truncate -s $size "$work/vd$n.img"
	drives="$drives -drive file=$work/vd$n.img,if=virtio,format=raw,cache=unsafe"
done
accel=tcg
[ -w /dev/kvm ] && accel=kvm
# shellcheck disable=SC2086
timeout 1800 ${QEMU_SYSTEM:-qemu-system-x86_64 -machine q35,accel=$accel -cpu max} -smp 2 -m 1024 \
	-nographic -no-reboot \
	-kernel "$kernel" -initrd "$initrd" \
	-append "console=${CONSOLE:-ttyS0} panic=-1 quiet loglevel=4" \
	$drives | tee "$log"
grep -q '^GUEST-DONE' "$log" || { echo "guest did not finish"; exit 1; }

# EXPECT_FAIL names a case that must fail: a run with a patch left out
# shows that the test can tell the old behaviour from the new.
if [ -z "${EXPECT_FAIL:-}" ]; then
	grep -q '^RESULT: ALL PASS' "$log"
else
	grep -q "^FAIL: $EXPECT_FAIL:" "$log" ||
		{ echo "expected $EXPECT_FAIL to fail, it did not"; exit 1; }
	if grep '^FAIL: ' "$log" | grep -v "^FAIL: $EXPECT_FAIL:"; then
		echo "unexpected failures above"; exit 1
	fi
	echo "$EXPECT_FAIL failed as expected"
fi
