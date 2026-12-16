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

poke() {	# md member-name disk byte: set byte 22 of each 64 KiB to <byte>
	off=$(cat /sys/block/$1/md/dev-$2/offset)
	i=0
	while [ $i -lt 256 ]; do
		printf "\\$4" | dd of=$3 bs=1 count=1 conv=notrunc \
			seek=$((off * 512 + i * 65536 + 22)) 2>/dev/null
		i=$((i + 1))
	done
	sync
	echo 3 > /proc/sys/vm/drop_caches
}

log_lines() {	# md [member-name]: per-device mismatch lines logged
	dmesg | grep -c "md/raid1:$1: ${2:-[^ ]*}: mismatch at sector"
}

wipe() {
	for d in "$@"; do
		dd if=/dev/zero of=$d bs=1M count=8 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

run_case() {	# name ndisks corrupt(yes|no|abc)
	name=$1 ndisks=$2 corrupt=$3
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	bad=$(dm_node bad)
	case $ndisks in
	4f) members="/dev/$bad /dev/vda /dev/vdb /dev/vdc"; ndisks=4 ;;
	3f) members="/dev/$bad /dev/vda /dev/vdb"; ndisks=3 ;;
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
	if [ "$corrupt" = abc ]; then
		# copies B A A C: the largest group is two of four, not more
		# than half, so repair has to keep the first copy as it is
		poke md0 vda /dev/vda 102
		poke md0 $bad /dev/vdd 103
	fi

	case "$name" in
	*-repair)
		want=$(dd if=/dev/zero bs=512 count=32768 2>/dev/null | md5sum | cut -d" " -f1)
		[ "$corrupt" = abc ] && want=$(member_sum md0 vda)
		if check_array md0 repair && check_array md0 check; then
			after=$(cat /sys/block/md0/md/mismatch_cnt)
			echo "mismatch_cnt after repair=$after"
			same=0
			for m in /sys/block/md0/md/dev-*; do
				d=${m##*/dev-}
				sum=$(member_sum md0 $d)
				echo "  $d data md5=$sum"
				[ "$sum" = "$want" ] || same=1
			done
			expect "$name: check after repair finds nothing" $([ "$after" -eq 0 ]; echo $?)
			if [ "$corrupt" = abc ]; then
				expect "$name: every member holds the first copy" $same
			else
				expect "$name: every member holds the correct data" $same
			fi
		else
			expect "$name: repair and check complete" 1
		fi
		;;
	*)
		if check_array md0; then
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
				expect "$name: log names the bad member once" \
					$([ "$(log_lines md0 $bad)" -eq 1 ]; echo $?)
				expect "$name: log names no other member" \
					$([ "$(log_lines md0)" -eq 1 ]; echo $?)
				expect "$name: log points at mismatch_cnt" \
					$(dmesg | grep -q "counted in dev-$bad/mismatch_cnt"; echo $?)
				;;
			two-way-one-bad)
				expect "$name: bad member is charged" $([ "$badcnt" -gt 0 ]; echo $?)
				expect "$name: the other member is charged too" $([ "$others" -gt 0 ]; echo $?)
				expect "$name: log says it cannot tell" \
					$(dmesg | grep -q "cannot tell which copy is correct"; echo $?)
				expect "$name: log has one line for each member" \
					$([ "$(log_lines md0 $bad)" -eq 1 ] &&
					 [ "$(log_lines md0)" -eq 2 ]; echo $?)
				;;
			four-way-clean)
				expect "$name: array count is zero" $([ "$total" -eq 0 ]; echo $?)
				expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
				;;
			esac
		else
			expect "$name: check completes" 1
		fi
		;;
	esac
	echo "--- md/raid1 log (last 3)"
	dmesg | grep "md/raid1:md0" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync bad
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

badblock_case() {	# name
	# An In_sync member with a known bad block is not read by repair
	# but written, to clear the bad block.  The write has to carry the
	# data of the range, not whatever the bio's pages last held.
	name=$1
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "$name: create array" 1; return; }
	dd if=/dev/urandom of=/dev/md0 bs=64k count=256 oflag=direct 2>/dev/null
	sync
	want=$(dd if=/dev/md0 bs=512 count=32768 iflag=direct 2>/dev/null | md5sum | cut -d" " -f1)
	# bad_blocks takes sectors of the member, data_offset included
	off=$(cat /sys/block/md0/md/dev-vdb/offset)
	echo "$((off + 8192)) 8" > /sys/block/md0/md/dev-vdb/bad_blocks
	echo "bad_blocks vdb: $(cat /sys/block/md0/md/dev-vdb/bad_blocks)"
	if check_array md0 repair; then
		left=$(cat /sys/block/md0/md/dev-vdb/bad_blocks)
		same=0
		for d in vda vdb; do
			sum=$(member_sum md0 $d)
			echo "  $d data md5=$sum"
			[ "$sum" = "$want" ] || same=1
		done
		expect "$name: bad block is cleared" $([ -z "$left" ]; echo $?)
		expect "$name: every member holds the correct data" $same
	else
		expect "$name: repair completes" 1
	fi
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

rd_sectors() {	# disk: sectors read so far (third field of stat)
	set -- $(cat /sys/block/$1/stat)
	echo $3
}

seq_case() {	# seq_read_size(bytes) offset(MiB) expect-vda(MiB) expect-vdb(MiB)
	size=$1 off=$2 wa=$3 wb=$4
	echo $size > /sys/block/md0/md/seq_read_size ||
		{ expect "seq-read $size: set seq_read_size" 1; return; }
	a0=$(rd_sectors vda) b0=$(rd_sectors vdb)
	# 6 MiB in 64 KiB direct reads, one at a time, starting away from
	# where the previous case left either mirror
	dd if=/dev/md0 of=/dev/null bs=64k skip=$((off * 16)) count=96 \
		iflag=direct 2>/dev/null
	da=$(( ($(rd_sectors vda) - a0) / 2048 ))
	db=$(( ($(rd_sectors vdb) - b0) / 2048 ))
	echo "seq_read_size=$size: vda read ${da} MiB, vdb read ${db} MiB"
	expect "seq-read $size: split is $wa:$wb MiB" \
		$([ "$da" = "$wa" ] && [ "$db" = "$wb" ]; echo $?)
}

run_seq_read() {
	echo "=== two-way-seq-read"
	# raid1 only moves a sequential read on non-rotational members, and
	# QEMU's virtio disks say they rotate; md reads this when the
	# members are added, so set it before creating the array
	for d in vda vdb; do echo 0 > /sys/block/$d/queue/rotational; done
	echo "rotational: vda=$(cat /sys/block/vda/queue/rotational)" \
		"vdb=$(cat /sys/block/vdb/queue/rotational)" \
		"io_opt: vda=$(cat /sys/block/vda/queue/optimal_io_size)"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "two-way-seq-read: create array" 1; return; }
	expect "seq-read: default is 0" \
		$([ "$(cat /sys/block/md0/md/seq_read_size)" = 0 ]; echo $?)
	expect "seq-read: a size that is not a multiple of 512 is refused" \
		$(! echo 1000 > /sys/block/md0/md/seq_read_size 2>/dev/null; echo $?)
	# negative control: io_opt is 0 on these disks, so the whole read
	# stays on the first mirror
	seq_case 0 1 6 0
	seq_case 4194304 16 4 2
	seq_case 1048576 32 3 3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
	for d in vda vdb; do echo 1 > /sys/block/$d/queue/rotational; done

	echo "=== two-way-seq-read-rotational"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "two-way-seq-read-rotational: create array" 1; return; }
	echo "rotational: vda=$(cat /sys/block/vda/queue/rotational)" \
		"vdb=$(cat /sys/block/vdb/queue/rotational)"
	# negative control: unset, rotational mirrors keep the read on one
	# disk as they always have
	seq_case 0 1 6 0
	seq_case 1048576 16 3 3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
}

now_ms() {	# milliseconds since boot, to 10 ms
	set -- $(cat /proc/uptime)
	echo $(( ${1%.*} * 1000 + 1${1#*.} * 10 - 1000 ))
}

throttle_case() {	# label read|write delay(ms) speed_min want(fast|slow)
	label=$1 dir=$2 delay=$3 min=$4 want=$5
	echo 64 > /sys/block/md0/md/sync_throttle_size
	echo $delay > /sys/block/md0/md/sync_throttle_delay
	echo $min > /sys/block/md0/md/sync_speed_min
	t0=$(now_ms)
	# 16 direct IOs of 64 KiB, each one sync_throttle_size
	if [ $dir = write ]; then
		dd if=/dev/zero of=/dev/md0 bs=64k seek=640 count=16 \
			oflag=direct 2>/dev/null
	else
		dd if=/dev/md0 of=/dev/null bs=64k skip=640 count=16 \
			iflag=direct 2>/dev/null
	fi
	ms=$(( $(now_ms) - t0 ))
	echo "$label: $dir delay=$delay speed_min=$min" \
		"sync_action=$(cat /sys/block/md0/md/sync_action)" \
		"sync_speed=$(cat /sys/block/md0/md/sync_speed) took ${ms} ms"
	if [ $want = slow ]; then
		# 16 waits of $delay, less a little for timer granularity
		expect "throttle $label $dir: held about 16 x $delay ms" \
			$([ $ms -ge $((delay * 15)) ]; echo $?)
	else
		expect "throttle $label $dir: not held" \
			$([ $ms -lt 1000 ]; echo $?)
	fi
}

run_sync_throttle() {
	echo "=== sync-throttle"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "sync-throttle: create array" 1; return; }
	md=/sys/block/md0/md
	expect "sync-throttle: defaults are 0" \
		$([ "$(cat $md/sync_throttle_size)" = 0 ] &&
		  [ "$(cat $md/sync_throttle_delay)" = 0 ]; echo $?)
	expect "sync-throttle: a delay over 1000 ms is refused" \
		$(! echo 1001 > $md/sync_throttle_delay 2>/dev/null; echo $?)

	# no sync running: nothing is held, however slow the "sync" is
	for dir in write read; do
		throttle_case idle $dir 200 1000000 fast
	done

	# start a check and park it at 16 MiB with sync_max, so that it
	# stays running, below any large speed_min and above a speed_min of 1
	echo 32768 > $md/sync_max
	echo check > $md/sync_action
	n=0
	while [ "$(cat $md/sync_completed | cut -d' ' -f1)" != 32768 ]; do
		n=$((n + 1))
		[ $n -gt 60 ] && break
		sleep 1
	done
	echo "check parked at: $(cat $md/sync_completed), sync_action=$(cat $md/sync_action)"
	for dir in write read; do
		# negative control: delay 0 leaves user IO alone during the check
		throttle_case check-off $dir 0 1000000 fast
		throttle_case check-slow $dir 200 1000000 slow
		# the check has done 16 MiB, faster than 1 K/sec: no wait
		throttle_case check-fast $dir 200 1 fast
	done

	echo idle > $md/sync_action
	echo system > $md/sync_speed_min
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
}

run_raid5_discard() {
	echo "=== raid5-discard"
	p=/sys/module/raid456/parameters/devices_handle_discard_safely
	echo "member discard_max_bytes=$(cat /sys/block/vda/queue/discard_max_bytes)"
	for safe in N Y; do
		echo $safe > $p
		mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
			--chunk=64 --metadata=1.2 --bitmap=none --assume-clean \
			/dev/vda /dev/vdb /dev/vdc || {
			expect "raid5-discard $safe: create array" 1; continue; }
		got=$(cat /sys/block/md0/md/discard_supported)
		echo "devices_handle_discard_safely=$safe discard_supported=$got" \
			"md0 discard_max_bytes=$(cat /sys/block/md0/queue/discard_max_bytes)"
		want=0; [ $safe = Y ] && want=1
		expect "raid5-discard $safe: discard_supported is $want" \
			$([ "$got" = $want ]; echo $?)
		mdadm --stop /dev/md0 >/dev/null 2>&1
		wipe /dev/vda /dev/vdb /dev/vdc
	done
	echo N > $p
}

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes
run_case three-way-first-bad-repair 3f yes
run_case four-way-no-majority-repair 4 abc
badblock_case two-way-badblock-repair
run_seq_read
run_sync_throttle
run_raid5_discard

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
