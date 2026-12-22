#!/bin/bash
# The CACHE paths that scsi_debug alone does not reach, on a scsi_debug
# disk that cache-fake-ata.c changes: a SATA disk read through IDENTIFY
# DEVICE, a disk that does not return the Caching mode page, a UNIT
# ATTENTION, and a member that joins while a monitor keeps running.
# Run as root, $1 = mdadm, $2 = shim.
mdadm=$1 shim=$2 w=$(mktemp -d)
mpid=
cleanup() {
	[ -n "$mpid" ] && kill $mpid 2>/dev/null && wait $mpid 2>/dev/null
	$mdadm -S /dev/md9 2>/dev/null
	udevadm settle
	rmmod scsi_debug 2>/dev/null
}
fail() { echo "FAIL: $*"; cat $w/err $w/log $w/events 2>/dev/null; cleanup; exit 1; }
[ -d /sys/module/scsi_debug ] && { echo "scsi_debug is already loaded"; exit 1; }
modprobe scsi_debug add_host=2 per_host_store=1 dev_size_mb=64 || exit 1
udevadm settle
set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
a=$1 b=$2
ct() { cat /sys/block/$1/device/scsi_disk/*/cache_type; }
setct() { echo "$2" > /sys/block/$1/device/scsi_disk/*/cache_type; }
$mdadm -CR /dev/md9 -l1 -n2 --assume-clean --bitmap=internal \
	--metadata=1.2 /dev/$a /dev/$b || fail create
uuid=$($mdadm -D --export /dev/md9 | sed -n 's/^MD_UUID=//p')
echo "CACHE uuid=$uuid write-cache=off" > $w/c
printf '#!/bin/sh\necho "$1 $2 $3" >> %s\n' $w/events > $w/alert
chmod +x $w/alert

# once <mode> [W85]: one monitor pass with the shim on disk $a
once() {
	rm -f $w/log $w/events
	env LD_PRELOAD=$shim CACHE_FAKE_DEV=$a CACHE_FAKE=$1 CACHE_FAKE_LOG=$w/log \
		${2:+CACHE_FAKE_W85=$2} \
		$mdadm --monitor --scan --oneshot --no-sharing --config=$w/c \
		--program=$w/alert 2> $w/err
}

# SATA: CHECK POWER MODE says Active, IDENTIFY says the cache is on
# (word 85 bit 5) while sd takes it for off.  The disk is written, with
# RCD 0 as libata always reports it, whatever word 85 bit 6 says.
setct $a "write through"; setct $b "write through"
once ata 0020
grep -q "^85 e5" $w/log || fail "no CHECK POWER MODE sent"
grep -q "^85 ec" $w/log || fail "no IDENTIFY DEVICE sent"
grep -q "^1a\|^5a" $w/log && fail "MODE SENSE sent to a SATA disk"
grep -q "^CacheWarning /dev/md9 /dev/$a" $w/events ||
	fail "no CacheWarning for the cache on behind sd"
grep -q "^CacheFailed" $w/events && fail "CacheFailed for a SATA disk"
[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)', expected write through"

# SATA in Standby: not woken, nothing said, cache_type left as it is.
setct $a "write back"
once standby 0020
grep -q "^85 e5" $w/log || fail "no CHECK POWER MODE sent"
grep -q "^85 ec" $w/log && fail "IDENTIFY DEVICE sent to a disk in Standby"
grep -q "/dev/$a$" $w/events && fail "events for a disk in Standby"
[ "$(ct $a)" = "write back" ] || fail "$a changed to '$(ct $a)' in Standby"
setct $a "write through"

# SATA, cache off and look-ahead on, as sd has it: nothing to do.
setct $a "write through"
once ata 0040
grep -q "^85 ec" $w/log || fail "no IDENTIFY DEVICE sent"
grep -q "/dev/$a$" $w/events && fail "events for a disk that agrees"
[ "$(ct $a)" = "write through" ] || fail "$a changed to '$(ct $a)'"

# No Caching mode page, and cache_type is what the line asks: said once
# that it cannot be confirmed, nothing written.
once nopage
grep -q "^1a" $w/log || fail "no MODE SENSE(6)"
grep -q "^5a" $w/log || fail "no MODE SENSE(10) after ILLEGAL REQUEST"
grep -q "^CacheWarning /dev/md9 /dev/$a" $w/events ||
	fail "no CacheWarning for a disk without the page"
grep -q "^CacheFailed" $w/events && fail "CacheFailed for a disk without the page"
# ... and when it is not, cache_type is written as for any disk.
setct $a "write back"
once nopage
grep -q "^CacheFailed" $w/events && fail "CacheFailed for a disk without the page"
[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)' without the page"

# A UNIT ATTENTION is sent again once, and the answer then counts.
setct $a "write back"
once ua
[ "$(grep -c '^1a' $w/log)" = 2 ] || fail "MODE SENSE(6) not sent twice"
grep -q "^5a" $w/log && fail "MODE SENSE(10) after a UNIT ATTENTION"
[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)' after UA"

# A running monitor: a member already there is left for the ten-minute
# check, a member that joins is set on the next pass.
rm -f $w/events
$mdadm --monitor --scan --no-sharing --delay=1 --config=$w/c \
	--program=$w/alert 2> $w/err &
mpid=$!
sleep 4
setct $b "write back"
sleep 4
[ "$(ct $b)" = "write back" ] || fail "an existing member was written before the check"
$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b || fail remove
sleep 3
$mdadm /dev/md9 --re-add /dev/$b || fail re-add
for i in $(seq 100); do
	[ "$(ct $b)" = "write through" ] && break
	sleep 0.1
done
[ "$(ct $b)" = "write through" ] || fail "the member that joined is '$(ct $b)'"
echo "PASS"
cleanup
exit 0
