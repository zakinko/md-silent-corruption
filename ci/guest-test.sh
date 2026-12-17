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

array_sum() {	# md5 of the 16 MiB written, read through the array, uncached
	dd if=/dev/md0 bs=64k count=256 iflag=direct 2>/dev/null | md5sum | cut -d" " -f1
}

array_read() {	# read the 16 MiB through the array, uncached; dd's status
	dd if=/dev/md0 of=/dev/null bs=64k count=256 iflag=direct 2>/dev/null
}

pin() {	# member-name|-member-name: write readfrom / -readfrom to its state
	case $1 in
	-*) echo -readfrom > /sys/block/md0/md/dev-${1#-}/state ;;
	*) echo readfrom > /sys/block/md0/md/dev-$1/state ;;
	esac
}

# Reads pinned to one member return what that member holds: the corrupted
# copy through the bad member, the correct one through a good member.
read_from_case() {
	zero=$(dd if=/dev/zero bs=64k count=256 2>/dev/null | md5sum | cut -d" " -f1)
	sum=$(member_sum md0 $bad)
	echo "  $bad holds md5=$sum"
	expect "$name: the bad member holds corrupted data" \
		$([ "$sum" != "$zero" ]; echo $?)

	pin $bad; rc=$?
	sum=$(array_sum)
	echo "  pinned to $bad: rc=$rc md5=$sum state=$(cat /sys/block/md0/md/dev-$bad/state)"
	expect "$name: pinned to the bad member, the array returns its data" \
		$([ $rc -eq 0 ] && [ "$sum" = "$(member_sum md0 $bad)" ] && [ "$sum" != "$zero" ]; echo $?)

	pin vdb; rc=$?
	sum=$(array_sum)
	echo "  pinned to vdb: rc=$rc md5=$sum"
	expect "$name: pinned to a good member, the array returns correct data" \
		$([ $rc -eq 0 ] && [ "$sum" = "$zero" ]; echo $?)
	expect "$name: pinning one member unpins the other" \
		$(grep -q readfrom /sys/block/md0/md/dev-$bad/state; [ $? -ne 0 ]; echo $?)

	pin -vdb; rc=$?
	n=$(cat /sys/block/md0/md/dev-*/state | grep -c readfrom)
	array_read; drc=$?
	echo "  unpinned: rc=$rc pinned=$n read=$drc"
	expect "$name: unpinning leaves no member pinned and reads work" \
		$([ $rc -eq 0 ] && [ "$n" -eq 0 ] && [ $drc -eq 0 ]; echo $?)

	# a pinned member that fails is not read; the others serve the read
	pin vdc; rc=$?
	mdadm /dev/md0 --fail /dev/vdc >/dev/null 2>&1
	array_read; drc=$?
	echo "  pinned to failed vdc: rc=$rc read=$drc"
	# md may already have removed vdc from the array, and then there is
	# nothing to note; show the note if there was one
	dmesg | grep "cannot serve read" | tail -1
	expect "$name: pinned member failed, reads fall back" \
		$([ $rc -eq 0 ] && [ $drc -eq 0 ]; echo $?)
	# once md has taken the failed member out of the array, it is no
	# longer pinned
	n=0
	while [ "$(cat /sys/block/md0/md/dev-vdc/slot)" != none ] && [ $n -lt 10 ]; do
		n=$((n + 1)); sleep 1
	done
	state=$(cat /sys/block/md0/md/dev-vdc/state)
	echo "  failed vdc: slot=$(cat /sys/block/md0/md/dev-vdc/slot) state=$state"
	expect "$name: a failed member taken out is not left pinned" \
		$(case $state in (*readfrom*) echo 1 ;; (*) echo 0 ;; esac)

	# a spare is not part of the array and cannot be pinned
	mdadm /dev/md0 --remove /dev/vdc >/dev/null 2>&1
	mdadm --grow /dev/md0 --raid-devices=3 >/dev/null 2>&1
	wipe /dev/vdc
	mdadm /dev/md0 --add /dev/vdc >/dev/null 2>&1
	slot=$(cat /sys/block/md0/md/dev-vdc/slot 2>/dev/null)
	pin vdc 2>/dev/null; rc=$?
	echo "  spare vdc: slot=$slot pin rc=$rc state=$(cat /sys/block/md0/md/dev-vdc/state)"
	expect "$name: a spare cannot be pinned" \
		$([ "$slot" = none ] && [ $rc -ne 0 ]; echo $?)
}

# A two-way mirror taken over by raid5 does not keep the pin.
takeover_case() {
	name=read-from-takeover
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "$name: create array" 1; return; }
	pin vdb; rc=$?
	echo raid5 > /sys/block/md0/md/level; lrc=$?
	state=$(cat /sys/block/md0/md/dev-vdb/state)
	echo "  pin rc=$rc level rc=$lrc level=$(cat /sys/block/md0/md/level) state=$state"
	expect "$name: raid5 is not left with the pin" \
		$([ $rc -eq 0 ] && [ $lrc -eq 0 ] &&
		  case $state in (*readfrom*) false ;; esac; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

# A member of an array that has not been started has no personality to
# honour the pin, and the level may still be changed before it starts.
inactive_case() {
	name=read-from-inactive
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "$name: create array" 1; return; }
	mdadm --stop /dev/md0 >/dev/null 2>&1
	# one of two members, added incrementally: mdadm keeps the array
	# assembled but does not start it until the other one turns up
	mdadm -I /dev/vda >/dev/null 2>&1
	md=
	for d in /sys/block/md*/md/dev-vda; do
		[ -d "$d" ] && md=${d#/sys/block/} && md=${md%%/*}
	done
	m=/sys/block/$md/md
	astate=$(cat $m/array_state 2>/dev/null)
	# give it what a raid1 member of a started array has, so that only
	# the array not running is left to refuse the pin
	echo raid1 > $m/level 2>/dev/null
	echo 2 > $m/raid_disks 2>/dev/null
	echo 0 > $m/dev-vda/slot 2>/dev/null
	echo readfrom > $m/dev-vda/state 2>/dev/null; rc=$?
	state=$(cat $m/dev-vda/state 2>/dev/null)
	echo "  md=$md array_state=$astate level=$(cat $m/level 2>/dev/null) slot=$(cat $m/dev-vda/slot 2>/dev/null) pin rc=$rc state=$state"
	expect "$name: the array is not started, a raid1 with vda in slot 0" \
		$([ -n "$md" ] && [ "$astate" = inactive ] &&
		  [ "$(cat $m/level)" = raid1 ] && [ "$(cat $m/dev-vda/slot)" = 0 ]; echo $?)
	expect "$name: a member of an array not started cannot be pinned" \
		$([ -n "$md" ] && [ $rc -ne 0 ] && case $state in (*readfrom*) false ;; esac; echo $?)
	[ -n "$md" ] && mdadm --stop /dev/$md >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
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

	if [ "$name" = four-way-read-from ]; then
		read_from_case
	elif [ "$name" = four-way-first-bad-repair ]; then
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
run_case four-way-read-from 4 yes
takeover_case
inactive_case

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
