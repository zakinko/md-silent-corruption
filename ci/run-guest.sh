#!/bin/sh
# Usage: run-guest.sh <bzImage> <initramfs> <logdir> <without|with>
# With the patch no round may fail both members, and every round has to
# fail one.  Without it the count is only shown.
set -u
kernel=$1 initrd=$2 logs=$3 want=$4 rc=0
mkdir -p "$logs"
for c in ${CASES:-delay-0 delay-1 delay-20}; do
	log=$logs/$c.log
	timeout 900 qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp 4 -m 2G \
		-nographic -no-reboot -kernel "$kernel" -initrd "$initrd" \
		-append "console=ttyS0 panic=-1 quiet loglevel=1 log_buf_len=4M null_blk.nr_devices=0 guestcase=$c rounds=${ROUNDS:-60}" \
		< /dev/null 2>&1 | tr -d '\r' > "$log"
	echo "::group::$want patch: $c"; cat "$log"; echo "::endgroup::"
	l=$(grep "^CASE-DONE $c" "$log") || { echo "BAD $c: did not finish"; rc=1; continue; }
	echo "RESULT $want patch: $l"
	grep -q 'SETUP-FAILED' "$log" && rc=1
	[ $want = without ] && continue
	case $l in *" none=0 "*" two=0 odd=0") ;; *) rc=1 ;; esac
done
exit $rc
