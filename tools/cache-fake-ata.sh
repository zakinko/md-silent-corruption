#!/bin/bash
# The CACHE paths that scsi_debug alone does not reach: a disk that
# cache-fake-ata.c makes answer as a SATA disk, in standby, without the
# Caching mode page, with UNIT ATTENTION or RECOVERED ERROR, or refusing
# writes; and, with the monitor's clock moved on, its ten-minute checks
# on arrays with and without redundancy.
# Run as root: $1 = mdadm, $2 = shim.  ONLY="name ..." runs those
# sections alone (to show a section fails when its fix is taken out).
SECTIONS="ata standby standby_y standbyfixed w87 short ua3 nopage ua recovered join slots raid1lost raid4lost raid5lost raid6one raid6lost raid10lost held resync recover reshape frozen others container wp wake resume kept refuse back probe readahead faulty journal badblock turn failturn twoarrays joinwait joinstandby joinearly event mute gone eh once lastwins noread rfail notready atamute suspended"
[ "$1" = --list ] && { echo $SECTIONS; exit 0; }
mdadm=$1 shim=$2 w=$(mktemp -d)
mpid=
speed=$(cat /proc/sys/dev/raid/speed_limit_max)
cleanup() {
	udevadm control --start-exec-queue
	[ -n "$mpid" ] && kill $mpid 2>/dev/null && wait $mpid 2>/dev/null
	mpid=
	echo $speed > /proc/sys/dev/raid/speed_limit_max
	echo 0 > /sys/module/scsi_debug/parameters/wp 2>/dev/null
	for md in /dev/md/vol /dev/md/imsm /dev/md10 /dev/md9 /dev/md127 /dev/md126; do
		$mdadm -S $md 2>/dev/null
	done
	udevadm settle
}
# udev may still hold a disk just let go of
unload() {
	for i in $(seq 10); do rmmod scsi_debug 2>/dev/null && return; sleep 1; done
	echo "scsi_debug is still in use"; return 1
}
fail() {
	echo "FAIL [$cur]: $*"
	tail -n 30 $w/err $w/log $w/events 2>/dev/null
	cleanup
	$mdadm -S /dev/md9; $mdadm -S /dev/md10; $mdadm -Ss 2>/dev/null
	udevadm settle; unload; exit 1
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
bump() { echo $(( $(cat $w/clock) + $1 )) > $w/clock; sleep 2; }
# advance <seconds>: and then past two waits for the disk written last
advance() { bump $1; bump 6; bump 6; }
# (the monitor waits 5 s by a clock of whole seconds)
# wt: when each write was made, in order; gap <min>: no two closer
wt() { grep '^w ' $w/log | awk '{print $3}'; }
gap() {
	wt | awk -v m=$1 'NR > 1 && $1 - p < m { bad = 1 } { p = $1 } END { exit bad }' ||
		{ grep '^w ' $w/log; fail "two writes closer than $1 s"; }
}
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
		# not woken: no IDENTIFY, cache_type kept, and said so once
		mk 1 2 --assume-clean /dev/$a /dev/$b
		setct $a "write back"
		CACHE_FAKE_W85=0020 once $m
		grep -q "^85 e5" $w/log || fail "no CHECK POWER MODE sent"
		grep -q "^85 ec" $w/log && fail "IDENTIFY sent in $m"
		[ "$(grep -c "$a is asleep" $w/err)" = 1 ] ||
			fail "no word that $a is skipped"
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
			# busy while md looks at the spare just added
			for i in 1 2 3 4 5; do
				$mdadm --grow /dev/md9 -n4
				[ "$(cat /sys/block/md9/md/sync_action)" = reshape ] &&
					break
				sleep 1
			done
			[ "$(cat /sys/block/md9/md/sync_action)" = reshape ] ||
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
	# the superblock's: --create leaves another in the map file
	uuid=$($mdadm -Es /dev/$a | sed -n 's/^ARRAY.*container=.*UUID=//p')
	[ -n "$uuid" ] || fail "no uuid for the volume"
	echo "volume $uuid, map: $(grep ^md126 /run/mdadm/map)"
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
	grep -q "the write cache of $a was changed back" $w/err ||
		fail "no word that $a was changed back"
	# and once more when only sd's copy was
	bump 86400
	setct $a "temporary write back"
	advance 600
	[ "$(ct $a)" = "write through" ] || fail "cache_type not set again"
	grep -q "the cache_type of $a was changed back" $w/err ||
		fail "not the word for a changed cache_type"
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
	n=$(n1a)
	echo "4096 8" > /sys/block/md9/md/dev-$a/unacknowledged_bad_blocks ||
		fail "no unacknowledged bad blocks"
	st=$(cat /sys/block/md9/md/dev-$a/state)
	echo "state with unacknowledged bad blocks: $st"
	sleep 3
	echo "4096 8" > /sys/block/md9/md/dev-$a/bad_blocks
	echo "state after: $(cat /sys/block/md9/md/dev-$a/state)"
	sleep 4
	[ "$(nw $a)" = 0 ] || fail "wrote to $a after its bad blocks were recorded"
	[ "$(n1a)" = $n ] || fail "$a was taken for a new member"
fi

if sec turn; then
	# one disk of an array a pass
	mk 1 2 --assume-clean /dev/$a /dev/$b
	# --oneshot comes back for the second
	setct $a "write back"; setct $b "write back"
	once ""
	[ "$(ct $a)" = "write through" ] && [ "$(ct $b)" = "write through" ] ||
		fail "not both written: $(ct $a), $(ct $b)"
	[ "$(wt | wc -l)" = 2 ] || fail "$(wt | wc -l) writes"
	gap 3.9
fi

if sec failturn; then
	# a write that fails counts as one: the next disk waits all the same
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon wfail
	for x in $a $b $c; do setct $x "write back"; done
	: > $w/log
	bump 600; sleep 14
	[ "$(nw $a)" -ge 1 ] || fail "$a was not tried"
	[ "$(ct $b)" = "write through" ] && [ "$(ct $c)" = "write through" ] ||
		fail "the others were not set: $(ct $b), $(ct $c)"
	gap 3.9
fi

# pair: md9 and md10 on the first and second partitions of $a and $b,
# a line for each
pair() {
	for x in $a $b; do
		$mdadm --zero-superblock /dev/$x 2>/dev/null
		wipefs -qa /dev/$x
		printf 'label: gpt\n,60M\n,60M\n' | sfdisk -q /dev/$x ||
			fail "sfdisk $x"
	done
	udevadm settle
	$mdadm -CR /dev/md9 -l1 -n2 --assume-clean --metadata=1.2 \
		/dev/${a}1 /dev/${b}1 || fail md9
	$mdadm -CR /dev/md10 -l1 -n2 --assume-clean --metadata=1.2 \
		/dev/${b}2 /dev/${a}2 || fail md10
	: > $w/c
	for x in md9 md10; do
		uuid=$($mdadm -D --export /dev/$x | sed -n 's/^MD_UUID=//p')
		echo "CACHE uuid=$uuid write-cache=off" >> $w/c
	done
	for x in $a $b $c $d; do setct $x "write through"; done
}
unpair() {
	$mdadm -S /dev/md10; $mdadm -S /dev/md9
	for x in $a $b; do wipefs -qa /dev/${x}1 /dev/${x}2; wipefs -qa /dev/$x; done
	udevadm settle
}

if sec twoarrays; then
	# two arrays on the same disks take one turn between them
	pair
	mon ""
	setct $a "write back"; setct $b "write back"
	: > $w/log
	bump 600; sleep 9
	[ "$(ct $a)" = "write through" ] && [ "$(ct $b)" = "write through" ] ||
		fail "not both set: $(ct $a), $(ct $b)"
	gap 3.9
	[ "$(nw $a)" = 1 ] && [ "$(nw $b)" = 1 ] ||
		fail "$(nw $a) and $(nw $b) writes"
	cleanup; unpair
fi

if sec joinwait; then
	# of two members that join at once the second waits for its turn,
	# and gets it while they are being rebuilt
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon ""
	$mdadm /dev/md9 --fail /dev/$b --fail /dev/$c
	$mdadm /dev/md9 --remove /dev/$b --remove /dev/$c || fail remove
	$mdadm --zero-superblock /dev/$b /dev/$c
	slow; sleep 3
	setct $b "write back"; setct $c "write back"
	: > $w/log
	kill -STOP $mpid		# so that one pass finds both
	$mdadm /dev/md9 --add /dev/$b --add /dev/$c || fail add
	kill -CONT $mpid
	sleep 11
	grep -q recover /sys/block/md9/md/sync_action || fail "not recovering"
	[ "$(ct $b)" = "write through" ] && [ "$(ct $c)" = "write through" ] ||
		fail "members being rebuilt are '$(ct $b)' and '$(ct $c)'"
	gap 3.9
fi

if sec joinstandby; then
	# a member that joins in standby is set once it is awake, still
	# being rebuilt
	mk 1 2 --assume-clean /dev/$a /dev/$b
	export CACHE_FAKE_W85=0020
	dev=$b mon standby
	$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b || fail remove
	$mdadm --zero-superblock /dev/$b
	slow; sleep 3
	setct $b "write back"
	$mdadm /dev/md9 --add /dev/$b || fail add
	sleep 3
	[ "$(ct $b)" = "write back" ] || fail "written in standby"
	echo ata > $w/mode
	sleep 3
	grep -q recover /sys/block/md9/md/sync_action || fail "not recovering"
	[ "$(ct $b)" = "write through" ] || fail "'$(ct $b)' once awake"
	unset CACHE_FAKE_W85
fi

if sec joinearly; then
	# a member being rebuilt when the monitor starts is set, the one the
	# array lives on is not
	mk 1 2 --assume-clean /dev/$a /dev/$b
	$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b
	$mdadm --zero-superblock /dev/$b
	slow
	$mdadm /dev/md9 --add /dev/$b || fail add
	setct $b "write back"
	mon ""
	sleep 3
	grep -q recover /sys/block/md9/md/sync_action || fail "not recovering"
	[ "$(ct $b)" = "write through" ] || fail "$b is '$(ct $b)'"
	[ "$(nw $a)" = 0 ] || fail "wrote to $a"
fi

if sec event; then
	# passes that md's events bring on do not shorten the wait
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon ""
	for x in $a $b $c; do setct $x "write back"; done
	: > $w/log
	echo 600 > $w/clock
	for i in $(seq 60); do
		echo check > /sys/block/md9/md/sync_action
		sleep 0.1
		echo idle > /sys/block/md9/md/sync_action
		sleep 0.15
	done
	sleep 2
	for x in $a $b $c; do
		[ "$(ct $x)" = "write through" ] || fail "$x is '$(ct $x)'"
	done
	gap 3.9
fi

if sec mute; then
	# a disk that does not answer after its write keeps the others from
	# being written; they are once it does
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon ""
	for x in $a $b $c; do setct $x "write back"; done
	: > $w/log
	echo wmute > $w/mode
	bump 600; bump 6; bump 6; bump 6
	[ "$(nw $a)" = 1 ] || fail "$(nw $a) writes to $a"
	n=$(wt | wc -l)
	[ "$(grep '^w ' $w/log | tail -1 | awk '{print $2}')" = "$(hctl $a)" ] ||
		fail "another disk was written after $a went mute"
	grep -q "$a does not answer after" $w/err || fail "no word on $a"
	echo > $w/mode
	for x in $b $c; do setct $x "write back"; done
	bump 600; bump 6; bump 600; bump 6; bump 6
	[ "$(ct $b)" = "write through" ] && [ "$(ct $c)" = "write through" ] ||
		fail "not set once $a answers: $(ct $b), $(ct $c)"
fi

if sec gone; then
	# md keeps a member whose disk is gone until its next I/O; the
	# other one is not written meanwhile
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mon ""
	udevadm control --stop-exec-queue	# its rules run mdadm -If
	echo 1 > /sys/block/$b/device/delete
	sleep 1
	[ "$(cat /sys/block/md9/md/degraded)" = 0 ] ||
		fail "md knows of it, nothing to test"
	setct $a "write back"
	: > $w/log
	advance 600
	[ "$(nw $a)" = 0 ] || fail "wrote to $a with $b gone"
	grep -q "no redundancy left" $w/err || fail "no word on it"
	udevadm control --start-exec-queue
	cleanup; unload || exit 1
	modprobe scsi_debug add_host=4 per_host_store=1 dev_size_mb=128
	udevadm settle
	set -- $(for h in /sys/bus/pseudo/drivers/scsi_debug/adapter*/host*/target*/*/block/*; do basename $h; done)
	a=$1 b=$2 c=$3 d=$4
fi

if sec eh; then
	# while the host is in error handling the disk is not asked and no
	# other is written
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon ""
	for x in $a $b $c; do setct $x "write back"; done
	: > $w/log
	echo eh > $w/mode
	bump 600; bump 10; bump 10
	[ "$(wt | wc -l)" = 1 ] || fail "$(wt | wc -l) writes in error handling"
	echo > $w/mode
	bump 6; bump 6; bump 6
	for x in $a $b $c; do
		[ "$(ct $x)" = "write through" ] || fail "$x is '$(ct $x)'"
	done
fi

if sec once; then
	# --oneshot ends, and writes each disk once, whatever they do
	pair
	# with md9 in the file the monitor finds md10 one pass later
	echo "ARRAY /dev/md9 UUID=$(sed -n '1s/.*uuid=\([^ ]*\).*/\1/p' $w/c)" > $w/array
	cp $w/c $w/lines
	for m in wfail wnoop wmute; do
		cp $w/lines $w/c
		[ $m = wfail ] && cat $w/array >> $w/c
		setct $a "write back"; setct $b "write back"
		once $m & p=$!
		for i in $(seq 40); do kill -0 $p 2>/dev/null || break; sleep 1; done
		kill -0 $p 2>/dev/null && { pkill -P $p; fail "--oneshot still runs with $m"; }
		[ "$(nw $a)" -le 1 ] && [ "$(nw $b)" -le 1 ] ||
			fail "$m: $(nw $a) and $(nw $b) writes"
	done
	cleanup; unpair
fi

if sec lastwins; then
	# assembly and the monitor go by the same line, also when a name is
	# only a link that udev makes
	mk 1 2 --assume-clean /dev/$a /dev/$b
	mkdir -p /run/udev/rules.d
	echo 'KERNEL=="md9", SYMLINK+="md/alias"' > /run/udev/rules.d/99-cachetest.rules
	udevadm control --reload
	for n in alias nine; do
		$mdadm -S /dev/md9; udevadm settle
		printf 'CACHE uuid=%s write-cache=off\nCACHE name=/dev/md/%s write-cache=on\n' \
			$uuid $n > $w/c
		for x in $a $b; do setct $x "write back"; done
		dv=/dev/md9; [ $n = nine ] && dv=/dev/md/nine
		udevadm control --stop-exec-queue	# the link comes late
		$mdadm -A $dv --config=$w/c /dev/$a /dev/$b || fail assemble
		udevadm control --start-exec-queue
		udevadm settle
		t=$(ct $a)
		once ""
		[ "$(ct $a)" = "$t" ] || fail "$n: '$t' by assembly, '$(ct $a)' by the monitor"
		[ $n = alias ] || [ "$t" = "write back" ] ||
			fail "the last line did not win: '$t'"
		$mdadm -S /dev/md/nine 2>/dev/null
	done
	rm -f /run/udev/rules.d/99-cachetest.rules; udevadm control --reload
fi

# reads: how often the disk's data was read
reads() { grep -c '^r' $w/log 2>/dev/null || true; }
if sec noread; then
	# lines that go by name do not have superblocks read, also for an
	# array the map file does not know
	mk 1 2 --assume-clean /dev/$a /dev/$b
	echo "CACHE name=/dev/md/other write-cache=off" > $w/c
	sed -i '/^md9 /d' /run/mdadm/map
	: > $w/log
	mon ""
	sleep 3
	[ "$(reads)" = 0 ] || fail "$(reads) reads for lines by name"
fi

if sec rfail; then
	# a superblock that cannot be read is not read again every pass
	mk 1 2 --assume-clean /dev/$a /dev/$b
	$mdadm /dev/md9 --fail /dev/$b --remove /dev/$b
	sed -i '/^md9 /d' /run/mdadm/map
	mon rfail
	n=$(reads)
	[ "$n" -gt 0 ] || fail "the superblock was not read at all"
	sleep 5
	[ "$(reads)" = "$n" ] || fail "read again: $n, then $(reads)"
	bump 600
	[ "$(reads)" -gt "$n" ] || fail "not read again after ten minutes"
fi

if sec notready; then
	# NOT READY is an answer: the others do not wait for ever
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	mon notready
	for x in $a $b $c; do setct $x "write back"; done
	bump 600; bump 6; bump 6; bump 6
	for x in $a $b $c; do
		[ "$(ct $x)" = "write through" ] || fail "$x is '$(ct $x)'"
	done
	grep -q "does not answer after" $w/err && fail "$a taken for mute"
fi

if sec atamute; then
	# a SATA disk that times out has ABORTED COMMAND from libata, which
	# is no answer
	mk 1 3 --assume-clean /dev/$a /dev/$b /dev/$c
	export CACHE_FAKE_W85=0020
	mon ata
	for x in $a $b $c; do setct $x "write back"; done
	: > $w/log
	echo atamute > $w/mode
	bump 600; bump 6; bump 6; bump 6
	[ "$(nw $a)" = 1 ] || fail "$(nw $a) writes to $a"
	[ "$(grep '^w ' $w/log | tail -1 | awk '{print $2}')" = "$(hctl $a)" ] ||
		fail "another disk was written after $a went mute"
	grep -q "$a does not answer after" $w/err || fail "no word on $a"
	unset CACHE_FAKE_W85
fi

if sec suspended; then
	# a disk runtime PM has suspended is not woken, and said so once
	mk 1 2 --assume-clean /dev/$a /dev/$b
	setct $a "write back"
	sleep 2
	p=/sys/block/$a/device/power
	echo 100 > $p/autosuspend_delay_ms; echo auto > $p/control
	sleep 2
	[ "$(cat $p/runtime_status)" = suspended ] ||
		fail "$a is $(cat $p/runtime_status), nothing to test"
	once ""
	st=$(cat $p/runtime_status)
	echo on > $p/control
	[ "$st" = suspended ] || fail "$a was woken"
	[ "$(nw $a)" = 0 ] || fail "wrote to $a"
	[ "$(grep -c "$a is asleep" $w/err)" = 1 ] ||
		fail "no word that $a is skipped"
fi

cleanup
unload || exit 1
echo "PASS:$ran"
exit 0
