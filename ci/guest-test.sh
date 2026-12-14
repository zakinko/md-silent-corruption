#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# A dm-flakey device stands in for a drive that writes wrong data without
# reporting an error: while "bad" it replaces byte 22 of every write with
# 0x40, which on zeroed data sets bit 6, much like the drive this was
# found on.  The array is created and the check is run with the device
# passing writes through unchanged, so that only data, not the md
# superblock, is corrupted.

fails=0
SECTORS=$(cat /sys/block/vdd/size)

dm_table() {	# name dev mode
	if [ "$3" = bad ]; then
		echo "0 $SECTORS flakey $2 0 0 86400 5 corrupt_bio_byte 22 w 64 0"
	else
		echo "0 $SECTORS linear $2 0"
	fi
}

# There is no udev in the guest: do not wait for it, and find the node
# through sysfs instead of /dev/mapper.
dm_set() {	# name dev mode
	dm_table "$1" "$2" "$3" | dmsetup reload --noudevsync "$1" &&
		dmsetup resume --noudevsync "$1"
}

dm_node() {	# name -> dm-N
	for d in /sys/block/dm-*; do
		[ "$(cat $d/dm/name)" = "$1" ] && { echo "${d##*/}"; return; }
	done
}

check_array() {	# md [action]
	action=${2:-check}
	echo $action > /sys/block/$1/md/sync_action
	sleep 1
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for check on $1"; return 1; }
		sleep 1
	done
	# it ran: last_sync_action says so, not just "idle"
	[ "$(cat /sys/block/$1/md/last_sync_action)" = $action ] ||
		{ echo "$action did not run on $1"; return 1; }
}

dev_cnt() {	# md member-name
	cat /sys/block/$1/md/dev-$2/mismatch_cnt
}

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

member_sum() {	# md member-name: md5 of the 16 MiB written, read from the member
	off=$(cat /sys/block/$1/md/dev-$2/offset)
	dd if=/dev/$2 bs=512 skip=$off count=32768 2>/dev/null | md5sum | cut -d" " -f1
}

wipe() {
	for d in "$@"; do
		dd if=/dev/zero of=$d bs=1M count=8 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

run_case() {	# name ndisks corrupt(yes|no)
	name=$1 ndisks=$2 corrupt=$3
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	bad=$(dm_node bad)
	case $ndisks in
	4f) members="/dev/$bad /dev/vda /dev/vdb /dev/vdc"; ndisks=4 ;;
	4) members="/dev/vda /dev/vdb /dev/vdc /dev/$bad" ;;
	2) members="/dev/vda /dev/$bad" ;;
	esac
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=$ndisks \
		--metadata=1.2 --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync bad; return; }

	[ "$corrupt" = yes ] && dm_set bad /dev/vdd bad
	dd if=/dev/zero of=/dev/md0 bs=64k count=256 oflag=direct 2>/dev/null
	sync
	[ "$corrupt" = yes ] && dm_set bad /dev/vdd good
	# the per-device warning is rate limited (printk's default, 10 per 5 s
	# per call site); let the previous case's burst run out first
	sleep 6

	if [ "$name" = four-way-first-bad-repair ]; then
		zero=$(dd if=/dev/zero bs=512 count=32768 2>/dev/null | md5sum | cut -d" " -f1)
		if check_array md0 repair && check_array md0 check; then
			after=$(cat /sys/block/md0/md/mismatch_cnt)
			echo "mismatch_cnt after repair=$after"
			allzero=0
			for m in /sys/block/md0/md/dev-*; do
				d=${m##*/dev-}
				sum=$(member_sum md0 $d)
				echo "  $d data md5=$sum"
				[ "$sum" = "$zero" ] || allzero=1
			done
			expect "$name: check after repair finds nothing" $([ "$after" -eq 0 ]; echo $?)
			expect "$name: every member holds the correct data" $allzero
		else
			expect "$name: repair and check complete" 1
		fi
	elif check_array md0; then
		total=$(cat /sys/block/md0/md/mismatch_cnt)
		echo "array mismatch_cnt=$total"
		for m in /sys/block/md0/md/dev-*; do
			echo "  ${m##*/} mismatch_cnt=$(cat $m/mismatch_cnt)"
		done
		badcnt=$(dev_cnt md0 $bad)
		others=0
		for m in /sys/block/md0/md/dev-*; do
			[ "${m##*/}" = "dev-$bad" ] && continue
			others=$((others + $(cat $m/mismatch_cnt)))
		done
		case "$name" in
		four-way-one-bad)
			expect "$name: array count is non-zero" $([ "$total" -gt 0 ]; echo $?)
			expect "$name: bad member is charged" $([ "$badcnt" -gt 0 ]; echo $?)
			expect "$name: good members are not charged" $([ "$others" -eq 0 ]; echo $?)
			expect "$name: log names the bad member" \
				$(dmesg | grep -q "md/raid1:md0: $bad: mismatch at sector"; echo $?)
			;;
		two-way-one-bad)
			expect "$name: bad member is charged" $([ "$badcnt" -gt 0 ]; echo $?)
			expect "$name: the other member is charged too" $([ "$others" -gt 0 ]; echo $?)
			expect "$name: log says it cannot tell" \
				$(dmesg | grep -q "cannot tell which copy is correct"; echo $?)
			;;
		four-way-clean)
			expect "$name: array count is zero" $([ "$total" -eq 0 ]; echo $?)
			expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
			;;
		esac
	else
		expect "$name: check completes" 1
	fi
	echo "--- md/raid1 log (last 3, and suppression notes)"
	dmesg | grep -E "md/raid1:md0|callbacks suppressed" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync bad
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

# ---- raid5: measurements behind the vendor raid5 features, and reshape
# interruption.  Nothing here changes the kernel; the numbers decide
# whether a feature is worth writing.

ms() {	# milliseconds since boot
	awk '{ printf "%d\n", $1 * 1000 }' /proc/uptime
}

nap() {	# short sleep, if the busybox has usleep
	usleep 50000 2>/dev/null || sleep 1
}

r5_create() {	# ndisks members...
	n=$1; shift
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=$n \
		--chunk=64 --metadata=1.2 --bitmap=none --assume-clean "$@"
}

r5_stop() {
	mdadm --stop /dev/md0 >/dev/null 2>&1
}

rd_ios() {	# dev: read ios completed
	awk '{ print $1 }' /sys/block/$1/stat
}

# A sequential read through md skips every member's parity chunk.  The
# vendor "dummy read" fills that gap by reading the parity chunk and
# throwing it away.  At best that makes every member a contiguous read,
# so compare md's read with a contiguous read of the same member span.
measure_seq_read() {
	echo "=== raid5-seq-read"
	r5_create 4 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "raid5-seq-read: create" 1; return; }
	off=$(cat /sys/block/md0/md/dev-vda/offset)
	# 96 MiB of data is 32 MiB per member, spread over 43 MiB of member
	span=43
	for i in 1 2 3; do
		echo 3 > /proc/sys/vm/drop_caches
		r0=$(rd_ios vda)
		t0=$(ms)
		dd if=/dev/md0 of=/dev/null bs=1M count=96 iflag=direct 2>/dev/null
		t1=$(ms)
		r1=$(rd_ios vda)
		for d in vda vdb vdc vdd; do
			dd if=/dev/$d of=/dev/null bs=1M skip=$((off / 2048)) \
				count=$span iflag=direct 2>/dev/null &
		done
		wait
		t2=$(ms)
		echo "MEASURE raid5-seq-read: run $i md0 96MiB $((t1 - t0)) ms" \
			"(vda read ios $((r1 - r0)));" \
			"contiguous member span 4x${span}MiB $((t2 - t1)) ms"
	done
	r5_stop
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
}

# The vendor stops the stripe cache from growing and keeps stripes whose
# parity is computed apart from delayed ones.  Both act when the cache
# is full.  Find out whether a write load fills it, and how the existing
# knob for holding back pre-reads moves the time.
measure_stripe_cache() {
	echo "=== raid5-stripe-cache"
	r5_create 4 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "raid5-stripe-cache: create" 1; return; }
	for bt in 1 0 8; do
		echo $bt > /sys/block/md0/md/preread_bypass_threshold
		: > /tmp/sca
		( while [ -e /tmp/sca ]; do
			cat /sys/block/md0/md/stripe_cache_active >> /tmp/sca
			nap
		done ) &
		sampler=$!
		t0=$(ms)
		# four streams of 4 KiB direct writes: every one is a
		# read-modify-write, plus one buffered streaming write
		pids=
		for s in 0 1 2 3; do
			dd if=/dev/urandom of=/dev/md0 bs=4k count=1500 \
				seek=$((s * 6000)) oflag=direct 2>/dev/null &
			pids="$pids $!"
		done
		dd if=/dev/zero of=/dev/md0 bs=1M count=64 seek=96 \
			conv=fsync 2>/dev/null &
		wait $pids $!
		t1=$(ms)
		mv /tmp/sca /tmp/sca.done
		wait $sampler 2>/dev/null
		peak=$(sort -n /tmp/sca.done | tail -1)
		echo "MEASURE raid5-stripe-cache: preread_bypass_threshold=$bt" \
			"$((t1 - t0)) ms, stripe_cache_active peak ${peak:-?}" \
			"of stripe_cache_size $(cat /sys/block/md0/md/stripe_cache_size)"
	done
	r5_stop
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
}

# The vendor pins md threads and raid5 stripe handling to one NUMA node.
# The md thread is an ordinary kthread and raid5wq is WQ_SYSFS, so
# both can already be placed from user space.
check_thread_placement() {
	echo "=== raid5-thread-placement"
	r5_create 4 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "raid5-thread-placement: create" 1; return; }
	pid=
	for p in /proc/[0-9]*; do
		[ "$(cat $p/comm 2>/dev/null)" = md0_raid5 ] && pid=${p#/proc/}
	done
	taskset -p 1 "$pid" >/dev/null 2>&1
	expect "raid5-thread-placement: md0_raid5 can be bound to cpu 0" \
		$(grep -q '^Cpus_allowed_list:[[:space:]]*0$' /proc/$pid/status; echo $?)
	wq=/sys/devices/virtual/workqueue/raid5wq/cpumask
	expect "raid5-thread-placement: raid5wq cpumask is writable" \
		$(echo 1 > $wq; case $(cat $wq) in (0*1|1) echo 0 ;; (*) echo 1 ;; esac)
	echo "raid5wq cpumask=$(cat $wq) sync_io_depth=$(cat /sys/block/md0/md/sync_io_depth)"
	r5_stop
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
}

# ---- reshape interruption.  Members are dm devices so that two can be
# made to fail mid-reshape and then come back, as a cable pulled from
# two drives would.

r5_sync_pct() {	# percent of sync_completed, or -1
	awk '$2 == "/" && $3 > 0 { printf "%d\n", $1 * 100 / $3; exit }
	     { print -1 }' /sys/block/md0/md/sync_completed
}

wait_reshape_pct() {	# pct timeout
	n=0
	while [ "$(r5_sync_pct)" -lt "$1" ]; do
		n=$((n + 1))
		[ $n -gt $2 ] && return 1
		sleep 1
	done
}

wait_reshape_done() {	# timeout
	n=0
	while [ "$(cat /sys/block/md0/md/reshape_position)" != none ] ||
	      [ "$(cat /sys/block/md0/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt $1 ] && return 1
		sleep 1
	done
}

r5_assemble() {	# members...
	mdadm --assemble /dev/md0 --run --quiet "$@" ||
		mdadm --assemble /dev/md0 --run --force "$@" ||
		mdadm --assemble /dev/md0 --run --force \
			--backup-file=/tmp/md0.bk --invalid-backup "$@"
}

reshape_case() {	# name fault(none|frozen|stop|two-fail)
	name=$1 fault=$2
	echo "=== $name"
	for n in a b c d; do
		dmsetup create --noudevsync r$n --table "0 $SECTORS linear /dev/vd$n 0"
	done
	A=/dev/$(dm_node ra) B=/dev/$(dm_node rb) C=/dev/$(dm_node rc) D=/dev/$(dm_node rd)
	r5_create 3 --size=24M $A $B $C ||
		{ expect "$name: create" 1; reshape_cleanup; return; }
	dd if=/dev/urandom of=/tmp/ref bs=1M count=48 2>/dev/null
	ref=$(md5sum < /tmp/ref | cut -d" " -f1)
	dd if=/tmp/ref of=/dev/md0 bs=1M oflag=direct 2>/dev/null
	sync

	mdadm /dev/md0 --add $D >/dev/null 2>&1
	echo 1000 > /sys/block/md0/md/sync_speed_max
	rm -f /tmp/md0.bk
	mdadm --grow /dev/md0 --raid-devices=4 --backup-file=/tmp/md0.bk \
		>/tmp/grow.out 2>&1 ||
		{ cat /tmp/grow.out; expect "$name: grow starts" 1; reshape_cleanup; return; }
	wait_reshape_pct 25 120 ||
		{ cat /proc/mdstat; expect "$name: reshape reaches 25%" 1; reshape_cleanup; return; }
	starts0=$(dmesg | grep -c "md: reshape of RAID array md0")

	case $fault in
	frozen)
		echo frozen > /sys/block/md0/md/sync_action
		sleep 2
		p1=$(cat /sys/block/md0/md/reshape_position)
		sleep 3
		p2=$(cat /sys/block/md0/md/reshape_position)
		echo "frozen: reshape_position $p1 then $p2"
		expect "$name: frozen holds the reshape" $([ "$p1" = "$p2" ]; echo $?)
		echo idle > /sys/block/md0/md/sync_action
		;;
	stop)
		r5_stop
		r5_assemble $A $B $C $D >/dev/null 2>&1 ||
			{ expect "$name: reassemble" 1; reshape_cleanup; return; }
		;;
	two-fail)
		for d in rb rc; do
			dmsetup reload --noudevsync $d --table "0 $SECTORS error" &&
				dmsetup resume --noudevsync $d
		done
		n=0
		until grep -q "md0 : broken" /proc/mdstat; do
			n=$((n + 1))
			[ $n -gt 30 ] && break
			sleep 1
		done
		expect "$name: array is broken after two members fail" \
			$(grep -q "md0 : broken" /proc/mdstat; echo $?)
		s1=$(cat /sys/block/md0/md/sync_completed)
		sleep 10
		s2=$(cat /sys/block/md0/md/sync_completed)
		starts1=$(dmesg | grep -c "md: reshape of RAID array md0")
		echo "MEASURE $name: after failure sync_completed '$s1' then '$s2'," \
			"reshape started $((starts1 - starts0)) more times in 10 s," \
			"reshape_position $(cat /sys/block/md0/md/reshape_position)"
		timeout 60 mdadm --stop /dev/md0 >/dev/null 2>&1
		expect "$name: broken array stops" \
			$([ ! -e /sys/block/md0/md/array_state ] ||
			  [ "$(cat /sys/block/md0/md/array_state 2>/dev/null)" = clear ]; echo $?)
		for d in rb rc; do
			dmsetup reload --noudevsync $d --table "0 $SECTORS linear /dev/vd${d#r} 0" &&
				dmsetup resume --noudevsync $d
		done
		r5_assemble $A $B $C $D >/tmp/asm.out 2>&1 ||
			{ cat /tmp/asm.out; expect "$name: reassemble with --force" 1
			  reshape_cleanup; return; }
		;;
	esac

	echo 200000 > /sys/block/md0/md/sync_speed_max
	wait_reshape_done 180 ||
		{ cat /proc/mdstat; expect "$name: reshape completes" 1; reshape_cleanup; return; }
	expect "$name: array has four members" \
		$([ "$(cat /sys/block/md0/md/raid_disks)" = 4 ]; echo $?)
	got=$(dd if=/dev/md0 bs=1M count=48 iflag=direct 2>/dev/null | md5sum | cut -d" " -f1)
	echo "$name: ref md5=$ref array md5=$got"
	expect "$name: data survives the reshape" $([ "$got" = "$ref" ]; echo $?)
	if check_array md0; then
		mm=$(cat /sys/block/md0/md/mismatch_cnt)
		echo "$name: mismatch_cnt after reshape=$mm"
		expect "$name: parity is consistent after the reshape" $([ "$mm" -eq 0 ]; echo $?)
	else
		expect "$name: check after reshape completes" 1
	fi
	reshape_cleanup
}

reshape_cleanup() {
	r5_stop
	for n in a b c d; do
		dmsetup remove --noudevsync r$n 2>/dev/null
	done
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	rm -f /tmp/ref /tmp/md0.bk
	dmesg -c >/dev/null
}

measure_seq_read
measure_stripe_cache
check_thread_placement
reshape_case raid5-reshape-clean none
reshape_case raid5-reshape-frozen frozen
reshape_case raid5-reshape-stop stop
reshape_case raid5-reshape-two-fail two-fail

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
