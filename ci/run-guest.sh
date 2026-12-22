#!/bin/sh
# Usage: run-guest.sh <bzImage> <initramfs> <logdir> <without|with>
# Boots once per case.  Without the patch the crafted cases have to
# oops in md_check_no_bitmap(); with it nothing may fail.
set -u
kernel=$1 initrd=$2 logs=$3 want=$4 rc=0
mkdir -p "$logs"
[ -n "${CASES:-}" ] || CASES="plain takeover raid0-sysfs raid0-mdadm linear-sysfs linear-mdadm raid0-0.90 linear-0.90 bitmap-file bitmap-location"
for c in $CASES; do
	log=$logs/$c.log
	timeout 240 qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 2 -m 2G \
		-nographic -no-reboot -kernel "$kernel" -initrd "$initrd" \
		-append "console=ttyS0 panic=-1 quiet loglevel=1 log_buf_len=1M brd.rd_nr=4 brd.rd_size=65536 guestcase=$c" \
		< /dev/null > "$log.raw" 2>&1
	tr -d '\r' < "$log.raw" > "$log"; rm "$log.raw"
	echo "::group::$want patch: $c"; cat "$log"; echo "::endgroup::"
	if ! grep -q "^CASE-DONE $c" "$log"; then echo "BAD $c: did not finish"; rc=1; continue; fi
	f=$(grep -c '^FAIL: ' "$log") o=no
	grep -q 'RIP: .*md_check_no_bitmap' "$log" && o=yes
	good=no
	case $want/$c in
	without/raid0-*|without/linear-*) [ $o = yes ] && good=yes ;;
	without/bitmap-*) good=yes ;;
	*) [ "$f" = 0 ] && [ $o = no ] && good=yes ;;
	esac
	[ $good = yes ] || rc=1
	echo "$want patch: $c: $f failed checks, oops in md_check_no_bitmap: $o, as expected: $good"
done
exit $rc
