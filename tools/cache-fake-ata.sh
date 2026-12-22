#!/bin/bash
# The CACHE paths that scsi_debug alone does not reach, on a scsi_debug
# disk that cache-fake-ata.c changes: a SATA disk read through IDENTIFY
# DEVICE, a disk that does not return the Caching mode page, a UNIT
# ATTENTION or RECOVERED ERROR, a member that joins while a monitor keeps
# running, and, with the monitor's clock moved on, the checks: which
# arrays still have redundancy, a disk changed back, and a disk that
# keeps refusing.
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
modprobe raid456
modprobe scsi_debug add_host=4 per_host_store=1 dev_size_mb=64 || exit 1
udevadm settle
set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
a=$1 b=$2 c=$3
[ -n "$c" ] || fail "fewer than three scsi_debug disks"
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

# RECOVERED ERROR is an answer: the page is read, so a disk that agrees
# is not reported as beyond confirming.
setct $a "write through"; setct $b "write through"
once recovered
grep -q "^1a" $w/log || fail "no MODE SENSE(6)"
grep -q "^5a" $w/log && fail "MODE SENSE(10) after RECOVERED ERROR"
grep -q "/dev/$a$" $w/events && fail "events for a disk that answered with RECOVERED ERROR"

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
kill $mpid; wait $mpid 2>/dev/null; mpid=

# The checks, with the monitor's clock moved on by $w/clock.
echo 0 > $w/clock
# mon <mode>: a running monitor, the shim on disk $a
mon() {
	rm -f $w/log $w/events $w/err
	echo 0 > $w/clock
	env LD_PRELOAD=$shim CACHE_FAKE_DEV=$a CACHE_FAKE=$1 CACHE_FAKE_LOG=$w/log \
		CACHE_FAKE_CLOCK=$w/clock \
		$mdadm --monitor --scan --no-sharing --delay=1 --config=$w/c \
		--program=$w/alert 2> $w/err &
	mpid=$!
	sleep 3
}
monstop() { kill $mpid; wait $mpid 2>/dev/null; mpid=; }
advance() { echo $(( $(cat $w/clock) + $1 )) > $w/clock; sleep 3; }
nw() { grep -c '^w$' $w/log 2>/dev/null || true; }
# mk <level> <n> <devices...>: a new md9 and a line for it
mk() {
	$mdadm -S /dev/md9 2>/dev/null
	l=$1 n=$2; shift 2
	$mdadm -CR /dev/md9 -l$l -n$n --assume-clean --metadata=1.2 "$@" ||
		fail "create raid$l"
	uuid=$($mdadm -D --export /dev/md9 | sed -n 's/^MD_UUID=//p')
	echo "CACHE uuid=$uuid write-cache=off" > $w/c
	setct $a "write through"; setct $b "write through"; setct $c "write through"
}

# A RAID1 with a slot never filled and two members in sync has a copy to
# spare, though md counts it degraded: the check rewrites a disk.
mk 1 3 /dev/$a /dev/$b missing
[ "$(cat /sys/block/md9/md/degraded)" = 1 ] || fail "md9 not degraded"
mon ""
setct $a "write back"
sleep 2
[ "$(ct $a)" = "write back" ] || fail "written before the check"
advance 600
[ "$(ct $a)" = "write through" ] || fail "the check did not rewrite $a on a redundant RAID1"
monstop

# A RAID5 whose failed member was removed has no redundancy, though
# nothing is faulty or recovering: the check asks, and does not write.
mk 5 3 /dev/$a /dev/$b /dev/$c
mon ""
$mdadm /dev/md9 --fail /dev/$c --remove /dev/$c || fail "raid5 remove"
setct $a "write back"
sleep 2
: > $w/log
advance 600
grep -q "^1a" $w/log || fail "the check did not ask $a"
[ "$(nw)" = 0 ] || fail "wrote to a disk of a RAID5 without redundancy"
[ "$(ct $a)" = "write back" ] || fail "$a of a RAID5 without redundancy is '$(ct $a)'"
monstop

# Nor a RAID1 left with one member.
mk 1 2 /dev/$a /dev/$b
mon ""
$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b || fail "raid1 remove"
setct $a "write back"
sleep 2
: > $w/log
advance 600
grep -q "^1a" $w/log || fail "the check did not ask $a"
[ "$(nw)" = 0 ] || fail "wrote to the last disk of a RAID1"
[ "$(ct $a)" = "write back" ] || fail "the last disk of a RAID1 is '$(ct $a)'"
monstop

# A disk changed back after it was set is set again, and said so.
mk 1 2 /dev/$a /dev/$b
mon ""
setct $a "write back"
advance 600
[ "$(ct $a)" = "write through" ] || fail "not set at the first check"
grep -q "changed back" $w/err && fail "changed back said for a first write"
setct $a "write back"
advance 600
[ "$(ct $a)" = "write through" ] || fail "not set again"
grep -q "changed back" $w/err || fail "no word that $a was changed back"
monstop

# A disk that keeps refusing is tried at three checks, then once a day.
mon wfail
setct $a "write back"
advance 600; [ "$(nw)" = 1 ] || fail "first try: $(nw) writes"
advance 600; [ "$(nw)" = 2 ] || fail "second try: $(nw) writes"
advance 600; [ "$(nw)" = 3 ] || fail "third try: $(nw) writes"
grep -q "trying once a day" $w/err || fail "no word of trying once a day"
advance 600; [ "$(nw)" = 3 ] || fail "tried again before a day: $(nw) writes"
advance 86400; [ "$(nw)" = 4 ] || fail "not tried after a day: $(nw) writes"
monstop

echo "PASS"
cleanup
exit 0