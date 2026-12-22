#!/bin/bash
# The CACHE paths that scsi_debug alone does not reach: a disk that
# cache-fake-ata.c makes answer as a SATA disk, in standby, without the
# Caching mode page, with UNIT ATTENTION or RECOVERED ERROR, or refusing
# writes; and, with the monitor's clock moved on, its ten-minute checks
# on arrays with and without redundancy.
# Run as root: $1 = mdadm, $2 = shim.  ONLY="name ..." runs those
# sections alone (to show a section fails when its fix is taken out).
SECTIONS="ata standby standby_y standbyfixed w87 short ua3 nopage ua recovered join slots raid1lost raid4lost raid5lost raid6one raid6lost raid10lost held resync recover reshape frozen others container wp wake resume kept refuse back probe readahead faulty journal badblock turn ctime"
[ "$1" = --list ] && { echo $SECTIONS; exit 0; }
mdadm=$1 shim=$2 w=$(mktemp -d)
mpid=
speed=$(cat /proc/sys/dev/raid/speed_limit_max)
cleanup() {
	[ -n "$mpid" ] && kill $mpid 2>/dev/null && wait $mpid 2>/dev/null
	mpid=
	echo $speed > /proc/sys/dev/raid/speed_limit_max
	echo 0 > /sys/module/scsi_debug/parameters/wp 2>/dev/null
	for md in /dev/md/vol /dev/md/imsm /dev/md10 /dev/md9 /dev/md127 /dev/md126; do
		$mdadm -S $md 2>/dev/null
	done
	udevadm settle
}
fail() {
	echo "FAIL [$cur]: $*"
	tail -n 30 $w/err $w/log $w/events 2>/dev/null
	cleanup; rmmod scsi_debug 2>/dev/null; exit 1
}
[ -d /sys/module/scsi_debug ] && { echo "scsi_debug is already loaded"; exit 1; }
modprobe raid456
modprobe raid10
modprobe raid0
modprobe scsi_debug add_host=4 per_host_store=1 dev_size_mb=128 || exit 1
udevadm settle
set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
a=$1 b=$2 c=$3 d=$4
[ -n "$d" ] || fail "fewer than four scsi_debug disks"
ct() { cat /sys/block/$1/device/scsi_disk/*/cache_type; }
setct() { echo "$2" > /sys/block/$1/device/scsi_disk/*/cache_type; }
hctl() { basename $(readlink -f /sys/block/$1/device); }
printf '#!/bin/sh\necho "$1 $2 $3" >> %s\n' $w/events > $w/alert
chmod +x $w/alert

ran=
# sec <name>: run the section unless ONLY leaves it out
sec() {
	cleanup
	cur=$1
	if [ -n "$ONLY" ] && ! echo " $ONLY " | grep -q " $1 "; then
		return 1
	fi
	echo "== $1"
	ran="$ran $1"
	rm -f $w/log $w/events $w/err $w/mode
	echo 0 > $w/clock; echo 0 > $w/sleep
	return 0
}
# mk <level> <n> [mdadm options] <devices...>: a new md9 and a line for it
mk() {
	l=$1 n=$2; shift 2
	for x in $a $b $c $d; do
		$mdadm --zero-superblock /dev/$x 2>/dev/null
		wipefs -qa /dev/$x 2>/dev/null
	done
	udevadm settle
	$mdadm -CR /dev/md9 -l$l -n$n --metadata=1.2 "$@" ||
		fail "create raid$l"
	udevadm settle
	uuid=$($mdadm -D --export /dev/md9 | sed -n 's/^MD_UUID=//p')
	echo "CACHE uuid=$uuid write-cache=off" > $w/c
	for x in $a $b $c $d; do setct $x "write through"; done
}
# once <mode>: one monitor pass with the shim on disk $a
once() {
	rm -f $w/log $w/events
	env LD_PRELOAD=$shim CACHE_FAKE_DEV=${dev:-$a} CACHE_FAKE=$1 \
		CACHE_FAKE_LOG=$w/log \
		$mdadm --monitor --scan --oneshot --no-sharing --config=$w/c \
		--program=$w/alert 2> $w/err
}
# mon <mode>: a running monitor, the shim on disk ${dev:-$a}
mon() {
	echo "$1" > $w/mode
	env LD_PRELOAD=$shim CACHE_FAKE_DEV=${dev:-$a} CACHE_FAKE_FILE=$w/mode \
		CACHE_FAKE_LOG=$w/log CACHE_FAKE_CLOCK=$w/clock \
		CACHE_FAKE_SLEEP=$w/sleep \
		$mdadm --monitor --scan --no-sharing --delay=1 --config=$w/c \
		--program=$w/alert 2> $w/err &
	mpid=$!
	sleep 3
}
advance() { echo $(( $(cat $w/clock) + $1 )) > $w/clock; sleep 3; }
# nw <disk>: writes to its cache_type so far
nw() { grep -c "^w $(hctl $1) " $w/log 2>/dev/null || true; }
n1a() { grep -c '^1a' $w/log 2>/dev/null || true; }
nev() { grep -c "^$1 " $w/events 2>/dev/null || true; }
slow() { echo 1000 > /proc/sys/dev/raid/speed_limit_max; }

if sec ata; then
	# CHECK POWER MODE says Active, IDENTIFY says the cache is on while sd
	# takes it for off: written, with RCD 0 whatever word 85 bit 6 says.
	mk 1 2 --assume-clean /dev/$a /dev/$b
	CACHE_FAKE_W85=0020 once ata
	grep -q "^85 e5" $w/log || fail "no CHECK POWER MODE sent"
	grep -q "^85 ec" $w/log || fail "no IDENTIFY DEVICE sent"
	grep -q "^1a\|^5a" $w/log && fail "MODE SENSE sent to a SATA disk"
	grep -q "^CacheWarning /dev/md9 /dev/$a" $w/events ||
		fail "no CacheWarning for the cache on behind sd"
	grep -q "^CacheFailed" $w/events && fail "CacheFailed for a SATA disk"
	[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)'"
	# cache off and look-ahead on, as sd has it: nothing to do
	CACHE_FAKE_W85=0040 once ata
	grep -q "/dev/$a$" $w/events && fail "events for a disk that agrees"
	[ "$(nw $a)" = 0 ] || fail "wrote to a disk that agrees"
fi

for m in standby standby_y standbyfixed; do
	if sec $m; then
		# not woken: no IDENTIFY, nothing said, cache_type kept
		mk 1 2 --assume-clean /dev/$a /dev/$b
		setct $a "write back"
		CACHE_FAKE_W85=0020 once $m
		grep -q "^85 e5" $w/log || fail "no CHECK POWER MODE sent"
		grep -q "^85 ec" $w/log && fail "IDENTIFY sent in $m"
		grep -q "/dev/$a$" $w/events && fail "events in $m"
		[ "$(ct $a)" = "write back" ] || fail "$a changed in $m"
	fi
done

for m in w87 short ua3 nopage; do
	if sec $m; then
		# no word on the cache: cache_type as the line asks is said
		# once to be beyond confirming, and written where it is not
		mk 1 2 --assume-clean /dev/$a /dev/$b
		mode=$m; [ $m = w87 ] && mode=ata
		CACHE_FAKE_W87=0000 CACHE_FAKE_W85=0020 once $mode
		grep -q "^CacheWarning /dev/md9 /dev/$a" $w/events ||
			fail "no word that $a cannot be confirmed"
		grep -q "cannot be confirmed" $w/err ||
			fail "the warning is not the one for an unconfirmed disk"
		[ "$(nw $a)" = 0 ] || fail "wrote to $a that agrees"
		[ $m = ua3 ] && { [ "$(grep -c '^1a' $w/log)" = 3 ] ||
			fail "MODE SENSE(6) not sent three times"; }
		[ $m = nopage ] && { grep -q "^5a" $w/log ||
			fail "no MODE SENSE(10) after ILLEGAL REQUEST"; }
		setct $a "write back"
		CACHE_FAKE_W87=0000 CACHE_FAKE_W85=0020 once $mode
		grep -q "^CacheFailed" $w/events && fail "CacheFailed in $m"
		[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)' in $m"
	fi
done

if sec ua; then
	# a UNIT ATTENTION is sent again, and the answer then counts
	mk 1 2 --assume-clean /dev/$a /dev/$b
	setct $a "write back"
	once ua
	[ "$(grep -c '^1a' $w/log)" -ge 2 ] || fail "MODE SENSE(6) not sent again"
	grep -q "^5a" $w/log && fail "MODE SENSE(10) after a UNIT ATTENTION"
	[ "$(ct $a)" = "write through" ] || fail "$a is '$(ct $a)' after UA"
fi

if sec recovered; then
	# RECOVERED ERROR is an answer: a disk that agrees is not unconfirmed
	mk 1 2 --assume-clean /dev/$a /dev/$b
	once recovered
	grep -q "^1a" $w/log || fail "no MODE SENSE(6)"
	grep -q "^5a" $w/log && fail "MODE SENSE(10) after RECOVERED ERROR"
	grep -q "/dev/$a$" $w/events && fail "events for a disk that answered"
fi

if sec join; then
	# a member already there waits for the check; one that joins, still
	# recovering, is set on the next pass
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon ""
	setct $b "write back"
	sleep 3
	[ "$(ct $b)" = "write back" ] || fail "an existing member was written before the check"
	$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b || fail remove
	$mdadm --zero-superblock /dev/$b
	slow
	sleep 3
	$mdadm /dev/md9 --add /dev/$b || fail add
	for i in $(seq 50); do
		[ "$(ct $b)" = "write through" ] && break
		sleep 0.1
	done
	grep -q recover /sys/block/md9/md/sync_action ||
		fail "the member that joined is not recovering"
	[ "$(ct $b)" = "write through" ] || fail "the member that joined is '$(ct $b)'"
fi

if sec slots; then
	# a RAID1 with an empty slot and two members in sync has a copy to
	# spare, though md counts it degraded
	mk 1 3 --assume-clean /dev/$a /dev/$b missing
	[ "$(cat /sys/block/md9/md/degraded)" = 1 ] || fail "md9 not degraded"
	mon ""
	setct $a "write back"
	sleep 2
	[ "$(ct $a)" = "write back" ] || fail "written before the check"
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "not rewritten on a redundant RAID1"
fi

# lost <level> <n> <devices> -- <removed...>: after the members are
# removed the array has no redundancy: asked at the check, not written
lost() {
	l=$1 n=$2; shift 2
	devs=; while [ "$1" != -- ]; do devs="$devs $1"; shift; done; shift
	mk $l $n --assume-clean $devs
	mon ""
	for x in "$@"; do
		$mdadm /dev/md9 --fail /dev/$x --remove /dev/$x ||
			fail "remove $x"
	done
	setct $a "write back"
	sleep 2
	: > $w/log
	advance 600
	grep -q "^1a" $w/log || fail "the check did not ask $a"
	[ "$(nw $a)" = 0 ] || fail "wrote to $a of a raid$l without redundancy"
	[ "$(ct $a)" = "write back" ] || fail "$a is '$(ct $a)'"
	grep -q "no redundancy left" $w/err ||
		fail "no word that $a is left for want of redundancy"
}
# still <level> <n> <devices> -- <removed...>: still redundant: written
still() {
	l=$1 n=$2; shift 2
	devs=; while [ "$1" != -- ]; do devs="$devs $1"; shift; done; shift
	mk $l $n --assume-clean $devs
	mon ""
	for x in "$@"; do
		$mdadm /dev/md9 --fail /dev/$x --remove /dev/$x ||
			fail "remove $x"
	done
	setct $a "write back"
	sleep 2
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "not written on a redundant raid$l"
}
sec raid1lost && lost 1 2 /dev/$a /dev/$b -- $b
sec raid4lost && lost 4 3 /dev/$a /dev/$b /dev/$c -- $c
sec raid5lost && lost 5 3 /dev/$a /dev/$b /dev/$c -- $c
sec raid6one && still 6 4 /dev/$a /dev/$b /dev/$c /dev/$d -- $d
sec raid6lost && lost 6 4 /dev/$a /dev/$b /dev/$c /dev/$d -- $c $d
sec raid10lost && lost 10 4 /dev/$a /dev/$b /dev/$c /dev/$d -- $d

if sec held; then
	# the warning for a disk left for want of redundancy, once a day
	lost 5 3 /dev/$a /dev/$b /dev/$c -- $c
	advance 600
	[ "$(grep -c "of $a is not set.*no redundancy left" $w/err)" = 1 ] ||
		fail "the warning is not once a day"
fi

# busy <what>: while md9 resyncs, recovers, reshapes or waits frozen
for what in resync recover reshape frozen; do
	if sec $what; then
		slow
		case $what in
		resync)
			mk 1 2 /dev/$a /dev/$b ;;
		frozen)
			mk 1 2 /dev/$a /dev/$b
			echo frozen > /sys/block/md9/md/sync_action ;;
		recover)
			mk 1 2 --assume-clean /dev/$a /dev/$b
			$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b
			$mdadm --zero-superblock /dev/$b
			$mdadm /dev/md9 --add /dev/$b ;;
		reshape)
			mk 5 3 --assume-clean /dev/$a /dev/$b /dev/$c
			$mdadm /dev/md9 --add /dev/$d
			$mdadm --grow /dev/md9 -n4 ||
				fail "grow" ;;
		esac
		sleep 1
		echo "sync_action $(cat /sys/block/md9/md/sync_action) resync_start $(cat /sys/block/md9/md/resync_start) reshape_position $(cat /sys/block/md9/md/reshape_position)"
		mon ""
		setct $a "write back"
		sleep 2
		: > $w/log
		advance 600
		grep -q "^1a" $w/log || fail "the check did not ask $a"
		[ "$(nw $a)" = 0 ] || fail "wrote to $a during $what"
		echo $speed > /proc/sys/dev/raid/speed_limit_max
	fi
done

if sec others; then
	# a disk under another array without redundancy is not written:
	# a degraded RAID1 and a RAID0 on the second partitions
	for x in $a $b; do
		$mdadm --zero-superblock /dev/$x 2>/dev/null
		wipefs -qa /dev/$x
		printf 'label: gpt\n,60M\n,60M\n' | sfdisk -q /dev/$x ||
			fail "sfdisk $x"
	done
	udevadm settle
	for kind in 1 0; do
		$mdadm -S /dev/md10 2>/dev/null; $mdadm -S /dev/md9 2>/dev/null
		$mdadm --zero-superblock /dev/${a}1 /dev/${b}1 /dev/${a}2 /dev/${b}2 2>/dev/null
		$mdadm -CR /dev/md9 -l1 -n2 --assume-clean --metadata=1.2 \
			/dev/${a}1 /dev/${b}1 || fail "md9"
		if [ $kind = 1 ]; then
			$mdadm -CR /dev/md10 -l1 -n2 --assume-clean \
				--metadata=1.2 /dev/${a}2 /dev/${b}2 || fail "md10"
			$mdadm /dev/md10 --fail /dev/${b}2 --remove /dev/${b}2
		else
			$mdadm -CR /dev/md10 -l0 -n2 --metadata=1.2 \
				/dev/${a}2 /dev/${b}2 || fail "md10 raid0"
		fi
		uuid=$($mdadm -D --export /dev/md9 | sed -n 's/^MD_UUID=//p')
		echo "CACHE uuid=$uuid write-cache=off" > $w/c
		rm -f $w/log $w/err
		echo 0 > $w/clock
		mon ""
		setct $a "write back"
		sleep 2
		advance 600
		grep -q "^1a" $w/log || fail "the check did not ask $a"
		[ "$(nw $a)" = 0 ] || fail "wrote to $a under a raid$kind without redundancy"
		kill $mpid; wait $mpid 2>/dev/null; mpid=
	done
	$mdadm -S /dev/md10; $mdadm -S /dev/md9
	for x in $a $b; do wipefs -qa /dev/${x}1 /dev/${x}2; wipefs -qa /dev/$x; done
	udevadm settle
fi

if sec container; then
	# a member array of an IMSM container: written while it has
	# redundancy, not after a member is removed
	export IMSM_NO_PLATFORM=1 IMSM_DEVNAME_AS_SERIAL=1
	for x in $a $b; do $mdadm --zero-superblock /dev/$x 2>/dev/null; wipefs -qa /dev/$x; done
	$mdadm -CR /dev/md/imsm -e imsm -n2 /dev/$a /dev/$b ||
		fail "imsm container"
	# mdadm starts mdmon from BINDIR, where this build is not installed
	$(dirname $mdadm)/mdmon /dev/md/imsm || fail "mdmon"
	$mdadm -CR /dev/md/vol -l1 -n2 --assume-clean /dev/$a /dev/$b ||
		[ -e /dev/md/vol ] || fail "imsm volume"
	udevadm settle
	uuid=$($mdadm -D --export /dev/md/vol | sed -n 's/^MD_UUID=//p')
	echo "CACHE uuid=$uuid write-cache=off" > $w/c
	mon ""
	setct $a "write back"
	advance 600
	if [ "$(ct $a)" != "write through" ]; then
		echo "--- line: $(cat $w/c)"; cat /run/mdadm/map; cat /proc/mdstat
		$mdadm -D --export /dev/md/vol
		for x in /sys/block/md12[67]/md; do echo "$x $(cat $x/metadata_version) $(cat $x/level) $(cat $x/array_state)"; done
		kill $mpid; wait $mpid; mpid=
		echo "CACHE name=/dev/md/vol write-cache=off" > $w/c
		once ""; echo "--- by name:"; cat $w/err; cat $w/log
		echo "a is $(ct $a) after the line by name"
		fail "not written on a redundant IMSM volume"
	fi
	$mdadm /dev/md/vol --fail /dev/$b
	sleep 2
	setct $a "write back"
	: > $w/log
	advance 600
	[ "$(nw $a)" = 0 ] || fail "wrote to $a of an IMSM volume without redundancy"
	unset IMSM_NO_PLATFORM IMSM_DEVNAME_AS_SERIAL
fi

if sec wp; then
	# a write-protected disk is left alone, and tried afresh once the
	# WP bit clears
	mk 1 2 --assume-clean /dev/$a /dev/$b
	echo "CACHE uuid=$uuid write-cache=on" > $w/c
	echo 1 > /sys/module/scsi_debug/parameters/wp
	mon ""
	grep -q "write-protected" $w/err || fail "no word on the write-protected disk"
	[ "$(nw $a)" = 0 ] || fail "wrote to a write-protected disk"
	echo 0 > /sys/module/scsi_debug/parameters/wp
	advance 600
	[ "$(ct $a)" = "write back" ] || fail "not set after the WP bit cleared: '$(ct $a)'"
fi

if sec wake; then
	# asked once it is out of standby
	mk 1 2 --assume-clean /dev/$a /dev/$b
	export CACHE_FAKE_W85=0020
	mon standby
	grep -q "^85 ec" $w/log && fail "IDENTIFY sent in standby"
	echo ata > $w/mode
	advance 600
	grep -q "^85 ec" $w/log || fail "no IDENTIFY after standby"
	grep -q "^CacheWarning /dev/md9 /dev/$a" $w/events ||
		fail "no word on the cache on behind sd"
	unset CACHE_FAKE_W85
fi

if sec resume; then
	# nothing is sent for half a minute after a resume
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon ""
	setct $a "write back"
	echo 3600 > $w/sleep
	: > $w/log
	advance 600
	[ "$(n1a)" = 0 ] || fail "asked $a just after a resume"
	[ "$(ct $a)" = "write back" ] || fail "wrote just after a resume"
	advance 40
	[ "$(ct $a)" = "write through" ] || fail "not written after the resume"
fi

if sec kept; then
	# a write that does not stay is a failed try
	mk 1 2 --assume-clean /dev/$a /dev/$b
	setct $a "write back"
	once wnoop
	grep -q "^CacheFailed /dev/md9 /dev/$a" $w/events ||
		fail "no CacheFailed for a setting that did not stay"
	grep -q "did not stay" $w/err || fail "not the message for a setting that did not stay"
fi

if sec refuse; then
	# a disk that keeps refusing is tried at three checks, then once a
	# day, and said so once a day
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon wfail
	setct $a "write back"
	advance 600; [ "$(nw $a)" = 1 ] || fail "first try: $(nw $a)"
	advance 600; [ "$(nw $a)" = 2 ] || fail "second try: $(nw $a)"
	[ "$(nev CacheFailed)" = 1 ] || fail "failures said more than once a day: $(nev CacheFailed)"
	advance 600; [ "$(nw $a)" = 3 ] || fail "third try: $(nw $a)"
	grep -q "trying once a day" $w/err || fail "no word of trying once a day"
	advance 600; [ "$(nw $a)" = 3 ] || fail "tried again before a day"
	advance 86400; [ "$(nw $a)" = 4 ] || fail "not tried after a day"
fi

if sec back; then
	# a disk changed back is set again, and said so
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon ""
	setct $a "write back"
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "not set at the first check"
	grep -q "changed back" $w/err && fail "changed back said for a first write"
	setct $a "write back"
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "not set again"
	grep -q "changed back" $w/err || fail "no word that $a was changed back"
fi

if sec probe; then
	# a disk that does not answer is asked at three checks, then once a day
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon nopage
	: > $w/log
	advance 600; advance 600
	[ "$(n1a)" = 2 ] || fail "not asked at two checks: $(n1a)"
	: > $w/log
	advance 600
	[ "$(n1a)" = 0 ] || fail "asked again after three failures"
	advance 86400
	[ "$(n1a)" = 1 ] || fail "not asked after a day: $(n1a)"
fi

if sec readahead; then
	# read-ahead put back at the check
	mk 1 2 --assume-clean /dev/$a /dev/$b
	echo "CACHE uuid=$uuid read-ahead=128" > $w/c
	mon ""
	[ "$(cat /sys/block/md9/queue/read_ahead_kb)" = 128 ] || fail "read-ahead not set"
	echo 256 > /sys/block/md9/queue/read_ahead_kb
	advance 600
	[ "$(cat /sys/block/md9/queue/read_ahead_kb)" = 128 ] || fail "read-ahead not put back"
fi

if sec faulty; then
	# a faulty member's disk is not written
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	dev=$c mon ""
	$mdadm /dev/md9 --fail /dev/$c
	setct $c "write back"; setct $a "write back"
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "the working member was not written"
	[ "$(nw $c)" = 0 ] || fail "wrote to a faulty member"
	dev=
fi

if sec journal; then
	# nor a journal device's
	mk 5 3 --assume-clean --write-journal /dev/$d /dev/$a /dev/$b /dev/$c
	mon ""
	setct $d "write back"
	advance 600
	[ "$(nw $d)" = 0 ] || fail "wrote to the journal device"
fi

if sec badblock; then
	# a member in sync that md shows faulty for unrecorded bad blocks
	# still counts as there: when they are recorded it is not a member
	# that joins, and a disk of an array without redundancy is not
	# written for it
	mk 5 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon ""
	$mdadm /dev/md9 --fail /dev/$c --remove /dev/$c
	setct $a "write back"
	sleep 2
	echo "4096 8" > /sys/block/md9/md/dev-$a/unacknowledged_bad_blocks ||
		fail "no unacknowledged bad blocks"
	st=$(cat /sys/block/md9/md/dev-$a/state)
	echo "state with unacknowledged bad blocks: $st"
	sleep 3
	echo "4096 8" > /sys/block/md9/md/dev-$a/bad_blocks
	echo "state after: $(cat /sys/block/md9/md/dev-$a/state)"
	sleep 4
	[ "$(nw $a)" = 0 ] || fail "wrote to $a after its bad blocks were recorded"
fi

if sec turn; then
	# one disk of an array a pass
	mk 1 2 --assume-clean /dev/$a /dev/$b
	# --oneshot makes its passes a second apart
	setct $a "write back"; setct $b "write back"
	once ""
	[ "$(ct $a)" = "write through" ] && [ "$(ct $b)" = "write through" ] ||
		fail "not both written: $(ct $a), $(ct $b)"
	set -- $(grep '^w ' $w/log | awk '{print $3}')
	[ $# = 2 ] || fail "$# writes"
	awk -v x=$1 -v y=$2 'BEGIN { exit !(y - x >= 0.9) }' ||
		fail "both written in one pass ($1, $2)"
fi

if sec ctime; then
	# the md directory's ctime is not when the array was made
	mk 1 2 --assume-clean /dev/$a /dev/$b
	t1=$(stat -c %Z /sys/block/md9/md)
	sleep 2
	sync; echo 2 > /proc/sys/vm/drop_caches
	t2=$(stat -c %Z /sys/block/md9/md)
	echo "md9/md ctime before $t1, after drop_caches $t2"
	[ "$t1" != "$t2" ] || echo "ctime unchanged by drop_caches here"
fi

cleanup
rmmod scsi_debug
echo "PASS:$ran"
exit 0
