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
			expect "$name: array count is non-zero" $([ "$total" -gt 0 ]; echo $?)
			expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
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

# raid5/raid6: a member whose reads fail at a few places and whose
# rewrite of those places succeeds, as a drive that remaps sectors does.
# dm-dust fails reads of the listed 4 KiB blocks and forgets a block once
# it is written.  Each block costs one correction; once the corrections
# met by normal reads pass the array's max_read_errors the member is
# failed.
#
# how: check  - the errors are met by a check, which corrects them
#               without counting them, as raid1/raid10 do;
#      read   - by reading the array, with 64 KiB chunks and the bad
#               blocks in rows where the member holds data;
#      ro     - the same reads with the array read-only: nothing is
#               rewritten, so nothing is counted.
run_rerr_case() {	# name level nbad max how
	name=$1 level=$2 nbad=$3 max=$4 how=${5:-check}
	echo "=== $name"
	case $level in
	5) dev=/dev/vdc members="/dev/vda /dev/vdb" n=3 ;;
	6) dev=/dev/vdd members="/dev/vda /dev/vdb /dev/vdc" n=4 ;;
	esac
	chunk=
	[ $how = check ] || chunk=--chunk=64
	dmsetup create --noudevsync dust --table "0 $SECTORS dust $dev 0 4096"
	d=$(dm_node dust)
	mdadm --create /dev/md0 --run --quiet --level=$level --raid-devices=$n \
		$chunk --metadata=1.2 --bitmap=none --assume-clean $members /dev/$d || {
		expect "$name: create array" 1; dmsetup remove --noudevsync dust; return; }
	expect "$name: max_read_errors defaults to 20" \
		$([ "$(cat /sys/block/md0/md/max_read_errors)" = 20 ]; echo $?)
	echo $max > /sys/block/md0/md/max_read_errors
	off=$(( $(cat /sys/block/md0/md/dev-$d/offset) / 8 ))
	k=0
	while [ $k -lt $nbad ]; do
		if [ $how = check ]; then
			# one bad block every 64 KiB, each in a stripe of its own
			b=$((off + k * 16))
		else
			# 64 KiB rows 1, 2, 4, 5, 7, ...: the third member
			# holds parity in rows 0, 3, 6, ...
			b=$((off + (k + k / 2 + 1) * 16))
		fi
		dmsetup message --noudevsync dust 0 addbadblock $b >/dev/null
		k=$((k + 1))
	done
	dmsetup message --noudevsync dust 0 enable
	sleep 6
	case $how in
	check)
		check_array md0 || true ;;
	ro)
		mdadm --readonly /dev/md0
		expect "$name: array is read-only" \
			$([ "$(cat /sys/block/md0/md/array_state)" = readonly ]; echo $?) ;;
	esac
	if [ $how != check ]; then
		timeout 120 dd if=/dev/md0 of=/dev/null bs=64k count=$((3 * nbad)) \
			iflag=direct 2>/dev/null
		echo "read rc=$?"
	fi
	state=$(cat /sys/block/md0/md/dev-$d/state)
	corrected=$(cat /sys/block/md0/md/dev-$d/errors)
	echo "$d state=$state errors=$corrected array_state=$(cat /sys/block/md0/md/array_state)"
	if [ $how = ro ]; then
		expect "$name: member is not failed" \
			$(echo "$state" | grep -qv faulty; echo $?)
		expect "$name: nothing was rewritten" \
			$([ "$corrected" -eq 0 ]; echo $?)
	elif [ $how = check ] || [ $nbad -le $max ]; then
		expect "$name: member is not failed" \
			$(echo "$state" | grep -qv faulty; echo $?)
		expect "$name: every bad block was corrected" \
			$([ "$corrected" -eq $((nbad * 8)) ]; echo $?)
	else
		expect "$name: member is failed" \
			$(echo "$state" | grep -q faulty; echo $?)
		expect "$name: log names the threshold" \
			$(dmesg | grep -q "md/raid:md0: $d: Raid device exceeded read_error threshold \[cur $((max + 1)):max $max\]"; echo $?)
	fi
	echo "--- md/raid log (last 3)"
	dmesg | grep -E "md/raid:md0" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

# a check corrects past the threshold without failing the member
run_rerr_case raid5-check-not-counted 5 8 4 check
run_rerr_case raid6-check-not-counted 6 8 4 check
# normal reads count: below the threshold first
run_rerr_case raid5-read-below-threshold 5 4 4 read
run_rerr_case raid5-read-over-threshold 5 8 4 read
run_rerr_case raid5-readonly-over-threshold 5 8 4 ro
if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
