#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# raid1/raid10 and max_read_errors.  dm-dust fails reads of the listed
# 4 KiB blocks, as a drive with unreadable sectors does.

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


# Bad block k sits in member chunk k + 1: chunk 0 holds the start of
# the array, which the kernel reads on its own when the array is opened.
row() {	# level k: the 64 KiB of the array that holds member chunk k + 1
	# near=2 over four disks: the third and fourth hold the odd chunks
	if [ $1 = 1 ]; then echo $(($2 + 1)); else echo $((($2 + 1) * 2 + 1)); fi
}

finish() {	# dm names
	echo "--- md log (last 8)"
	dmesg | grep -E "md/raid1?0?:md0" | tail -8
	mdadm --stop /dev/md0 >/dev/null 2>&1
	for n in "$@"; do dmsetup remove --noudevsync $n; done
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

bad_rows() {	# dm-name dm-node count: one bad block per 64 KiB of the member
	off=$(( $(cat /sys/block/md0/md/dev-$2/offset) / 8 ))
	k=0
	while [ $k -lt $3 ]; do
		dmsetup message --noudevsync $1 0 addbadblock $((off + (k + 1) * 16)) >/dev/null
		k=$((k + 1))
	done
	dmsetup message --noudevsync $1 0 enable
}

# One member fails reads at 8 places, max_read_errors is 4; the other
# copy is there, so once the count passes the threshold the member is
# failed.  Reads go to the dust member: it comes first (raid10) or the
# other member is write-mostly (raid1).
run_case() {	# name level
	name=$1 level=$2 nbad=8 max=4
	echo "=== $name"
	dmsetup create --noudevsync dust0 --table "0 $SECTORS dust /dev/vdd 0 4096"
	d=$(dm_node dust0)
	case $level in
	1)
		mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
			--metadata=1.2 --bitmap=none --assume-clean \
			/dev/$d --write-mostly /dev/vda
		;;
	10)
		mdadm --create /dev/md0 --run --quiet --level=10 --layout=n2 \
			--chunk=64 --raid-devices=4 --metadata=1.2 --bitmap=none \
			--assume-clean /dev/vda /dev/vdb /dev/$d /dev/vdc
		;;
	esac || { expect "$name: create array" 1; dmsetup remove --noudevsync dust0; return; }
	echo $max > /sys/block/md0/md/max_read_errors
	bad_rows dust0 $d $nbad
	k=0
	while [ $k -lt $nbad ]; do
		timeout 60 dd if=/dev/md0 of=/dev/null bs=64k skip=$(row $level $k) \
			count=1 iflag=direct 2>/dev/null
		k=$((k + 1))
	done
	state=$(cat /sys/block/md0/md/dev-$d/state)
	echo "$d state=$state array_state=$(cat /sys/block/md0/md/array_state)"
	expect "$name: member is failed" $(echo "$state" | grep -q faulty; echo $?)
	expect "$name: log names the threshold" \
		$(dmesg | grep -q "md/raid$level:md0: $d: Raid device exceeded read_error threshold \[cur $((max + 1)):max $max\]"; echo $?)
	finish dust0
}

# Both copies fail reads at the same 32 places, and max_read_errors is
# 0, so the first read error handled fails its member.  A read error on
# the last copy is returned upwards when the read completes, without
# being retried or counted.  But reads complete while raid1d/raid10d
# handles an earlier error (freeze_array() waits for them), and those
# that failed while both copies were in sync are handled next, on a
# member that is now the last copy.  32 reads at once, held back by
# dm-delay so that they overlap, make sure some fail on each member.  Without the fix that member is not failed but
# the array is marked broken and refuses writes; with it the member is
# kept and the places are recorded as bad blocks.
run_two_case() {	# name level
	name=$1 level=$2 nbad=32
	echo "=== $name"
	# dm-delay over each dust device holds every request 200 ms, so
	# that the reads overlap and read balancing spreads them
	for n in 0 1; do
		[ $n = 0 ] && dev=/dev/vdc || dev=/dev/vdd
		dmsetup create --noudevsync dust$n --table "0 $SECTORS dust $dev 0 4096"
		dmsetup create --noudevsync slow$n \
			--table "0 $SECTORS delay /dev/$(dm_node dust$n) 0 200"
	done
	d0=$(dm_node slow0) d1=$(dm_node slow1)
	case $level in
	1)
		mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
			--metadata=1.2 --bitmap=none --assume-clean /dev/$d0 /dev/$d1
		;;
	10)
		mdadm --create /dev/md0 --run --quiet --level=10 --layout=n2 \
			--chunk=64 --raid-devices=4 --metadata=1.2 --bitmap=none \
			--assume-clean /dev/vda /dev/vdb /dev/$d0 /dev/$d1
		;;
	esac || { expect "$name: create array" 1; finish slow0 slow1 dust0 dust1; return; }
	echo 0 > /sys/block/md0/md/max_read_errors
	bad_rows dust0 $d0 $nbad
	bad_rows dust1 $d1 $nbad
	k=0
	while [ $k -lt $nbad ]; do
		timeout 60 dd if=/dev/md0 of=/dev/null bs=64k skip=$(row $level $k) \
			count=1 iflag=direct 2>/dev/null &
		k=$((k + 1))
	done
	wait
	timeout 60 dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>/dev/null
	wrc=$?
	s0=$(cat /sys/block/md0/md/dev-$d0/state)
	s1=$(cat /sys/block/md0/md/dev-$d1/state)
	nf=0 kept=none
	echo "$s0" | grep -q faulty && { nf=$((nf + 1)); kept=$d1; }
	echo "$s1" | grep -q faulty && { nf=$((nf + 1)); kept=$d0; }
	echo "$d0 state=$s0 $d1 state=$s1 array_state=$(cat /sys/block/md0/md/array_state) write rc=$wrc"
	nbb=0
	if [ $kept != none ]; then
		nbb=$(grep -c . /sys/block/md0/md/dev-$kept/bad_blocks)
		echo "$kept bad_blocks:"
		cat /sys/block/md0/md/dev-$kept/bad_blocks
	fi
	echo "not failing the last copy: $(dmesg | grep -c 'not failing the last copy')"
	expect "$name: one member is failed" $([ $nf -eq 1 ]; echo $?)
	expect "$name: array still takes writes" $wrc
	expect "$name: log says the last copy is kept" \
		$(dmesg | grep -q "md/raid$level:md0: $kept: not failing the last copy"; echo $?)
	expect "$name: the kept member has bad blocks recorded" \
		$([ "$nbb" -gt 0 ]; echo $?)
	if [ "$nbb" -gt 0 ]; then
		# write over the first recorded range through the array: the
		# member has seen no write error, so it is sent the write, and
		# a write that succeeds clears the bad block
		set -- $(head -1 /sys/block/md0/md/dev-$kept/bad_blocks)
		ms=$(($1 - $(cat /sys/block/md0/md/dev-$kept/offset)))
		if [ $level = 1 ]; then as=$ms; else as=$(((ms / 128 * 2 + 1) * 128 + ms % 128)); fi
		# dm-dust gives the array 4 KiB logical blocks
		echo "logical block size $(cat /sys/block/md0/queue/logical_block_size)"
		timeout 60 dd if=/dev/zero of=/dev/md0 bs=4k seek=$((as / 8)) \
			count=$(($2 / 8)) oflag=direct
		brc=$?
		sleep 1
		echo "write over $1+$2 (array sector $as) rc=$brc; bad_blocks now:"
		cat /sys/block/md0/md/dev-$kept/bad_blocks
		expect "$name: a write over a recorded range succeeds" $brc
		expect "$name: the range leaves the bad block list" \
			$(! grep -q "^$1 " /sys/block/md0/md/dev-$kept/bad_blocks; echo $?)
	fi
	finish slow0 slow1 dust0 dust1
}

dmesg -c >/dev/null
# controls first: with a copy left, the member is failed as before
run_case raid1-redundant 1
run_case raid10-redundant 10
run_two_case raid1-two-failing 1
run_two_case raid10-two-failing 10
if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
