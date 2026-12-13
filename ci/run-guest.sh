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

# EXPECT_FAIL names the cases that must fail: a run with a patch left
# out shows that the test can tell the old behaviour from the new.
if [ -z "${EXPECT_FAIL:-}" ]; then
	grep -q '^RESULT: ALL PASS' "$log"
else
	for c in $EXPECT_FAIL; do
		grep -q "^FAIL: $c:" "$log" ||
			{ echo "expected $c to fail, it did not"; exit 1; }
	done
	unexpected=$(grep '^FAIL: ' "$log" | while read -r _ c _; do
		case " $EXPECT_FAIL " in
		(*" ${c%:} "*) ;;
		(*) echo "$c" ;;
		esac
	done)
	[ -z "$unexpected" ] || { echo "unexpected failures: $unexpected"; exit 1; }
	echo "$EXPECT_FAIL failed as expected"
fi
