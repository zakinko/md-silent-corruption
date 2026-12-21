#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# A degraded raid5 (three of four members) is rebuilt onto a fourth disk
# while one of the three cannot read a few sectors: dm-dust stands in for
# a drive with unreadable sectors.  Recovery cannot rebuild those stripes;
# md records bad blocks and carries on.  The test checks that recovery
# finishes, that reads of the lost blocks fail, that other reads succeed,
# and that the log names the lost blocks by array sector.

fails=0

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

dm_node() {	# name -> dm-N
	for d in /sys/block/dm-*; do
		[ "$(cat $d/dm/name)" = "$1" ] && { echo "${d##*/}"; return; }
	done
}

wait_idle() {	# md
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for $1"; return 1; }
		sleep 1
	done
}

puncture_case() {
	name=raid5-recovery-puncture
	echo "=== $name"
	size=$(cat /sys/block/vda/size)
	dmsetup create --noudevsync dust --table "0 $size dust /dev/vda 0 512"
	dust=$(dm_node dust)
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--metadata=1.2 --bitmap=none --chunk=64 \
		/dev/$dust /dev/vdb /dev/vdc missing || {
		expect "$name: create array" 1; return; }
	# 16 MiB of a non-zero pattern, so that a block read back as zeroes
	# would not pass for the data
	yes md-raid5-puncture | head -c 16777216 | dd of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	echo 3 > /proc/sys/vm/drop_caches

	# Unreadable sectors on the member in slot 0, by chunk row (64 KiB
	# rows; with the left-symmetric layout row r has parity in slot
	# 3 - r % 4, and slot 3 is the one being rebuilt):
	#   rows 16, 32, 48: rebuilt slot is parity, slot 0 data -> 1 lost
	#   row 17: parity in slot 2, slots 0 and 3 both data   -> 2 lost
	#   row 19: slot 0 is parity, rebuilt slot is data      -> 1 lost
	off=$(cat /sys/block/md0/md/dev-$dust/offset)
	nbad=0
	for r in 16 17 19 32 48; do
		dmsetup message --noudevsync dust 0 addbadblock $((off + r * 128))
		nbad=$((nbad + 1))
	done
	want=6
	dmsetup message --noudevsync dust 0 enable
	dmesg -c >/dev/null

	mdadm /dev/md0 --add /dev/vdd >/dev/null
	cat /proc/mdstat
	echo "  degraded during recovery: $(cat /sys/block/md0/md/degraded)"
	sleep 1
	wait_idle md0
	cat /proc/mdstat
	deg=$(cat /sys/block/md0/md/degraded)
	expect "$name: recovery finishes and the array is not degraded" $([ "$deg" = 0 ]; echo $?)
	bb=$(cat /sys/block/md0/md/dev-vdd/bad_blocks | tr '\n' ' ')
	echo "  vdd bad_blocks: $bb"
	expect "$name: bad blocks recorded on the rebuilt member" $([ -n "$bb" ]; echo $?)

	dmesg | grep 'md/raid:md0' | head -20
	blocks=$(dmesg | sed -n 's/.*md\/raid:md0: unrecoverable I\/O read error for block \([0-9]*\)$/\1/p' | sort -un)
	echo "  named blocks: $(echo $blocks)"
	expect "$name: the log names the lost blocks" $([ -n "$blocks" ]; echo $?)

	# every named block must fail to read; a block named that reads
	# back would be a wrong name
	bad_read=0
	for b in $blocks; do
		dd if=/dev/md0 of=/dev/null bs=512 skip=$b count=8 iflag=direct 2>/dev/null &&
			{ echo "  block $b reads back"; bad_read=1; }
	done
	expect "$name: every named block fails to read" $bad_read
	# the start of the array was not touched and must read
	dd if=/dev/md0 of=/dev/null bs=64k count=8 iflag=direct 2>/dev/null
	expect "$name: other blocks still read" $?
	# without names, find a lost block by reading: there has to be one
	lost=0 lostlist=
	i=0
	while [ $i -lt 4096 ]; do
		dd if=/dev/md0 of=/dev/null bs=4096 skip=$i count=1 iflag=direct 2>/dev/null ||
			{ lost=$((lost + 1)); lostlist="$lostlist $i"; }
		i=$((i + 1))
	done
	echo "  4 KiB blocks of the first 16 MiB that fail to read: $lost"
	expect "$name: some blocks were lost" $([ $lost -gt 0 ]; echo $?)
	# each lost 4 KiB block is named exactly once
	expect "$name: as many blocks named as fail to read" \
		$([ "$(echo $blocks | wc -w)" = $lost ]; echo $?)
	expect "$name: $want blocks lost, as the layout gives" $([ $lost = $want ]; echo $?)

	# the bad block lists of every member, acknowledged and not
	sleep 3
	for m in /sys/block/md0/md/dev-*; do
		echo "  ${m##*/}: bad_blocks [$(cat $m/bad_blocks | tr '\n' ' ')]" \
			"unack [$(cat $m/unacknowledged_bad_blocks | tr '\n' ' ')]"
	done
	# the rebuilt member must carry a bad block for every lost stripe:
	# once the unreadable member is gone, the stripe would otherwise be
	# rebuilt from whatever the rebuilt member holds there
	nbb=$(cat /sys/block/md0/md/dev-vdd/bad_blocks /sys/block/md0/md/dev-vdd/unacknowledged_bad_blocks | wc -l)
	expect "$name: rebuilt member has a bad block per lost stripe" \
		$([ "$nbb" -ge $nbad ]; echo $?)
	# A write to a lost block, and to a readable block of the same
	# stripe (row 48: slot 0 lost at array sector 18432, slot 1 readable
	# at 18432 + 128).  Recorded, not judged: does a write clear the
	# puncture?
	for s in 18432 18560; do
		yes md-raid5-rewrite | head -c 4096 |
			dd of=/dev/md0 bs=512 seek=$s count=8 iflag=fullblock oflag=direct 2>/dev/null
		w=$?
		dd if=/dev/md0 of=/dev/null bs=512 skip=$s count=8 iflag=direct 2>/dev/null
		echo "  write to array sector $s: rc $w, read back rc $?"
	done
	for m in /sys/block/md0/md/dev-*; do
		echo "  after the writes ${m##*/}: bad_blocks [$(cat $m/bad_blocks | tr '\n' ' ')]"
	done
	# leave out the 4 KiB block just written if it now reads
	dd if=/dev/md0 of=/dev/null bs=4096 skip=2304 count=1 iflag=direct 2>/dev/null &&
		lostlist=$(echo $lostlist | tr ' ' '\n' | grep -vx 2304)
	mdadm /dev/md0 --fail /dev/$dust >/dev/null 2>&1
	mdadm /dev/md0 --remove /dev/$dust >/dev/null 2>&1
	echo 3 > /proc/sys/vm/drop_caches
	cat /proc/mdstat
	# the 4 KiB blocks found unreadable above, whether or not the log
	# named them; count the bytes that come back, as a failed read
	# returns none
	silent=0
	for i in $lostlist; do
		n=$(dd if=/dev/md0 bs=4096 skip=$i count=1 iflag=direct 2>/dev/null | wc -c)
		echo "  4 KiB block $i after removing the unreadable member: $n bytes"
		[ "$n" -eq 0 ] || silent=1
	done
	expect "$name: lost blocks still fail once the unreadable member is gone" $silent

	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust
}

# RAID6 rebuilding one slot while two others cannot read the same row:
# the array is only singly degraded, so the unreadable members get no
# bad block from raid5_end_read_request(); the lost blocks are still
# expected to be named and to fail to read.
raid6_case() {
	name=raid6-recovery-puncture
	echo "=== $name"
	for d in vda vdb vdc vdd; do mdadm --zero-superblock /dev/$d 2>/dev/null; done
	size=$(cat /sys/block/vda/size)
	dmsetup create --noudevsync dust1 --table "0 $size dust /dev/vda 0 512"
	dmsetup create --noudevsync dust2 --table "0 $size dust /dev/vdb 0 512"
	d1=$(dm_node dust1) d2=$(dm_node dust2)
	mdadm --create /dev/md0 --run --quiet --level=6 --raid-devices=4 \
		--metadata=1.2 --bitmap=none --chunk=64 \
		/dev/$d1 /dev/$d2 /dev/vdc missing || {
		expect "$name: create array" 1; return; }
	sleep 1
	wait_idle md0
	cat /proc/mdstat
	echo "  degraded before adding: $(cat /sys/block/md0/md/degraded)"
	for m in /sys/block/md0/md/dev-*; do
		echo "  ${m##*/}: slot $(cat $m/slot) state $(cat $m/state)"
	done
	yes md-raid6-puncture | head -c 16777216 | dd of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	echo 3 > /proc/sys/vm/drop_caches
	# rows 17 and 33: P in slot 2, Q in slot 3 (rebuilt), data in the
	# two unreadable slots 0 and 1 -> 2 lost blocks a row
	for n in dust1 dust2; do
		dn=$(dm_node $n)
		off=$(cat /sys/block/md0/md/dev-$dn/offset)
		for r in 17 33; do
			dmsetup message --noudevsync $n 0 addbadblock $((off + r * 128))
		done
		dmsetup message --noudevsync $n 0 enable
	done
	dmesg -c >/dev/null
	mdadm /dev/md0 --add /dev/vdd >/dev/null
	cat /proc/mdstat
	echo "  degraded during recovery: $(cat /sys/block/md0/md/degraded)"
	sleep 1
	wait_idle md0
	cat /proc/mdstat
	deg=$(cat /sys/block/md0/md/degraded)
	expect "$name: recovery finishes and the array is not degraded" $([ "$deg" = 0 ]; echo $?)
	dmesg | grep 'md/raid:md0' | head -20
	blocks=$(dmesg | sed -n 's/.*md\/raid:md0: unrecoverable I\/O read error for block \([0-9]*\)$/\1/p' | sort -un)
	echo "  named blocks: $(echo $blocks)"
	expect "$name: the log names the lost blocks" $([ -n "$blocks" ]; echo $?)
	bad_read=0
	for b in $blocks; do
		dd if=/dev/md0 of=/dev/null bs=512 skip=$b count=8 iflag=direct 2>/dev/null &&
			{ echo "  block $b reads back"; bad_read=1; }
	done
	expect "$name: every named block fails to read" $bad_read
	lost=0
	i=0
	while [ $i -lt 4096 ]; do
		dd if=/dev/md0 of=/dev/null bs=4096 skip=$i count=1 iflag=direct 2>/dev/null ||
			lost=$((lost + 1))
		i=$((i + 1))
	done
	echo "  4 KiB blocks of the first 16 MiB that fail to read: $lost"
	expect "$name: 4 blocks lost, as the layout gives" $([ $lost = 4 ]; echo $?)
	expect "$name: as many blocks named as fail to read" \
		$([ "$(echo $blocks | wc -w)" = $lost ]; echo $?)
	sleep 3
	for m in /sys/block/md0/md/dev-*; do
		echo "  ${m##*/}: bad_blocks [$(cat $m/bad_blocks | tr '\n' ' ')]" \
			"unack [$(cat $m/unacknowledged_bad_blocks | tr '\n' ' ')]"
	done
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust1
	dmsetup remove --noudevsync dust2
}

dmesg -c >/dev/null
puncture_case
raid6_case

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
