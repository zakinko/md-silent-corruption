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

wait_idle() {	# md
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for $1 to go idle"; return 1; }
		sleep 1
	done
}

# raid1.max_plug_bios: how many plugged writes per copy are held before
# they are submitted.  A kprobe on raid1_unplug counts the flushes for the
# same buffered write at the default and at 1; the default run is the
# control.
TR=/sys/kernel/tracing
plug_flushes() {
	echo > $TR/trace
	echo 1 > $TR/events/kprobes/plugflush/enable
	dd if=/dev/zero of=/dev/md0 bs=1M count=32 2>/dev/null
	sync
	echo 0 > $TR/events/kprobes/plugflush/enable
	grep -c 'plugflush:' $TR/trace
}

plug_case() {
	name=max-plug-bios
	echo "=== $name"
	p=/sys/module/raid1/parameters/max_plug_bios
	expect "$name: raid1 has the parameter" $([ -f $p ]; echo $?)
	expect "$name: raid10 has the parameter" \
		$([ -f /sys/module/raid10/parameters/max_plug_bios ]; echo $?)
	[ -f $p ] || return
	expect "$name: default is 32" $([ "$(cat $p)" = 32 ]; echo $?)
	echo 0 > $p 2>/dev/null; r0=$?
	echo 32769 > $p 2>/dev/null; r1=$?
	expect "$name: 0 and 32769 are refused" \
		$([ $r0 -ne 0 ] && [ $r1 -ne 0 ] && [ "$(cat $p)" = 32 ]; echo $?)

	mkdir -p $TR
	mount -t tracefs nodev $TR 2>/dev/null
	echo 'p:plugflush raid1_unplug' > $TR/kprobe_events ||
		{ expect "$name: kprobe on raid1_unplug" 1; return; }
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=internal --assume-clean /dev/vda /dev/vdb
	n32=$(plug_flushes)
	echo 1 > $p
	n1=$(plug_flushes)
	echo 32 > $p
	echo "flushes for 32 MiB: max_plug_bios=32: $n32, max_plug_bios=1: $n1"
	expect "$name: a smaller value flushes the plug more often" \
		$([ "$n1" -gt $((n32 * 4)) ] && [ "$n1" -ge 8 ]; echo $?)
	check_array md0 && expect "$name: the mirrors agree afterwards" \
		$([ "$(cat /sys/block/md0/md/mismatch_cnt)" -eq 0 ]; echo $?)
	echo > $TR/kprobe_events
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
}

# A rebuild onto a new member skips what the lockless bitmap knows to be
# unused: never written since creation, or discarded.  This is upstream
# (md-llbitmap); nothing here is patched.  The new member is filled with
# 0xff first, so what the rebuild did not copy still reads 0xff.  The same
# steps with the classic internal bitmap are the control: it copies all.
ff_sum() {	# MiB
	dd if=/dev/zero bs=1M count=$1 2>/dev/null | tr '\000' '\377' | md5sum | cut -d" " -f1
}
region_sum() {	# md member-name start-MiB MiB
	off=$(cat /sys/block/$1/md/dev-$2/offset)
	dd if=/dev/$2 bs=512 skip=$((off + $3 * 2048)) count=$(($4 * 2048)) 2>/dev/null |
		md5sum | cut -d" " -f1
}

rebuild_case() {	# bitmap
	bm=$1
	name=rebuild-$bm
	echo "=== $name"
	wipe /dev/vda /dev/vdb /dev/vdc
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=$bm /dev/vda /dev/vdb ||
		{ expect "$name: create array" 1; return; }
	wait_idle md0
	# written at 0..4 MiB, written then discarded at 8..12 MiB, never
	# written at 40..44 MiB.  llbitmap keeps one byte per 64 KiB chunk
	# and, once a 512-byte sector of the bitmap is dirty, marks all of
	# its 512 chunks dirty (llbitmap_infect_dirty_bits), so a write
	# anywhere in 0..32 MiB dirties the whole of it.  The never-written
	# range must lie in the other half of this 63 MiB array.
	dd if=/dev/urandom of=/dev/md0 bs=1M count=4 oflag=direct 2>/dev/null
	dd if=/dev/urandom of=/dev/md0 bs=1M seek=8 count=4 oflag=direct 2>/dev/null
	blkdiscard -o $((8 << 20)) -l $((4 << 20)) /dev/md0
	expect "$name: discard accepted" $?
	mdadm /dev/md0 --fail /dev/vdb --remove /dev/vdb >/dev/null 2>&1
	dd if=/dev/zero bs=1M count=64 2>/dev/null | tr '\000' '\377' |
		dd of=/dev/vdc bs=1M 2>/dev/null
	mdadm /dev/md0 --add /dev/vdc >/dev/null 2>&1
	sleep 1
	wait_idle md0
	ff=$(ff_sum 4)
	w=$(region_sum md0 vdc 0 4)
	u=$(region_sum md0 vdc 40 4)
	d=$(region_sum md0 vdc 8 4)
	echo "  degraded=$(cat /sys/block/md0/md/degraded) written=$w unwritten=$u discarded=$d ff=$ff"
	expect "$name: the written range is rebuilt" \
		$([ "$w" = "$(region_sum md0 vda 0 4)" ]; echo $?)
	case $bm in
	lockless)
		expect "$name: the never-written range is skipped" $([ "$u" = "$ff" ]; echo $?)
		expect "$name: the discarded range is skipped" $([ "$d" = "$ff" ]; echo $?)
		;;
	*)
		expect "$name: the never-written range is copied" $([ "$u" != "$ff" ]; echo $?)
		expect "$name: the discarded range is copied" $([ "$d" != "$ff" ]; echo $?)
		;;
	esac
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc
}

# Pulling a disk: upstream drops the member from userspace, where udev's
# 64-md-raid-assembly.rules runs "mdadm -If <devnode>" on remove.  Run
# what udev runs.  Naming a disk that is not a member is the control.
unplug_case() {
	name=unplug-incremental-fail
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb
	mdadm -If /dev/vdc >/dev/null 2>&1
	expect "$name: a non-member leaves the array alone" \
		$([ -d /sys/block/md0/md/dev-vdb ] && [ "$(cat /sys/block/md0/md/degraded)" = 0 ]; echo $?)
	mdadm -If /dev/vdb >/dev/null 2>&1
	expect "$name: the member is failed and removed" \
		$([ ! -d /sys/block/md0/md/dev-vdb ] && [ "$(cat /sys/block/md0/md/degraded)" = 1 ]; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb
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
plug_case
rebuild_case internal
rebuild_case lockless
unplug_case

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
