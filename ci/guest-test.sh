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

# the kernel itself must not have complained (KASAN, sleeping in atomic)
wv_end_case() {
	echo "--- md/raid1 log (last 3, and suppression notes)"
	dmesg | grep -E "md/raid1:md0|callbacks suppressed" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync bad
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	if dmesg | grep -qE "BUG:|WARNING:|KASAN"; then
		dmesg | grep -E -A20 "BUG:|WARNING:|KASAN" | head -60
		expect "$name: kernel log is clean" 1
	fi
	dmesg -c >/dev/null
}

# write_verify: the bad member must be charged as the data is written,
# with no check, including on a two-way mirror where check cannot tell.
run_wv_case() {	# name level verify corrupt(yes|no) [behind|skipcopy|flip]
	name=$1 level=$2 verify=$3 corrupt=$4 extra=$5
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	bad=$(dm_node bad)
	opts="--bitmap=none"
	case $level in
	1)	if [ "$extra" = behind ]; then
			opts="--bitmap=internal --write-behind=256"
			members="/dev/vda --write-mostly /dev/$bad"
		else
			members="/dev/vda /dev/$bad"
		fi
		lv="--level=1 --raid-devices=2" ;;
	10n2)	lv="--level=10 --layout=n2 --raid-devices=2"
		members="/dev/vda /dev/$bad" ;;
	10n3)	lv="--level=10 --layout=n3 --raid-devices=3"
		members="/dev/vda /dev/vdb /dev/$bad" ;;
	5|6)	lv="--level=$level --raid-devices=4"
		members="/dev/vda /dev/vdb /dev/vdc /dev/$bad" ;;
	esac
	# shellcheck disable=SC2086
	mdadm --create /dev/md0 --run --quiet $lv \
		--metadata=1.2 $opts --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync bad; return; }
	[ "$extra" = skipcopy ] && echo 1 > /sys/block/md0/md/skip_copy
	# a kernel without the attribute behaves as 0
	echo $verify > /sys/block/md0/md/write_verify 2>/dev/null ||
		[ "$verify" = 0 ] || expect "$name: set write_verify" 1
	echo "write_verify=$(cat /sys/block/md0/md/write_verify 2>&1)" \
		"stable_writes=$(cat /sys/block/md0/queue/stable_writes)"

	[ "$corrupt" = yes ] && dm_set bad /dev/vdd bad
	if [ "$extra" = flip ]; then
		# the submitter changes its pages while they are written
		flipw /dev/md0 2048 || expect "$name: write with changing pages" 1
	else
		dd if=/dev/zero of=/dev/md0 bs=64k count=256 oflag=direct 2>/dev/null
	fi
	sync
	[ "$corrupt" = yes ] && dm_set bad /dev/vdd good
	# write-behind returns before the write-mostly member is done
	[ "$extra" = behind ] && sleep 2
	sleep 6

	badcnt=$(dev_cnt md0 $bad)
	others=0
	for m in /sys/block/md0/md/dev-*; do
		echo "  ${m##*/} mismatch_cnt=$(cat $m/mismatch_cnt)"
		[ "${m##*/}" = "dev-$bad" ] && continue
		others=$((others + $(cat $m/mismatch_cnt)))
	done
	if [ "$corrupt" = yes ] && [ "$verify" != 0 ]; then
		expect "$name: bad member is charged on write" $([ "$badcnt" -gt 0 ]; echo $?)
		expect "$name: good members are not charged" $([ "$others" -eq 0 ]; echo $?)
		expect "$name: log names the bad member" \
			$(dmesg | grep -q "md0: $bad: data read back after write differs"; echo $?)
	else
		expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
	fi
	echo 0 > /sys/block/md0/md/write_verify 2>/dev/null
	wv_end_case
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
# write_verify: off with a bad member, and on with no bad member, must
# charge nothing; on with a bad member must charge it right away; pages
# that the submitter changes in flight must not be charged to anyone
run_wv_case wv-off-two-way-one-bad 1 0 yes
run_wv_case wv-two-way-clean 1 1 no
run_wv_case wv-two-way-one-bad 1 1 yes
run_wv_case wv-sampled-two-way-one-bad 1 4 yes
run_wv_case wv-write-behind-one-bad 1 1 yes behind
run_wv_case wv-two-way-changing-pages 1 1 no flip
run_wv_case wv-raid10-n2-one-bad 10n2 1 yes
run_wv_case wv-raid10-n3-one-bad 10n3 1 yes
run_wv_case wv-raid10-n2-changing-pages 10n2 1 no flip
run_wv_case wv-off-raid5-one-bad 5 0 yes
run_wv_case wv-raid5-clean 5 1 no
run_wv_case wv-raid5-one-bad 5 1 yes
run_wv_case wv-raid5-skip-copy-one-bad 5 1 yes skipcopy
run_wv_case wv-raid5-changing-pages 5 1 no flip
run_wv_case wv-raid6-one-bad 6 1 yes

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
