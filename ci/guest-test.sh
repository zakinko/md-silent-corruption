#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# raid1/raid10: a member whose reads fail at a few places, as a drive
# with unreadable sectors does.  dm-dust fails reads of the listed 4 KiB
# blocks.  Each failed read is counted against max_read_errors; once the
# count passes it, the member is failed, unless it holds the last copy:
# then it is kept and the range is recorded as a bad block, and the
# array keeps taking writes.

fails=0
SECTORS=$(cat /sys/block/vdd/size)

dm_node() {	# name -> dm-N
	for d in /sys/block/dm-*; do
		[ "$(cat $d/dm/name)" = "$1" ] && { echo "${d##*/}"; return; }
	done
}

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

wipe() {
	for d in "$@"; do
		dd if=/dev/zero of=$d bs=1M count=8 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

# last: yes - the other copy is failed first, so the dust member holds
#             the last copy of the rows it is read for;
#       no  - the other copy stays; reads go to the dust member, as it
#             comes first (raid10) or the other is write-mostly (raid1).
run_case() {	# name level last nbad max
	name=$1 level=$2 last=$3 nbad=$4 max=$5
	echo "=== $name"
	dmsetup create --noudevsync dust --table "0 $SECTORS dust /dev/vdd 0 4096"
	d=$(dm_node dust)
	case $level in
	1)
		other=/dev/vda
		mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
			--metadata=1.2 --bitmap=none --assume-clean \
			/dev/$d --write-mostly /dev/vda
		;;
	10)
		# near=2: /dev/$d and /dev/vdc hold the odd chunks
		other=/dev/vdc
		mdadm --create /dev/md0 --run --quiet --level=10 --layout=n2 \
			--chunk=64 --raid-devices=4 --metadata=1.2 --bitmap=none \
			--assume-clean /dev/vda /dev/vdb /dev/$d /dev/vdc
		;;
	esac || { expect "$name: create array" 1; dmsetup remove --noudevsync dust; return; }
	echo $max > /sys/block/md0/md/max_read_errors
	[ $last = yes ] && mdadm /dev/md0 --fail $other >/dev/null 2>&1
	off=$(( $(cat /sys/block/md0/md/dev-$d/offset) / 8 ))
	k=0
	while [ $k -lt $nbad ]; do
		# one bad block in each 64 KiB of the member
		dmsetup message --noudevsync dust 0 addbadblock $((off + k * 16)) >/dev/null
		k=$((k + 1))
	done
	dmsetup message --noudevsync dust 0 enable
	sleep 2
	k=0
	while [ $k -lt $nbad ]; do
		# the 64 KiB of the array that holds bad block k
		if [ $level = 1 ]; then row=$k; else row=$((2 * k + 1)); fi
		timeout 60 dd if=/dev/md0 of=/dev/null bs=64k skip=$row count=1 \
			iflag=direct 2>/dev/null
		k=$((k + 1))
	done
	timeout 60 dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>/dev/null
	wrc=$?
	state=$(cat /sys/block/md0/md/dev-$d/state)
	nbb=$(grep -c . /sys/block/md0/md/dev-$d/bad_blocks)
	echo "$d state=$state bad_blocks=$nbb array_state=$(cat /sys/block/md0/md/array_state) write rc=$wrc"
	cat /sys/block/md0/md/dev-$d/bad_blocks
	tag=md/raid$level:md0:
	if [ $last = yes ]; then
		expect "$name: member is not failed" \
			$(echo "$state" | grep -qv faulty; echo $?)
		expect "$name: array still takes writes" $wrc
		expect "$name: every bad block is recorded" \
			$([ "$nbb" -eq $nbad ]; echo $?)
		expect "$name: log says the last copy is kept" \
			$(dmesg | grep -q "$tag $d: not failing the last copy"; echo $?)
	else
		expect "$name: member is failed" \
			$(echo "$state" | grep -q faulty; echo $?)
		expect "$name: array still takes writes" $wrc
	fi
	expect "$name: log names the threshold" \
		$(dmesg | grep -q "$tag $d: Raid device exceeded read_error threshold \[cur $((max + 1)):max $max\]"; echo $?)
	echo "--- md log (last 6)"
	dmesg | grep -E "md/raid1?0?:md0" | tail -6
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

dmesg -c >/dev/null
# controls first: with a copy left, the member is failed as before
run_case raid1-redundant 1 no 8 4
run_case raid10-redundant 10 no 8 4
run_case raid1-last-copy 1 yes 8 4
run_case raid10-last-copy 10 yes 8 4
if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
