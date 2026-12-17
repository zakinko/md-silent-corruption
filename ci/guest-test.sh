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

feature_map() {	# dev
	dd if=$1 bs=4 skip=1026 count=1 2>/dev/null | od -An -tu4 | tr -d ' '
}

# A multi-zone RAID0 created with an explicit layout carries
# MD_FEATURE_RAID0_LAYOUT.  A superblock rewrite by the kernel must keep
# it, or the array no longer assembles with raid0.default_layout unset.
# The second zone needs two devices, or the layout is ignored.
raid0_layout_case() {
	name=raid0-layout
	echo "=== $name"
	dmsetup create --noudevsync half --table "0 65536 linear /dev/vdc 0"
	half=$(dm_node half)
	if mdadm --create /dev/md0 --run --quiet --level=0 --raid-devices=3 \
		--metadata=1.2 --layout=original --chunk=64 \
		/dev/vda /dev/vdb /dev/$half; then
		before=$(feature_map /dev/vda)
		# writing new_level marks the superblock dirty; stopping the
		# array writes it out
		echo 0 > /sys/block/md0/md/new_level
		mdadm --stop /dev/md0 >/dev/null 2>&1
		after=$(feature_map /dev/vda)
		echo "feature_map at create=$before after rewrite=$after"
		expect "$name: mdadm set the layout flag" $([ $((before & 4096)) -ne 0 ]; echo $?)
		expect "$name: a superblock rewrite keeps the flag" $([ $((after & 4096)) -ne 0 ]; echo $?)
		mdadm --assemble /dev/md0 /dev/vda /dev/vdb /dev/$half >/dev/null 2>&1
		expect "$name: the array assembles again" $?
		dmesg | grep "md/raid0" | tail -2
		mdadm --stop /dev/md0 >/dev/null 2>&1
	else
		expect "$name: create array" 1
	fi
	dmsetup remove --noudevsync half
	wipe /dev/vda /dev/vdb /dev/vdc
	dmesg -c >/dev/null
}

sb_level() {	# dev
	dd if=$1 bs=4 skip=1042 count=1 2>/dev/null | od -An -td4 | tr -d ' '
}

# A takeover to raid0 leaves the layout at 0, which raid0 treats as no
# layout.  The superblock written afterwards must not gain
# MD_FEATURE_RAID0_LAYOUT, which kernels predating it refuse.
raid0_takeover_case() {
	name=raid0-takeover
	echo "=== $name"
	if mdadm --create /dev/md0 --run --quiet --force --level=1 \
		--raid-devices=1 --metadata=1.2 --bitmap=none /dev/vda; then
		echo raid0 > /sys/block/md0/md/level
		expect "$name: the level changed" \
			$([ "$(cat /sys/block/md0/md/level)" = raid0 ]; echo $?)
		mdadm --stop /dev/md0 >/dev/null 2>&1
		fm=$(feature_map /dev/vda)
		lv=$(sb_level /dev/vda)
		echo "level=$lv feature_map=$fm"
		expect "$name: the superblock was rewritten as raid0" $([ "$lv" = 0 ]; echo $?)
		expect "$name: no layout flag" $([ $((fm & 4096)) -eq 0 ]; echo $?)
		mdadm --assemble /dev/md0 /dev/vda >/dev/null 2>&1
		expect "$name: the array assembles again" $?
		mdadm --stop /dev/md0 >/dev/null 2>&1
	else
		expect "$name: create array" 1
	fi
	wipe /dev/vda
	dmesg -c >/dev/null
}

# Two partitions on one disk, written as an MBR by hand: busybox may
# come without fdisk.  1: 2048+63488, 2: 65536+65536 sectors.
two_partitions() {	# dev
	# built in a file: dd reading a pipe may stop at a short read
	{
		dd if=/dev/zero bs=446 count=1 2>/dev/null
		printf '\000\000\000\000\203\000\000\000\000\010\000\000\000\370\000\000'
		printf '\000\000\000\000\203\000\000\000\000\000\001\000\000\000\001\000'
		dd if=/dev/zero bs=32 count=1 2>/dev/null
		printf '\125\252'
	} > /run/mbr
	dd if=/run/mbr of=$1 bs=512 count=1 conv=notrunc 2>/dev/null
	blockdev --rereadpt $1
	n=0
	while [ ! -b ${1}2 ] && [ $n -lt 10 ]; do sleep 1; n=$((n + 1)); done
	[ -b ${1}2 ] || { echo "no partitions on $1:"; grep "${1#/dev/}" /proc/partitions; }
}

# A check queued behind another array on the same disks must show up in
# /proc/mdstat as a waiting check, not as a waiting resync.
mdstat_delayed_case() {
	name=mdstat-delayed
	echo "=== $name"
	two_partitions /dev/vda
	two_partitions /dev/vdb
	for n in 0 1; do
		p=$((n + 1))
		mdadm --create /dev/md$n --run --quiet --level=1 --raid-devices=2 \
			--metadata=1.2 --bitmap=none --assume-clean \
			/dev/vda$p /dev/vdb$p || { expect "$name: create md$n" 1; return; }
		echo 100 > /sys/block/md$n/md/sync_speed_min
		echo 1000 > /sys/block/md$n/md/sync_speed_max
	done
	echo check > /sys/block/md0/md/sync_action
	sleep 2
	echo check > /sys/block/md1/md/sync_action
	sleep 2
	cat /proc/mdstat
	expect "$name: one array waits" $(grep -q "=DELAYED" /proc/mdstat; echo $?)
	expect "$name: the waiting action is named check" \
		$(grep -q "check=DELAYED" /proc/mdstat; echo $?)
	for n in 0 1; do
		echo idle > /sys/block/md$n/md/sync_action
		mdadm --stop /dev/md$n >/dev/null 2>&1
	done
	# the second partition lies past what wiping the disk reaches
	wipe /dev/vda1 /dev/vda2 /dev/vdb1 /dev/vdb2
	wipe /dev/vda /dev/vdb
	blockdev --rereadpt /dev/vda
	blockdev --rereadpt /dev/vdb
	dmesg -c >/dev/null
}

# serialize_policy on raid10: off by default, can be switched on, and
# overlapping writes from several writers then finish and leave the
# copies equal.  With far copies one device holds two copies of the
# same array sector, which must not wait on each other.
raid10_serialize_case() {	# layout
	name=raid10-serialize-$1
	echo "=== $name"
	# --assume-clean takes the copies as equal: with far copies the second
	# half of each disk holds them, past what wipe clears, and earlier
	# cases leave data there
	for d in /dev/vda /dev/vdb /dev/vdc /dev/vdd; do
		dd if=/dev/zero of=$d bs=1M 2>/dev/null
	done
	mdadm --create /dev/md0 --run --quiet --level=10 --layout=$1 \
		--raid-devices=4 --metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; return; }
	sp=/sys/block/md0/md/serialize_policy
	# a kernel without the patch logs the refusal to the console, which
	# lands in the middle of the FAIL line and hides its case name
	dmesg -n 1
	expect "$name: off by default" $([ "$(cat $sp)" = 0 ]; echo $?)
	echo 1 > $sp 2>/dev/null
	expect "$name: can be switched on" $([ "$(cat $sp)" = 1 ]; echo $?)
	pids=
	for c in A B C D; do
		tr '\000' $c < /dev/zero |
			dd of=/dev/md0 bs=64k count=64 iflag=fullblock oflag=direct 2>/dev/null &
		pids="$pids $!"
	done
	n=0
	while [ $n -lt 120 ]; do
		alive=
		for p in $pids; do kill -0 $p 2>/dev/null && alive=yes; done
		[ -z "$alive" ] && break
		sleep 1; n=$((n + 1))
	done
	expect "$name: overlapping writes finish" $([ $n -lt 120 ]; echo $?)
	if [ $n -lt 120 ] && check_array md0; then
		cnt=$(cat /sys/block/md0/md/mismatch_cnt)
		echo "mismatch_cnt=$cnt"
		expect "$name: copies are equal" $([ "$cnt" -eq 0 ]; echo $?)
	fi
	echo 0 > $sp 2>/dev/null
	expect "$name: can be switched off" $([ "$(cat $sp)" != 1 ]; echo $?)
	dmesg -n 7
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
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
raid0_layout_case
raid0_takeover_case
mdstat_delayed_case
raid10_serialize_case n2
raid10_serialize_case f2

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
