#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# timeout-mark: a member whose requests time out is failed and its state
# reads "faulty,timeout"; a member failed by a plain I/O error reads
# "faulty" alone.  The members are memory-backed null_blk devices: its
# timeout_inject holds a request back until the block layer times it out
# and completes it with BLK_STS_TIMEOUT, and its badblocks list fails
# requests with BLK_STS_IOERR.
#
# stripe-drop: a raid5 member is written behind md's back, and a check
# finds nothing while the stripe cache still holds what md wrote.  After
# stripe_cache_drop for the array range holding that block, it does.

fails=0
CFS=/sys/kernel/config/nullb

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

check_array() {	# md
	echo check > /sys/block/$1/md/sync_action
	sleep 1
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for check on $1"; return 1; }
		sleep 1
	done
	[ "$(cat /sys/block/$1/md/last_sync_action)" = check ] ||
		{ echo "check did not run on $1"; return 1; }
}

nb_create() {	# name
	mkdir $CFS/$1 || return 1
	echo 64 > $CFS/$1/size
	echo 1 > $CFS/$1/memory_backed
	echo 4096 > $CFS/$1/blocksize
	echo 1 > $CFS/$1/power
	echo 1000 > /sys/block/$1/queue/io_timeout
}

nb_remove() {	# name...
	for d in "$@"; do
		echo 0 > $CFS/$d/power
		rmdir $CFS/$d
	done
}

state_of() {	# md member
	cat /sys/block/$1/md/dev-$2/state 2>/dev/null
}

# fail one member of a raid$1 array with a timeout or an I/O error
fail_case() {	# level ndisks how(timeout|ioerr)
	level=$1 n=$2 how=$3
	name="raid$level-$how"
	echo "=== $name"
	members= members_nb=
	i=0
	while [ $i -lt $n ]; do
		nb_create nt$i || { expect "$name: null_blk nt$i" 1; return; }
		members="$members /dev/nt$i"
		members_nb="$members_nb nt$i"
		i=$((i + 1))
	done
	chunk=
	[ $level = 1 ] || chunk=--chunk=64
	mdadm --create /dev/md0 --run --quiet --level=$level --raid-devices=$n \
		$chunk --metadata=1.2 --bitmap=none --assume-clean $members &&
	mdadm --stop /dev/md0 >/dev/null 2>&1 &&
	# without a bad block list a failed write fails the member at once,
	# instead of being retried and recorded as bad blocks
	mdadm --assemble /dev/md0 --run --quiet --update=no-bbl $members || {
		expect "$name: create array" 1; nb_remove $members_nb; return; }

	if [ $how = timeout ]; then
		echo 1 > $CFS/nt1/timeout_inject/interval
		echo 1 > $CFS/nt1/timeout_inject/times
		echo 100 > $CFS/nt1/timeout_inject/probability
	else
		echo "+0-131071" > $CFS/nt1/badblocks
	fi
	# a full stripe from the start of every member, nt1 included
	dd if=/dev/urandom of=/dev/md0 bs=1M count=1 oflag=direct 2>/dev/null
	sync
	t=0
	while ! state_of md0 nt1 | grep -q faulty; do
		t=$((t + 1))
		[ $t -gt 30 ] && break
		sleep 1
	done
	st=$(state_of md0 nt1)
	echo "  nt1 state: $st"
	expect "$name-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	if [ $how = timeout ]; then
		expect "timeout-mark: $name: state says timeout" \
			$(echo "$st" | grep -qw timeout; echo $?)
	else
		expect "$name: state does not say timeout" \
			$(echo "$st" | grep -qw timeout; [ $? -ne 0 ]; echo $?)
	fi
	other=$(state_of md0 nt0)
	expect "$name: the other member is not marked" \
		$(echo "$other" | grep -qwE 'faulty|timeout'; [ $? -ne 0 ]; echo $?)

	mdadm --stop /dev/md0 >/dev/null 2>&1
	nb_remove $members_nb
	dmesg -c >/dev/null
}

mount -t configfs none /sys/kernel/config 2>/dev/null
if [ -d $CFS ]; then
	# negative controls first: an I/O error must not read as a timeout
	fail_case 1 2 ioerr
	fail_case 10 4 ioerr
	fail_case 5 3 ioerr
	fail_case 1 2 timeout
	fail_case 10 4 timeout
	fail_case 5 3 timeout
else
	expect "null_blk configfs present" 1
fi

# --- stripe-drop
# raid5, three members, 64 KiB chunks, left-symmetric.  Row 1 is member
# sectors 128..255; its parity is on vdb, its second data chunk on vda,
# which is array sectors 384..511.  So member vda sector 128 (past the
# data offset) holds array sector 384.
echo "=== stripe-drop"
drop() {	# start sectors
	echo "$1 $2" > /sys/block/md1/md/stripe_cache_drop
}
# --size keeps the array at 128 stripes, so that a check does not push
# its own stripes out of the 256-entry cache.
mdadm --create /dev/md1 --run --quiet --level=5 --raid-devices=3 \
	--size=512K --chunk=64 --metadata=1.2 --bitmap=none --assume-clean \
	/dev/vda /dev/vdb /dev/vdc || expect "stripe-drop-setup: create array" 1
md=/sys/block/md1/md
# full stripes through the stripe cache: the whole array, rows 0..7
dd if=/dev/zero of=/dev/md1 bs=1M count=1 oflag=direct 2>/dev/null
sync
off=$(cat $md/dev-vda/offset)
blk=/run/blk
printf 'XXXXXXXXXXXXXXXX' > $blk
dd if=/dev/zero bs=496 count=1 >> $blk 2>/dev/null
dd if=$blk of=/dev/vda bs=512 seek=$((off + 128)) conv=notrunc 2>/dev/null
# the write went through vda's page cache; push it to the disk
sync; echo 3 > /proc/sys/vm/drop_caches
# a chunk-aligned direct read bypasses the cache: confirms the mapping
got=$(dd if=/dev/md1 bs=512 skip=384 count=1 iflag=direct 2>/dev/null | head -c 16)
echo "  off=$off member: $(dd if=/dev/vda bs=512 skip=$((off + 128)) count=1 2>/dev/null | head -c 16) array: $got"
expect "stripe-drop-setup: array sector 384 is member vda sector 128" \
	$([ "$got" = XXXXXXXXXXXXXXXX ]; echo $?)
check_array md1
c0=$(cat $md/mismatch_cnt)
echo "  mismatch_cnt with the stripe still cached: $c0"
expect "stripe-drop-control: the cache hides the member's change" \
	$([ "$c0" -eq 0 ]; echo $?)
# array sector 128 is in row 0: dropping it must leave row 1 cached.
# Taking the number as a member sector would drop row 1 here.
drop 128 8
check_array md1
c1=$(cat $md/mismatch_cnt)
echo "  mismatch_cnt after dropping array 128+8: $c1"
expect "stripe-drop-control: another range leaves it cached" \
	$([ "$c1" -eq 0 ]; echo $?)
drop 384 8
r=$?
check_array md1
c2=$(cat $md/mismatch_cnt)
echo "  mismatch_cnt after dropping array 384+8: $c2"
expect "stripe-drop: write accepted" $r
expect "stripe-drop: check now sees the member's change" \
	$([ "$c2" -gt 0 ]; echo $?)
expect "stripe-drop: zero length refused" \
	$(drop 0 0 2>/dev/null; [ $? -ne 0 ]; echo $?)

# refused during a reshape: grow to four members, held back by the
# speed limit.  Nothing is read from the array afterwards.
echo 1 > $md/sync_speed_min
echo 10 > $md/sync_speed_max
mdadm --add --quiet /dev/md1 /dev/vdd
# mdadm --grow needs its background helper, which this guest cannot
# keep; start the reshape through sysfs instead
echo frozen > $md/sync_action
echo 4 > $md/raid_disks
echo reshape > $md/sync_action
n=0
while [ "$(cat $md/reshape_position)" = none ]; do
	n=$((n + 1)); [ $n -gt 20 ] && break; sleep 1
done
echo "  reshape_position: $(cat $md/reshape_position)"
expect "stripe-drop-setup: reshape running" \
	$([ "$(cat $md/reshape_position)" != none ]; echo $?)
expect "stripe-drop: refused during reshape" \
	$(drop 0 8 2>/dev/null; [ $? -ne 0 ]; echo $?)
echo frozen > $md/sync_action
mdadm --stop /dev/md1 >/dev/null 2>&1

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
