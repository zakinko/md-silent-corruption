#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# check-reread: a raid5 or raid6 array is written through md, so every
# stripe stays in the stripe cache, and then one member is overwritten
# behind md's back.  A check has to read the members and count the
# change; before the fix it compared the cached pages and found nothing.

fails=0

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

# level members...
reread_case() {
	lvl=$1; shift
	echo "=== check-reread raid$lvl"
	# --size keeps the array at 128 stripes, so that it all stays in
	# the 256-entry stripe cache
	mdadm --create /dev/md1 --run --quiet --level=$lvl \
		--raid-devices=$# --size=512K --chunk=64 --metadata=1.2 \
		--bitmap=none --assume-clean "$@" ||
		{ expect "check-reread-setup: create raid$lvl" 1; return; }
	md=/sys/block/md1/md
	# full stripes through the stripe cache, the whole array
	# both layouts hold 1 MiB of data
	dd if=/dev/zero of=/dev/md1 bs=1M count=1 oflag=direct 2>/dev/null
	sync
	check_array md1
	c0=$(cat $md/mismatch_cnt)
	expect "check-reread-setup: raid$lvl starts consistent" \
		$([ "$c0" -eq 0 ]; echo $?)
	# overwrite one member's data area behind md's back
	off=$(cat $md/dev-vda/offset)
	yes XXXXXXX | head -c 524288 > /run/blk
	dd if=/run/blk of=/dev/vda bs=512 seek=$off conv=notrunc 2>/dev/null
	# the write went through vda's page cache; push it to the disk
	sync; echo 3 > /proc/sys/vm/drop_caches
	echo "  member: $(dd if=/dev/vda bs=512 skip=$off count=1 iflag=direct 2>/dev/null | head -c 8)"
	echo "  stripe_cache_active: $(cat $md/stripe_cache_active)"
	check_array md1
	c1=$(cat $md/mismatch_cnt)
	echo "  mismatch_cnt after the member changed: $c1"
	# every sector of the 512 KiB overwritten is counted; a cached
	# stripe hides its share, so anything less is the cache answering
	expect "check-reread: raid$lvl check sees all of the member's change" \
		$([ "$c1" -eq 1024 ]; echo $?)
	echo repair > $md/sync_action
	sleep 1
	n=0
	while [ "$(cat $md/sync_action)" != idle ] && [ $n -lt 300 ]; do
		n=$((n + 1)); sleep 1
	done
	check_array md1
	c2=$(cat $md/mismatch_cnt)
	echo "  mismatch_cnt after repair: $c2"
	expect "check-reread-setup: raid$lvl consistent after repair" \
		$([ "$c2" -eq 0 ]; echo $?)
	mdadm --stop /dev/md1 >/dev/null 2>&1
	for d in "$@"; do mdadm --zero-superblock "$d" 2>/dev/null; done
}

reread_case 5 /dev/vda /dev/vdb /dev/vdc
reread_case 6 /dev/vda /dev/vdb /dev/vdc /dev/vdd

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
