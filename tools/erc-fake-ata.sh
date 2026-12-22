#!/bin/bash
# The ATA paths of the ERC line, on a scsi_debug disk that tools/erc-fake-ata.c
# makes answer like an ATA drive: lowering the timer once the drive took the
# limit, WRITE LOG EXT for a GPL drive, an abort retried and then believed,
# and an abort that came after a timeout.  Run as root, $1 = mdadm, $2 = shim.
mdadm=$1 shim=$2 w=$(mktemp -d)
fail() { echo "FAIL: $*"; cat $w/err $w/log 2>/dev/null; cleanup; exit 1; }
cleanup() {
	$mdadm -S /dev/md9 2>/dev/null
	udevadm settle
	rmmod scsi_debug 2>/dev/null
}
rmmod scsi_debug 2>/dev/null
modprobe scsi_debug add_host=2 per_host_store=1 dev_size_mb=64 || exit 1
udevadm settle
set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
a=$1 b=$2
timer() { cat /sys/block/$1/device/timeout; }
settimer() { echo $2 > /sys/block/$1/device/timeout; }
$mdadm -CR /dev/md9 -l1 -n2 --assume-clean --metadata=1.2 /dev/$a /dev/$b || fail create
echo "ERC optimal=70 degraded=0 optimal-timeout=20 degraded-timeout=180" > $w/c

# run <mode> <seconds> [GPL]: a monitor with the shim on disk $a
run() {
	rm -f /run/mdadm/autorebuild.pid $w/log
	env LD_PRELOAD=$shim ERC_FAKE_DEV=$a ERC_FAKE=$1 ERC_FAKE_LOG=$w/log \
		${3:+ERC_FAKE_GPL=1} \
		$mdadm --monitor --scan --delay=1 --config=$w/c 2> $w/err &
	mpid=$!
	sleep $2
}
stop() { kill -TERM $mpid; wait $mpid; }

echo "== taken: the timer comes down to optimal-timeout"
settimer $a 60; settimer $b 60
run ok 4
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG of 70"
grep -q 'func=1 sel=2 val=70' $w/log || fail "write timer not set"
[ $(timer $a) = 20 ] || fail "$a timer $(timer $a), want 20"
# scsi_debug itself refuses the RTL, so its timer is not lowered
[ $(timer $b) = 60 ] || fail "$b timer $(timer $b), want 60"
stop
grep -q 'val=0' $w/log || fail "not put back to 0 on stop"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a) after stop, want 180"
cat $w/log

echo "== GPL: WRITE LOG EXT"
settimer $a 30
run ok 3 gpl
stop
grep -q 'cmd=3f ext=1 func=1 sel=1 val=70' $w/log || fail "no WRITE LOG EXT"
grep -q 'cmd=b0' $w/log && fail "SMART WRITE LOG sent to a GPL drive"

echo "== aborted: twice now, once more next pass, then reported once"
settimer $a 30
run abort 5
stop
n=$(grep -c 'func=1 sel=1 val=70' $w/log)
[ "$n" -ge 3 ] || fail "only $n tries"
[ $(grep -c 'refused an error recovery limit' $w/err) = 1 ] ||
	fail "refusal not reported exactly once"
grep -q 'cannot set' $w/err && fail "abort reported as failure"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

echo "== slow abort: a timeout, reported as a failure and not retried at once"
settimer $a 30
run slowabort 9
stop
grep -q "cannot set the error recovery limit of $a" $w/err || fail "no failure reported"
grep -q 'refused' $w/err && fail "timeout taken for a refusal"
[ $(grep -c 'func=1 sel=1 val=70' $w/log) = 1 ] || fail "retried within the backoff"
cat $w/err

echo "== GPL drive that aborts WRITE LOG EXT: SMART WRITE LOG once more"
settimer $a 30
run gplabort 3 gpl
stop
grep -q 'cmd=3f ext=1 func=1 sel=1 val=70' $w/log || fail "no WRITE LOG EXT tried"
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG after the abort"
grep -q 'refused' $w/err && fail "fallback taken for a refusal"

echo "== degraded limit aborted: error recovery control turned off instead"
echo "ERC optimal=70 degraded=50 optimal-timeout=20 degraded-timeout=180" > $w/c
$mdadm /dev/md9 --fail /dev/$b || fail "cannot fail $b"
settimer $a 30
run abortnz 4
stop
grep -q 'func=1 sel=1 val=50' $w/log || fail "degraded limit not tried"
grep -q 'func=1 sel=2 val=0' $w/log || fail "not turned off"
grep -q 'turned off instead' $w/err || fail "no report of turning it off"
[ $(grep -c 'turned off instead' $w/err) = 1 ] || fail "reported more than once"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

cleanup
echo PASS
