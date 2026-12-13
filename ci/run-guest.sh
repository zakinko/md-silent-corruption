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

# EXPECT_FAIL names the cases that must fail: a run with patches left out
# shows that the test can tell the old behaviour from the new.  A case in
# EXPECT_NO_PASS must fail every one of its checks, not just one.
if [ -z "${EXPECT_FAIL:-}" ]; then
	grep -q '^RESULT: ALL PASS' "$log"
else
	other=$(grep '^FAIL: ' "$log")
	for c in $EXPECT_FAIL; do
		grep -q "^FAIL: $c:" "$log" ||
			{ echo "expected $c to fail, it did not"; exit 1; }
		other=$(printf '%s\n' "$other" | grep -v "^FAIL: $c:" || true)
	done
	for c in ${EXPECT_NO_PASS:-}; do
		if grep "^PASS: $c:" "$log"; then
			echo "$c passed the checks above without its patches"; exit 1
		fi
	done
	if [ -n "$other" ]; then
		printf '%s\n' "$other"; echo "unexpected failures above"; exit 1
	fi
	echo "$EXPECT_FAIL failed as expected"
fi
