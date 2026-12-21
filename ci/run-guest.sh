#!/bin/sh
# Boot the kernel with four zeroed virtio disks and run the guest test.
# QEMU_SYSTEM overrides the machine (an arm64 guest, run locally).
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
# an NVMe disk for the timeout mark on a real driver
truncate -s 64M "$work/nv.img"
drives="$drives -drive file=$work/nv.img,if=none,id=nv0,format=raw,cache=unsafe -device nvme,serial=mdtest,drive=nv0"
# a SATA disk on the q35 AHCI controller, throttled so that a 16 KiB
# write takes two seconds and outlives a one-second command timeout
truncate -s 64M "$work/sata.img"
drives="$drives -drive file=$work/sata.img,if=none,id=sata0,format=raw,cache=unsafe,throttling.bps-total=8192 -device ide-hd,drive=sata0,bus=ide.0"
accel=tcg
[ -w /dev/kvm ] && accel=kvm
# shellcheck disable=SC2086
timeout 1800 ${QEMU_SYSTEM:-qemu-system-x86_64 -machine q35,accel=$accel -cpu max} -smp 2 -m 1024 \
	-nographic -no-reboot \
	-kernel "$kernel" -initrd "$initrd" \
	-append "console=${CONSOLE:-ttyS0} panic=-1 quiet loglevel=4" \
	$drives | tee "$log"
grep -q '^GUEST-DONE' "$log" || { echo "guest did not finish"; exit 1; }

# EXPECT_FAIL lists, one per line, every item that must fail, and no
# other may: a run with a patch left out shows that the test can tell the
# old behaviour from the new, and which items tell it.
printf '%s\n' "${EXPECT_FAIL:-}" | sed '/^[[:space:]]*$/d; s/^[[:space:]]*//' |
	sort > "$work/want"
tr -d '\r' < "$log" | sed -n 's/^FAIL: //p' | sort > "$work/got"
if ! cmp -s "$work/want" "$work/got"; then
	echo "failed items differ from EXPECT_FAIL (- expected, + got):"
	diff -u "$work/want" "$work/got" | tail -n +3
	exit 1
fi
[ -s "$work/want" ] || grep -q '^RESULT: ALL PASS' "$log"
echo "failed as expected: $(wc -l < "$work/want") items"
