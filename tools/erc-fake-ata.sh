#!/bin/bash
# The ATA paths of the ERC line, on a scsi_debug disk that tools/erc-fake-ata.c
# makes answer like an ATA drive: lowering the timer once the drive took the
# limit, WRITE LOG EXT for a GPL drive, an abort retried and then believed,
# and an abort that came after a timeout.  Run as root, $1 = mdadm, $2 = shim.
mdadm=$1 shim=$2 w=$(mktemp -d)
fail() { echo "FAIL: $*"; cat $w/err $w/log $w/events 2>/dev/null; cleanup; exit 1; }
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
printf '#!/bin/sh\necho "$1 $2 $3" >> %s\n' $w/events > $w/alert
chmod +x $w/alert

# run <mode> [GPL]: a monitor with the shim on disk $a.  --no-sharing
# keeps it out of autorebuild.pid, so that nothing is left to remove.
run() {
	rm -f $w/log $w/events
	env LD_PRELOAD=$shim ERC_FAKE_DEV=$a ERC_FAKE=$1 ERC_FAKE_LOG=$w/log \
		${2:+ERC_FAKE_GPL=1} \
		$mdadm --monitor --scan --no-sharing --delay=1 --config=$w/c \
		--program=$w/alert 2> $w/err &
	mpid=$!
}
# waitfor <shell condition>: up to 20 seconds
waitfor() {
	local i
	for i in $(seq 200); do
		eval "$1" && return
		sleep 0.1
	done
	fail "gave up waiting for: $1"
}
stop() { kill -TERM $mpid; wait $mpid; }

echo "== taken: the timer comes down to optimal-timeout"
settimer $a 60; settimer $b 60
run ok
waitfor '[ $(timer $a) = 20 ]'
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG of 70"
grep -q 'func=1 sel=2 val=70' $w/log || fail "write timer not set"
# scsi_debug itself refuses the RTL, so its timer is not lowered, and
# that is reported for it alone
waitfor "grep -q '^ErcWarning /dev/$b ' $w/events"
grep -q "/dev/$a" $w/events && fail "an event for $a, which took the limit"
[ $(timer $b) = 60 ] || fail "$b timer $(timer $b), want 60"
stop
grep -q 'val=0' $w/log || fail "not put back to 0 on stop"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a) after stop, want 180"
cat $w/log

echo "== GPL: WRITE LOG EXT"
settimer $a 30
run ok gpl
waitfor '[ $(timer $a) = 20 ]'
stop
grep -q 'cmd=3f ext=1 func=1 sel=1 val=70' $w/log || fail "no WRITE LOG EXT"
grep -q 'cmd=b0' $w/log && fail "SMART WRITE LOG sent to a GPL drive"

echo "== aborted: twice now, once more next pass, then reported once"
settimer $a 30
run abort
waitfor "grep -q '^ErcWarning /dev/$a ' $w/events"
stop
n=$(grep -c 'func=1 sel=1 val=70' $w/log)
[ "$n" -ge 3 ] || fail "only $n tries"
[ $(grep -c 'refused an error recovery limit' $w/err) = 1 ] ||
	fail "refusal not reported exactly once"
grep -q 'cannot set' $w/err && fail "abort reported as failure"
grep -q '^ErcFailed' $w/events && fail "abort sent as ErcFailed"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

echo "== slow abort: a timeout, reported as a failure and not retried at once"
settimer $a 30
run slowabort
waitfor "grep -q '^ErcFailed /dev/$a ' $w/events"
stop
grep -q 'cannot set the error recovery limit' $w/err || fail "no failure reported"
grep -q 'refused' $w/err && fail "timeout taken for a refusal"
[ $(grep -c 'func=1 sel=1 val=70' $w/log) = 1 ] || fail "retried within the backoff"
cat $w/err

echo "== GPL drive that aborts WRITE LOG EXT: SMART WRITE LOG after two aborts"
settimer $a 30
run gplabort gpl
waitfor '[ $(timer $a) = 20 ]'
stop
grep -q 'cmd=b0 ext=0 func=1 sel=1 val=70' $w/log || fail "no SMART WRITE LOG after the aborts"
n=$(sed -n '/cmd=b0/q;/cmd=3f/p' $w/log | wc -l)
[ "$n" = 2 ] || fail "$n WRITE LOG EXT before switching, want 2"
grep -q 'refused' $w/err && fail "fallback taken for a refusal"
# the switch is kept: putting it back on stop goes through SMART at once
sed -n '/val=0/,$p' $w/log | grep -q 'cmd=3f' && fail "WRITE LOG EXT tried again"

echo "== degraded limit aborted: error recovery control turned off instead"
echo "ERC optimal=70 degraded=50 optimal-timeout=20 degraded-timeout=180" > $w/c
$mdadm /dev/md9 --fail /dev/$b || fail "cannot fail $b"
settimer $a 30
run abortnz
# the alert program is given the event and the drive, not the text
waitfor "grep -q 'turned off instead' $w/err"
stop
grep -q 'func=1 sel=1 val=50' $w/log || fail "degraded limit not tried"
grep -q 'func=1 sel=2 val=0' $w/log || fail "not turned off"
[ $(grep -c 'turned off instead' $w/err) = 1 ] || fail "reported more than once"
grep -q "^ErcWarning /dev/$a " $w/events || fail "turning it off not sent as ErcWarning"
# the value read back right after is what the drive is taken to hold
grep -q 'func=2' $w/log || fail "not read back after being set"
[ $(timer $a) = 180 ] || fail "$a timer $(timer $a), want 180"
cat $w/err

cleanup
echo PASS
