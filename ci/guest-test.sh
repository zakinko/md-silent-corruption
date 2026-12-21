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

	# three unreadable sectors, 1, 2 and 3 MiB into the member's data
	off=$(cat /sys/block/md0/md/dev-$dust/offset)
	for m in 1 2 3; do
		dmsetup message --noudevsync dust 0 addbadblock $((off + m * 2048))
	done
	dmsetup message --noudevsync dust 0 enable
	dmesg -c >/dev/null

	mdadm /dev/md0 --add /dev/vdd >/dev/null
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
		$([ "$nbb" -ge "$(echo $blocks | wc -w)" ]; echo $?)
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

dmesg -c >/dev/null
puncture_case

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
