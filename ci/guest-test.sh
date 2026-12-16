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
	dmesg | grep -c "md/$pfx:$1: ${2:-[^ ]*}: mismatch at sector"
}

nomem() {	# on|off: fail every slab allocation of md0's raid6 thread
	f=/sys/kernel/debug/failslab
	[ -d $f ] || mount -t debugfs debugfs /sys/kernel/debug
	for p in /proc/[0-9]*; do
		[ "$(cat $p/comm 2>/dev/null)" = md0_raid6 ] && pid=${p#/proc/}
	done
	if [ "$1" = on ]; then
		# GFP_NOIO may reclaim, which failslab skips by default
		echo N > $f/ignore-gfp-wait && echo Y > $f/task-filter &&
			echo 100 > $f/probability && echo -1 > $f/times &&
			echo 0 > $f/verbose && echo 1 > /proc/$pid/make-it-fail
	else
		echo 0 > /proc/$pid/make-it-fail && echo 0 > $f/probability
	fi
}

wipe() {
	for d in "$@"; do
		# all of it: a case that leaves bad data (repair without the
		# fix) must not leak into the next one
		dd if=/dev/zero of=$d bs=1M 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

run_case() {	# name ndisks corrupt(yes|no|abc) [level layout]
	name=$1 ndisks=$2 corrupt=$3 level=${4:-1} opts=${5:+--layout=$5}
	pfx=raid$level bs=64k count=256
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	bad=$(dm_node bad)
	case $ndisks in
	4f) members="/dev/$bad /dev/vda /dev/vdb /dev/vdc"; ndisks=4 ;;
	3f) members="/dev/$bad /dev/vda /dev/vdb"; ndisks=3 ;;
	4) members="/dev/vda /dev/vdb /dev/vdc /dev/$bad" ;;
	3) members="/dev/vda /dev/vdb /dev/$bad" ;;
	2) members="/dev/vda /dev/$bad" ;;
	r6)
		# 64 KiB chunks, written in full stripes of two data chunks, so
		# that no block is read back to compute P and Q: parity computed
		# from data the bad member already corrupted would match it.
		members="/dev/vda /dev/vdb /dev/vdc /dev/$bad"; ndisks=4
		level=6 pfx=raid opts=--chunk=64 bs=128k count=128 ;;
	esac
	# shellcheck disable=SC2086
	mdadm --create /dev/md0 --run --quiet --level=$level $opts \
		--raid-devices=$ndisks \
		--metadata=1.2 --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync bad; return; }

	[ "$corrupt" = yes ] && dm_set bad /dev/vdd bad
	dd if=/dev/zero of=/dev/md0 bs=$bs count=$count oflag=direct 2>/dev/null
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
		case "$name" in *-nomem)
			expect "$name: slab failures armed on the raid thread" \
				$(nomem on; echo $?) ;;
		esac
		check_array md0; rc=$?
		case "$name" in *-nomem) nomem off ;; esac
		if [ $rc -eq 0 ]; then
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
			four-way-one-bad|r10-n3-one-bad)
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
			two-way-one-bad|r10-n2-one-bad)
				expect "$name: bad member is charged" $([ "$badcnt" -gt 0 ]; echo $?)
				expect "$name: the other member is charged too" $([ "$others" -gt 0 ]; echo $?)
				expect "$name: log says it cannot tell" \
					$(dmesg | grep -q "cannot tell which copy is correct"; echo $?)
				expect "$name: log has one line for each member" \
					$([ "$(log_lines md0 $bad)" -eq 1 ] &&
					 [ "$(log_lines md0)" -eq 2 ]; echo $?)
				;;
			raid6-one-bad|raid6-one-bad-nomem)
				# P and Q rotate, so the bad member holds data in
				# some stripes and P or Q in others; with zeroed data
				# every stripe it wrote is wrong, and each one must
				# land on it
				expect "$name: array count is non-zero" $([ "$total" -gt 0 ]; echo $?)
				expect "$name: bad member is charged for every stripe" $([ "$badcnt" -eq "$total" ]; echo $?)
				expect "$name: good members are not charged" $([ "$others" -eq 0 ]; echo $?)
				expect "$name: log names the bad member once" \
					$([ "$(log_lines md0 $bad)" -eq 1 ]; echo $?)
				expect "$name: log names no other member" \
					$([ "$(log_lines md0)" -eq 1 ]; echo $?)
				expect "$name: log never says it cannot tell" \
					$(! dmesg | grep -q "cannot tell which device"; echo $?)
				;;
			four-way-clean|*-clean)
				expect "$name: array count is zero" $([ "$total" -eq 0 ]; echo $?)
				expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
				;;
			esac
		else
			expect "$name: check completes" 1
		fi
		;;
	esac
	echo "--- md/$pfx log (last 3)"
	dmesg | grep "md/$pfx:md0" | tail -3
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

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes
run_case three-way-first-bad-repair 3f yes
run_case four-way-no-majority-repair 4 abc
badblock_case two-way-badblock-repair
run_case raid6-clean r6 no
run_case raid6-one-bad r6 yes
# with no memory to be had, the device is still located
run_case raid6-one-bad-nomem r6 yes

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
