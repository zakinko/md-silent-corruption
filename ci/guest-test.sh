#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.  The raid1 cases come
# first, then the raid5 lost-stripe cases at the end.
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

# --- raid5: stripes lost to bad blocks
#
# An "error" segment over the same member sectors on two members stands
# in for two drives that cannot write that area.  The region is well
# past the data offset and before the end of the 64 MiB disks.
ERR_START=65536 ERR_LEN=4096

err_create() {	# name dev
	n=$(cat /sys/block/${2#/dev/}/size)
	e=$((ERR_START + ERR_LEN))
	printf '0 %s linear %s 0\n%s %s error\n%s %s linear %s %s\n' \
		$ERR_START $2 $ERR_START $ERR_LEN $e $((n - e)) $2 $e |
		dmsetup create --noudevsync $1
}

fill_array() {	# write every MiB of md0 separately, ignoring errors
	mib=$(( $(cat /sys/block/md0/size) / 2048 ))
	i=0
	while [ $i -lt $mib ]; do
		dd if=/dev/zero of=/dev/md0 bs=1M seek=$i count=1 oflag=direct 2>/dev/null
		i=$((i + 1))
	done
	sync
}

can_write() {	# 0 if a write to the start of md0 succeeds
	dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>/dev/null
}

can_read() {
	dd if=/dev/md0 of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null
}

has_bb() {	# md member: 0 if the member has bad blocks recorded
	[ -n "$(cat /sys/block/$1/md/dev-$2/bad_blocks)" ]
}

raid5_done() {
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync e1 2>/dev/null
	dmsetup remove --noudevsync e2 2>/dev/null
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

raid5_two_members() {	# name knob
	name=$1 knob=$2
	echo "=== $name"
	err_create e1 /dev/vda
	err_create e2 /dev/vdb
	a=$(dm_node e1) b=$(dm_node e2)
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/$a /dev/$b /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo $knob > /sys/block/md0/md/lost_stripe_readonly
	fill_array
	lost=$(cat /sys/block/md0/md/stripe_lost)
	echo "stripe_lost=$lost degraded=$(cat /sys/block/md0/md/degraded)"
	for m in $a $b; do
		echo "  $m bad_blocks: $(head -2 /sys/block/md0/md/dev-$m/bad_blocks | tr '\n' ' ')"
	done
	expect "$name: both members have bad blocks" \
		$(has_bb md0 $a && has_bb md0 $b; echo $?)
	expect "$name: reads still work" $(can_read; echo $?)
	if [ $knob = 1 ]; then
		expect "$name: stripe_lost is set" $([ "$lost" = 1 ]; echo $?)
		expect "$name: writes are refused" $(can_write; [ $? != 0 ]; echo $?)
		expect "$name: log says why" \
			$(dmesg | grep -q "md/raid:md0: stripe at sector .* lost, refusing writes"; echo $?)
		echo 0 > /sys/block/md0/md/stripe_lost
		expect "$name: writes resume after clearing" $(can_write; echo $?)
	else
		expect "$name: stripe_lost stays clear" $([ "$lost" = 0 ]; echo $?)
		expect "$name: writes still accepted" $(can_write; echo $?)
		echo 1 > /sys/block/md0/md/stripe_lost
		expect "$name: writes refused when set by hand" $(can_write; [ $? != 0 ]; echo $?)
	fi
	raid5_done
}

# A member has a bad block and another member is being rebuilt: the
# rebuild reaches a stripe it cannot reconstruct.
raid5_recovery() {	# name knob
	name=$1 knob=$2
	echo "=== $name"
	err_create e1 /dev/vda
	a=$(dm_node e1)
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/$a /dev/vdb /dev/vdc || {
		expect "$name: create array" 1; raid5_done; return; }
	fill_array
	expect "$name: first member has bad blocks" $(has_bb md0 $a; echo $?)
	echo $knob > /sys/block/md0/md/lost_stripe_readonly
	mdadm /dev/md0 --fail /dev/vdc
	n=0
	until mdadm /dev/md0 --remove /dev/vdc 2>/dev/null; do
		n=$((n + 1))
		[ $n -gt 10 ] && { echo "could not remove vdc"; break; }
		sleep 1
	done
	mdadm /dev/md0 --add /dev/vdd ||
		echo "dev-*: $(ls -d /sys/block/md0/md/dev-*)"
	n=0
	while [ "$(cat /sys/block/md0/md/sync_action)" = idle ]; do
		n=$((n + 1))
		[ $n -gt 10 ] && { echo "recovery did not start"; break; }
		sleep 1
	done
	n=0
	while :; do
		act=$(cat /sys/block/md0/md/sync_action)
		[ "$act" = recover ] || break
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for recovery"; break; }
		sleep 1
	done
	lost=$(cat /sys/block/md0/md/stripe_lost)
	st=$(cat /sys/block/md0/md/dev-vdd/state)
	echo "sync_action=$act stripe_lost=$lost vdd state=$st"
	if [ $knob = 1 ]; then
		expect "$name: stripe_lost is set" $([ "$lost" = 1 ]; echo $?)
		expect "$name: recovery is frozen" $([ "$act" = frozen ]; echo $?)
		expect "$name: spare is not made active" \
			$(echo "$st" | grep -q in_sync; [ $? != 0 ]; echo $?)
		expect "$name: writes are refused" $(can_write; [ $? != 0 ]; echo $?)
	else
		expect "$name: stripe_lost stays clear" $([ "$lost" = 0 ]; echo $?)
		expect "$name: recovery completes" \
			$(echo "$st" | grep -q in_sync; echo $?)
		expect "$name: spare inherits the bad block" $(has_bb md0 vdd; echo $?)
	fi
	raid5_done
}

# negative controls first: with the switch off nothing changes
raid5_two_members raid5-knob-off-two-members 0
raid5_two_members raid5-knob-on-two-members 1
raid5_recovery raid5-knob-off-recovery 0
raid5_recovery raid5-knob-on-recovery 1

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
