#!/bin/bash
# The ATA paths of the ERC line, on a scsi_debug disk that tools/erc-fake-ata.c
# makes answer like an ATA drive: lowering the timer once the drive took the
# limit, WRITE LOG EXT for a GPL drive, an abort retried and then believed,
# a slow abort, and the degraded limit refused.  Run as root, $1 = mdadm,
# $2 = shim.
mdadm=$1 shim=$2 w=$(mktemp -d)
fail() { echo "FAIL: $*"; cat $w/err $w/log $w/events 2>/dev/null; exit 1; }
cleanup() {
	[ -n "$mpid" ] && kill -TERM $mpid 2>/dev/null && wait $mpid
	$mdadm -S /dev/md9 2>/dev/null
	udevadm settle
	rmmod scsi_debug 2>/dev/null
}
trap cleanup EXIT
rmmod scsi_debug 2>/dev/null
modprobe scsi_debug add_host=2 per_host_store=1 dev_size_mb=64 || exit 1
udevadm settle
set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
a=$1 b=$2
timer() { cat /sys/block/$1/device/timeout; }
settimer() { echo $2 > /sys/block/$1/device/timeout; }
$mdadm -CR /dev/md9 -l1 -n2 --assume-clean --metadata=1.2 /dev/$a /dev/$b || fail create
echo "ERC optimal=70 degraded=0 optimal-timeout=20 degraded-timeout=180" > $w/c
printf '#!/bin/sh\necho "$1 $2 $3" >> %s\n' $w/events > $w/alert
chmod +x $w/alert

# run <mode> [env...]: a monitor of md9 with the shim on disk $a.
# --no-sharing keeps it out of autorebuild.pid, so nothing is left there.
run() {
	local mode=$1
	shift
	rm -f $w/log $w/events
	env LD_PRELOAD=$shim ERC_FAKE_DEV=$a ERC_FAKE=$mode ERC_FAKE_LOG=$w/log \
		"$@" $mdadm --monitor --no-sharing --delay=1 --config=$w/c \
		--program=$w/alert /dev/md9 2> $w/err &
	mpid=$!
}
# waitfor <shell condition>: up to 30 seconds
waitfor() {
	local i
	for i in $(seq 300); do
		eval "$1" && return
		sleep 0.1
	done
	fail "gave up waiting for: $1"
}
stop() { kill -TERM $mpid; wait $mpid; mpid=; }
# an event, as the alert program gets it: name, array, drive
event() { grep -q "^$1 /dev/md9 /dev/$2 *\$" $w/events 2>/dev/null; }

echo "== taken: the timer comes down to optimal-timeout"
settimer $a 60; settimer $b 60
run ok
waitfor '[ $(timer $a) = 20 ]'
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG of 70"
grep -q 'func=1 sel=2 val=70' $w/log || fail "write timer not set"
# scsi_debug itself refuses the RTL, so its timer is not lowered, and
# that is reported for it alone
waitfor "event ErcWarning $b"
grep -q "/dev/$a" $w/events && fail "an event for $a, which took the limit"
[ $(timer $b) = 60 ] || fail "$b timer $(timer $b), want 60"
stop
grep -q 'val=0' $w/log || fail "not put back to 0 on stop"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a) after stop, want 180"
cat $w/log

echo "== GPL: WRITE LOG EXT"
settimer $a 30
run ok ERC_FAKE_GPL=1
waitfor '[ $(timer $a) = 20 ]'
stop
grep -q 'cmd=3f ext=1 func=1 sel=1 val=70' $w/log || fail "no WRITE LOG EXT"
grep -q 'cmd=b0' $w/log && fail "SMART WRITE LOG sent to a GPL drive"

echo "== aborted: twice now, once more next pass, then reported once"
settimer $a 30
run abort
waitfor "event ErcWarning $a"
stop
n=$(grep -c 'func=1 sel=1 val=70' $w/log)
[ "$n" -ge 3 ] || fail "only $n tries"
[ $(grep -c 'refused an error recovery limit' $w/err) = 1 ] ||
	fail "refusal not reported exactly once"
grep -q 'cannot set' $w/err && fail "abort reported as failure"
event ErcFailed $a && fail "abort sent as ErcFailed"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

echo "== slow abort: taken once for a refusal, then for no answer"
settimer $a 30
run slowabort
waitfor "event ErcFailed $a"
stop
grep -q 'did not answer' $w/err || fail "no failure reported"
grep -q 'refused' $w/err && fail "a second slow abort taken for a refusal"
[ $(grep -c 'func=1 sel=1 val=70' $w/log) = 2 ] || fail "not two tries"
cat $w/err

echo "== GPL drive that aborts WRITE LOG EXT: SMART WRITE LOG after two aborts"
settimer $a 30
run gplabort ERC_FAKE_GPL=1
waitfor '[ $(timer $a) = 20 ]'
stop
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG after the aborts"
n=$(sed -n '/cmd=b0/q;/cmd=3f/p' $w/log | wc -l)
[ "$n" = 2 ] || fail "$n WRITE LOG EXT before switching, want 2"
grep -q 'refused' $w/err && fail "fallback taken for a refusal"
# the switch is kept: putting it back on stop goes through SMART at once
sed -n '/val=0/,$p' $w/log | grep -q 'cmd=3f' && fail "WRITE LOG EXT tried again"

echo "== the same with SMART disabled: no switch, a refusal"
settimer $a 30
run gplabort ERC_FAKE_GPL=1 ERC_FAKE_SMARTOFF=1
waitfor "event ErcWarning $a"
stop
grep -q 'cmd=b0' $w/log && fail "SMART WRITE LOG sent with SMART disabled"

echo "== GPL drive that refuses the value both ways: no switch kept"
settimer $a 30
run abort ERC_FAKE_GPL=1
waitfor "event ErcWarning $a"
stop
grep -q 'cmd=b0' $w/log || fail "SMART WRITE LOG not tried"
sed -n '/val=0/,$p' $w/log | head -1 | grep -q 'cmd=3f' ||
	fail "SMART WRITE LOG kept after the value was refused there too"

echo "== degraded limit aborted: error recovery control turned off instead"
echo "ERC optimal=70 degraded=50 optimal-timeout=20 degraded-timeout=180" > $w/c
$mdadm /dev/md9 --fail /dev/$b || fail "cannot fail $b"
settimer $a 30
run abortnz
# the alert program is given the event, the array and the drive; the
# text goes to stderr
waitfor "grep -q 'turned off instead' $w/err"
stop
grep -q 'func=1 sel=1 val=50' $w/log || fail "degraded limit not tried"
grep -q 'func=1 sel=2 val=0' $w/log || fail "not turned off"
[ $(grep -c 'turned off instead' $w/err) = 1 ] || fail "reported more than once"
event ErcWarning $a || fail "turning it off not sent as ErcWarning"
# read back right after, which is the sign that the job is done
grep -q 'func=2' $w/log || fail "not read back after being set"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

echo PASS
