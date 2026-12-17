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

wipe() {
	for d in "$@"; do
		dd if=/dev/zero of=$d bs=1M count=8 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

run_case() {	# name ndisks corrupt(yes|no)
	name=$1 ndisks=$2 corrupt=$3
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	bad=$(dm_node bad)
	case $ndisks in
	4f) members="/dev/$bad /dev/vda /dev/vdb /dev/vdc"; ndisks=4 ;;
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
	# the per-device warning is rate limited (printk's default, 10 per 5 s
	# per call site); let the previous case's burst run out first
	sleep 6

	if [ "$name" = four-way-first-bad-repair ]; then
		zero=$(dd if=/dev/zero bs=512 count=32768 2>/dev/null | md5sum | cut -d" " -f1)
		if check_array md0 repair && check_array md0 check; then
			after=$(cat /sys/block/md0/md/mismatch_cnt)
			echo "mismatch_cnt after repair=$after"
			allzero=0
			for m in /sys/block/md0/md/dev-*; do
				d=${m##*/dev-}
				sum=$(member_sum md0 $d)
				echo "  $d data md5=$sum"
				[ "$sum" = "$zero" ] || allzero=1
			done
			expect "$name: check after repair finds nothing" $([ "$after" -eq 0 ]; echo $?)
			expect "$name: every member holds the correct data" $allzero
		else
			expect "$name: repair and check complete" 1
		fi
	elif check_array md0; then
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
			expect "$name: log names the bad member" \
				$(dmesg | grep -q "md/raid1:md0: $bad: mismatch at sector"; echo $?)
			;;
		two-way-one-bad)
			expect "$name: bad member is charged" $([ "$badcnt" -gt 0 ]; echo $?)
			expect "$name: the other member is charged too" $([ "$others" -gt 0 ]; echo $?)
			expect "$name: log says it cannot tell" \
				$(dmesg | grep -q "cannot tell which copy is correct"; echo $?)
			;;
		four-way-clean)
			expect "$name: array count is zero" $([ "$total" -eq 0 ]; echo $?)
			expect "$name: no member is charged" $([ "$((badcnt + others))" -eq 0 ]; echo $?)
			;;
		esac
	else
		expect "$name: check completes" 1
	fi
	echo "--- md/raid1 log (last 3, and suppression notes)"
	dmesg | grep -E "md/raid1:md0|callbacks suppressed" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync bad
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# RAID5, four members, one of them a dm device on /dev/vdd.  The array
# is degraded by failing /dev/vda, and then the dm device returns read
# errors on 256 KiB of its data area, 1 MiB in.  With 64 KiB chunks
# that is chunk rows 16-19, array blocks 48-59 of 64 KiB.  Every other
# block must read back as written.
R5_BLOCKS=192		# 12 MiB of pattern
R5_BAD_FIRST=48
R5_BAD_LAST=59
W=/run/r5
wedged=0

r5_table() {	# data-offset errors(yes|no)
	if [ "$2" = yes ]; then
		e=$(($1 + 2048)) l=512
		printf '0 %d linear /dev/vdd 0\n%d %d error\n%d %d linear /dev/vdd %d\n' \
			$e $e $l $((e + l)) $((SECTORS - e - l)) $((e + l))
	else
		echo "0 $SECTORS linear /dev/vdd 0"
	fi
}

# read every block in the background, so that a read that never
# completes is reported instead of hanging the guest
r5_read_all() {	# result-file
	i=0
	while [ $i -lt $R5_BLOCKS ]; do
		if dd if=/dev/md0 of=$W/blk bs=64k skip=$i count=1 iflag=direct 2>/dev/null; then
			a=$(md5sum < $W/blk)
			b=$(dd if=$W/pat bs=64k skip=$i count=1 2>/dev/null | md5sum)
			# after a write, the new pattern is right as well
			c=x
			[ -f $W/pat2 ] &&
				c=$(dd if=$W/pat2 bs=64k skip=$i count=1 2>/dev/null | md5sum)
			[ "$a" = "$b" ] || [ "$a" = "$c" ] && echo "$i ok" || echo "$i bad"
		else
			echo "$i eio"
		fi
		i=$((i + 1))
	done > "$1"
	echo done >> "$1"
}

# r5_read_all with a time limit; returns 1, and marks the guest wedged,
# if the reads did not finish
r5_read_bounded() {	# name result-file
	r5_read_all $2 &
	pid=$!
	n=0
	while kill -0 $pid 2>/dev/null && [ $n -lt 120 ]; do
		sleep 1; n=$((n + 1))
	done
	if kill -0 $pid 2>/dev/null; then
		expect "$1: reads complete ($(grep -c . $2) of $R5_BLOCKS blocks in 120 s)" 1
		wedged=1
		dmesg | grep -E "md/raid|md0" | tail -5
		return 1
	fi
	return 0
}

block0_intact() {
	dd if=/dev/md0 of=$W/blk bs=64k count=1 iflag=direct 2>/dev/null
	a=$(md5sum < $W/blk)
	b=$(dd if=$W/pat bs=64k count=1 2>/dev/null | md5sum)
	[ "$a" = "$b" ]
}

run_raid5_case() {	# name metadata rescue(yes|no)
	name=$1 meta=$2 rescue=$3
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/vdc /dev/$d"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=$meta --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	dd if=$W/pat of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	# reassemble, so that nothing is left in the stripe cache
	mdadm --stop /dev/md0 >/dev/null 2>&1
	mdadm --assemble --run --quiet /dev/md0 $members ||
		{ expect "$name: assemble array" 1; return; }
	off=$(cat /sys/block/md0/md/dev-$d/offset)
	if [ $rescue = yes ]; then
		echo 1 > /sys/block/md0/md/rescue 2>/dev/null
		expect "$name: rescue can be enabled" \
			$([ "$(cat /sys/block/md0/md/rescue 2>/dev/null)" = 1 ]; echo $?)
	fi
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	r5_table $off yes | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d

	r5_read_bounded $name $W/res || return
	expect "$name: reads complete" 0
	outside_bad=0 inside_eio=0 wrong=0
	while read -r i r; do
		[ "$i" = done ] && continue
		[ "$r" = bad ] && wrong=$((wrong + 1))
		if [ $i -ge $R5_BAD_FIRST ] && [ $i -le $R5_BAD_LAST ]; then
			[ "$r" = eio ] && inside_eio=$((inside_eio + 1))
		else
			[ "$r" = ok ] || outside_bad=$((outside_bad + 1))
		fi
	done < $W/res
	state=$(cat /sys/block/md0/md/dev-$d/state)
	astate=$(cat /sys/block/md0/md/array_state)
	echo "array_state=$astate member state=$state"
	echo "blocks lost outside the error range=$outside_bad," \
		"failed inside=$inside_eio, wrong data=$wrong"
	expect "$name: no block returns wrong data" $([ $wrong -eq 0 ]; echo $?)
	case $name in
	raid5-nobbl)
		# today's behaviour: the member is failed, and with it
		# every stripe of the array
		expect "$name: member is failed" \
			$(echo "$state" | grep -q faulty; echo $?)
		expect "$name: blocks outside the error range are lost" \
			$([ $outside_bad -gt 0 ]; echo $?)
		;;
	*)
		expect "$name: blocks outside the error range read back" \
			$([ $outside_bad -eq 0 ]; echo $?)
		expect "$name: the error range fails" \
			$([ $inside_eio -gt 0 ]; echo $?)
		expect "$name: member is kept" \
			$(echo "$state" | grep -q faulty; [ $? = 1 ]; echo $?)
		;;
	esac
	if [ $rescue = yes ]; then
		expect "$name: array is broken" $([ "$astate" = broken ]; echo $?)
		dd if=/dev/zero of=/dev/md0 bs=64k count=1 oflag=direct 2>/dev/null
		expect "$name: writes are refused" $([ $? != 0 ]; echo $?)
		expect "$name: block 0 still holds the pattern" \
			$(block0_intact; echo $?)
		# raid5_sync_request() skips the whole range when the array
		# is at its limit; a check must not change anything
		check_array md0
		expect "$name: a check runs" $?
		expect "$name: a check leaves the member and the array as they were" \
			$([ "$(cat /sys/block/md0/md/array_state)" = broken ] &&
			 ! grep -q faulty /sys/block/md0/md/dev-$d/state &&
			 block0_intact; echo $?)
		# the member cannot be failed by hand either, as with the
		# last device of a RAID1
		mdadm /dev/md0 --fail /dev/$d >/dev/null 2>&1
		expect "$name: member cannot be failed" \
			$(grep -q faulty /sys/block/md0/md/dev-$d/state; [ $? = 1 ]; echo $?)
	elif [ $name = raid5-bbl ]; then
		# default behaviour otherwise unchanged: still writable
		dd if=$W/pat of=/dev/md0 bs=64k count=1 oflag=direct 2>/dev/null
		expect "$name: writes are accepted" $?
	fi
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0" | grep -v "read error" | tail -4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# The same array, but the dm device fails writes instead of reads on
# the same 256 KiB, and the error range is then written over.  With
# no bad block log nothing records the failed write, so the member's
# old chunk and the new parity disagree there, and rebuilding the
# missing member's chunk from them gives data that was never written.
# The member must be failed, as without rescue, and not kept for reads.
r5w_table() {	# data-offset
	e=$(($1 + 2048)) l=512
	printf '0 %d linear /dev/vdd 0\n%d %d flakey /dev/vdd %d 0 1 1 error_writes\n%d %d linear /dev/vdd %d\n' \
		$e $e $l $e $((e + l)) $((SECTORS - e - l)) $((e + l))
}

run_raid5_write_case() {	# name metadata rescue(yes|no)
	name=$1 meta=$2 rescue=$3
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/vdc /dev/$d"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=$meta --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	dd if=$W/pat of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	off=$(cat /sys/block/md0/md/dev-$d/offset)
	if [ $rescue = yes ]; then
		echo 1 > /sys/block/md0/md/rescue 2>/dev/null
		expect "$name: rescue can be enabled" \
			$([ "$(cat /sys/block/md0/md/rescue 2>/dev/null)" = 1 ]; echo $?)
	fi
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	r5w_table $off | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d
	# one block at a time: dd stops at the first failed write
	i=$R5_BAD_FIRST
	while [ $i -le $R5_BAD_LAST ]; do
		dd if=$W/pat2 of=/dev/md0 bs=64k skip=$i seek=$i count=1 \
			oflag=direct 2>/dev/null
		i=$((i + 1))
	done
	# push the written stripes out of the stripe cache, so that the
	# reads below are rebuilt from the members
	echo 17 > /sys/block/md0/md/stripe_cache_size
	r5_read_bounded $name $W/res || return
	echo 256 > /sys/block/md0/md/stripe_cache_size

	r5_read_bounded $name $W/res || return
	expect "$name: reads complete" 0
	wrong=$(grep -c " bad$" $W/res)
	state=$(cat /sys/block/md0/md/dev-$d/state)
	echo "array_state=$(cat /sys/block/md0/md/array_state) member state=$state wrong data=$wrong"
	expect "$name: no block returns wrong data" $([ $wrong -eq 0 ]; echo $?)
	case $meta in
	0.90)
		expect "$name: member is failed" \
			$(echo "$state" | grep -q faulty; echo $?)
		;;
	*)
		# the failed write went into the bad block log instead
		expect "$name: member is kept" \
			$(echo "$state" | grep -q faulty; [ $? = 1 ]; echo $?)
		;;
	esac
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0" | grep -v "read error" | tail -4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# A four-member RAID5 with nothing missing, whose dm member cannot read
# 256 KiB, 1 MiB into its data, but can write it: raid5 rebuilds the
# blocks from parity, rewrites them, and the rewrite does not read back.
# That is "read error NOT corrected", which records a bad block and
# keeps the member, with rescue set or not: the array still has its
# redundancy, so rescue has nothing to keep.
r5r_table() {	# data-offset
	e=$(($1 + 2048)) l=512
	printf '0 %d linear /dev/vdd 0\n%d %d flakey /dev/vdd %d 0 1 1 error_reads\n%d %d linear /dev/vdd %d\n' \
		$e $e $l $e $((e + l)) $((SECTORS - e - l)) $((e + l))
}

run_raid5_rewrite_case() {	# name rescue(yes|no)
	name=$1 rescue=$2
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/vdc /dev/$d"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=1.2 --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	dd if=$W/pat of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	mdadm --stop /dev/md0 >/dev/null 2>&1
	mdadm --assemble --run --quiet /dev/md0 $members ||
		{ expect "$name: assemble array" 1; return; }
	off=$(cat /sys/block/md0/md/dev-$d/offset)
	[ $rescue = yes ] && echo 1 > /sys/block/md0/md/rescue
	# every block that does not read back counts against max_read_errors
	# where that patch is in; this case is about rescue alone
	echo 10000 > /sys/block/md0/md/max_read_errors
	# "read error NOT corrected" is rate limited; let the last burst pass
	sleep 6
	r5r_table $off | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d
	r5_read_bounded $name $W/res || return
	wrong=$(grep -c " bad$" $W/res)
	lost=$(grep -c " eio$" $W/res)
	state=$(cat /sys/block/md0/md/dev-$d/state)
	astate=$(cat /sys/block/md0/md/array_state)
	echo "array_state=$astate member state=$state wrong=$wrong eio=$lost"
	expect "$name: the rewrite was not corrected" \
		$(dmesg | grep -q "md/raid:md0: read error NOT corrected"; echo $?)
	expect "$name: every block reads back" \
		$([ $wrong -eq 0 ] && [ $lost -eq 0 ]; echo $?)
	expect "$name: member is kept" \
		$(echo "$state" | grep -q faulty; [ $? = 1 ]; echo $?)
	expect "$name: array is not broken" $([ "$astate" != broken ]; echo $?)
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0" | grep -v "read error" | tail -4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# A RAID5 at its limit with rescue set, where the dm member fails a
# write to its metadata: the superblock (sb) or the PPL area (ppl).  A
# member that could not write must be failed, as after a data write
# error, and not kept for reads.
run_raid5_metawrite_case() {	# name sb|ppl
	name=$1 what=$2
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/vdc /dev/$d"
	policy=
	[ $what = ppl ] && policy=--consistency-policy=ppl
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=1.2 --bitmap=none $policy --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	echo 1 > /sys/block/md0/md/rescue
	case $what in
	sb)	s=0 l=$(cat /sys/block/md0/md/dev-$d/offset) ;;
	ppl)	s=$(cat /sys/block/md0/md/dev-$d/ppl_sector)
		l=$(cat /sys/block/md0/md/dev-$d/ppl_size) ;;
	esac
	echo "failing writes to sectors $s+$l"
	if [ $s -gt 0 ]; then
		printf '0 %d linear /dev/vdd 0\n' $s
	fi > $W/tbl
	printf '%d %d flakey /dev/vdd %d 0 1 1 error_writes\n%d %d linear /dev/vdd %d\n' \
		$s $l $s $((s + l)) $((SECTORS - s - l)) $((s + l)) >> $W/tbl
	if [ $what = ppl ]; then
		mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
		sleep 1
		dmsetup reload --noudevsync r5d < $W/tbl &&
			dmsetup resume --noudevsync r5d
		# every fourth stripe has its parity, and so its PPL, on r5d
		dd if=$W/pat of=/dev/md0 bs=4k count=64 oflag=direct 2>/dev/null
	else
		dmsetup reload --noudevsync r5d < $W/tbl &&
			dmsetup resume --noudevsync r5d
		# failing vda writes the superblocks
		mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	fi
	sync
	sleep 2
	state=$(cat /sys/block/md0/md/dev-$d/state)
	echo "array_state=$(cat /sys/block/md0/md/array_state) member state=$state"
	expect "$name: member is failed" \
		$(echo "$state" | grep -q faulty; echo $?)
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0|md: md0" | tail -4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# A three-member RAID5 rebuilding onto a spare (/dev/vdc) when the dm
# member cannot read 256 KiB, 1 MiB in, with rescue set.  The member is
# kept and the array is broken; the partly rebuilt spare must not be
# rebuilt any further, since every stripe the rebuild writes is computed
# from a member already known to be failing.
run_raid5_spare_case() {	# name
	name=$1
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/$d"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--chunk=64 --metadata=1.2 --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	dd if=$W/pat of=/dev/md0 bs=64k count=64 oflag=direct 2>/dev/null
	sync
	echo 1 > /sys/block/md0/md/rescue
	echo 50 > /sys/block/md0/md/sync_speed_min
	echo 100 > /sys/block/md0/md/sync_speed_max
	off=$(cat /sys/block/md0/md/dev-$d/offset)
	mdadm /dev/md0 --add /dev/vdc >/dev/null 2>&1
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	sleep 3
	expect "$name: the rebuild is running" \
		$([ "$(cat /sys/block/md0/md/sync_action)" = recover ]; echo $?)
	r5_table $off yes | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d
	# array blocks 32-39 are chunk rows 16-19
	dd if=/dev/md0 of=/dev/null bs=64k skip=32 count=8 iflag=direct 2>/dev/null &
	sleep 10
	astate=$(cat /sys/block/md0/md/array_state)
	r1=$(cat /sys/block/md0/md/dev-vdc/recovery_start)
	sleep 5
	r2=$(cat /sys/block/md0/md/dev-vdc/recovery_start)
	act=$(cat /sys/block/md0/md/sync_action)
	echo "array_state=$astate sync_action=$act spare recovery_start $r1 -> $r2" \
		"member state=$(cat /sys/block/md0/md/dev-$d/state)"
	expect "$name: array is broken" $([ "$astate" = broken ]; echo $?)
	expect "$name: the rebuild does not go on" \
		$([ "$act" != recover ] && [ "$r1" = "$r2" ]; echo $?)
	echo 200000 > /sys/block/md0/md/sync_speed_max
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0|md: md0" | grep -v "read error" | tail -6
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

dmesg -c >/dev/null
# A member that has seen a write error, at the limit, then fails a read
# elsewhere.  The dm member fails the writes to 256 KiB 2 MiB into its
# data (array blocks 96-107), which the bad block log records, setting
# WriteErrorSeen; then /dev/vda is failed and the member cannot read
# 256 KiB 1 MiB in (blocks 48-59).  The bad block log records that as
# well, and without rescue the array goes on.  With rescue the member
# stays, only the unreadable blocks fail, and writes stop.
r5wes_table() {	# data-offset
	e=$(($1 + 4096)) l=512
	printf '0 %d linear /dev/vdd 0\n%d %d flakey /dev/vdd %d 0 1 1 error_writes\n%d %d linear /dev/vdd %d\n' \
		$e $e $l $e $((e + l)) $((SECTORS - e - l)) $((e + l))
}

run_raid5_wes_read_case() {	# name rescue(yes|no)
	name=$1 rescue=$2
	echo "=== $name"
	if [ $wedged = 1 ]; then
		expect "$name: skipped, an earlier case left a read hanging" 1
		return
	fi
	dmsetup create --noudevsync r5d --table "$(r5_table 0 no)"
	d=$(dm_node r5d)
	members="/dev/vda /dev/vdb /dev/vdc /dev/$d"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=1.2 --bitmap=none --assume-clean $members || {
		expect "$name: create array" 1; dmsetup remove --noudevsync r5d; return; }
	echo 10000 > /sys/block/md0/md/max_read_errors 2>/dev/null
	dd if=$W/pat of=/dev/md0 bs=64k oflag=direct 2>/dev/null
	sync
	off=$(cat /sys/block/md0/md/dev-$d/offset)
	if [ $rescue = yes ]; then
		echo 1 > /sys/block/md0/md/rescue 2>/dev/null
		expect "$name: rescue can be enabled" \
			$([ "$(cat /sys/block/md0/md/rescue 2>/dev/null)" = 1 ]; echo $?)
	fi
	r5wes_table $off | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d
	i=96
	while [ $i -le 107 ]; do
		dd if=$W/pat of=/dev/md0 bs=64k skip=$i seek=$i count=1 \
			oflag=direct 2>/dev/null
		i=$((i + 1))
	done
	state=$(cat /sys/block/md0/md/dev-$d/state)
	echo "after the failed writes: member state=$state"
	expect "$name-control: the member has seen a write error and is kept" \
		$(echo "$state" | grep -q write_error &&
		  ! echo "$state" | grep -q faulty; echo $?)
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	r5_table $off yes | dmsetup reload --noudevsync r5d &&
		dmsetup resume --noudevsync r5d
	echo 17 > /sys/block/md0/md/stripe_cache_size
	echo 256 > /sys/block/md0/md/stripe_cache_size

	r5_read_bounded $name $W/res || return
	outside_bad=0 inside_eio=0
	while read -r i r; do
		[ "$i" = done ] && continue
		if [ $i -ge $R5_BAD_FIRST ] && [ $i -le $R5_BAD_LAST ]; then
			[ "$r" = eio ] && inside_eio=$((inside_eio + 1))
		elif [ $i -lt 96 ] || [ $i -gt 107 ]; then
			[ "$r" = ok ] || outside_bad=$((outside_bad + 1))
		fi
	done < $W/res
	state=$(cat /sys/block/md0/md/dev-$d/state)
	echo "array_state=$(cat /sys/block/md0/md/array_state) member state=$state" \
		"lost outside=$outside_bad failed inside=$inside_eio"
	expect "$name: member is kept" \
		$(echo "$state" | grep -q faulty; [ $? = 1 ]; echo $?)
	expect "$name: blocks outside the error ranges read back" \
		$([ $outside_bad -eq 0 ]; echo $?)
	expect "$name: the read error range fails" \
		$([ $inside_eio -gt 0 ]; echo $?)
	# array_state says "broken" only once the array is clean again; it
	# reads "active" until the safe mode delay after the last write
	n=0
	while [ "$(cat /sys/block/md0/md/array_state)" = active ] && [ $n -lt 10 ]; do
		sleep 1; n=$((n + 1))
	done
	astate=$(cat /sys/block/md0/md/array_state)
	dd if=$W/pat of=/dev/md0 bs=64k count=1 oflag=direct 2>/dev/null
	wrc=$?
	if [ $rescue = yes ]; then
		# past the redundancy: writes stop, as for any member kept
		expect "$name: array is broken" $([ "$astate" = broken ]; echo $?)
		expect "$name: writes are refused" $([ $wrc != 0 ]; echo $?)
	else
		expect "$name: writes are accepted" $wrc
	fi
	echo "--- md/raid log"
	dmesg | grep -E "md/raid:md0" | grep -v "read error" | tail -4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync r5d
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

mkdir -p $W
dd if=/dev/urandom of=$W/pat bs=64k count=$R5_BLOCKS 2>/dev/null
# with a bad block log, a read error at the limit is recorded and the
# member stays; the reader must get an error, not hang, and the array
# stays writable unless rescue is set
run_raid5_case raid5-bbl 1.2 no
run_raid5_case raid5-bbl-rescue 1.2 yes
# negative control: without a bad block log the member is failed, and
# the array loses what it could still have read
run_raid5_case raid5-nobbl 0.90 no
run_raid5_case raid5-nobbl-rescue 0.90 yes
dd if=/dev/urandom of=$W/pat2 bs=64k count=$R5_BLOCKS 2>/dev/null
# negative control: without rescue a failed write fails the member
run_raid5_write_case raid5-nobbl-write 0.90 no
run_raid5_write_case raid5-nobbl-rescue-write 0.90 yes
run_raid5_write_case raid5-bbl-rescue-write 1.2 yes
# with nothing missing, a block that cannot be rewritten keeps the
# member whether rescue is set or not
run_raid5_rewrite_case raid5-rewrite no
run_raid5_rewrite_case raid5-rewrite-rescue yes
# a failed metadata write at the limit fails the member
run_raid5_metawrite_case raid5-sbwrite-rescue sb
run_raid5_metawrite_case raid5-pplwrite-rescue ppl
run_raid5_spare_case raid5-spare-rescue
# a member with a write error behind it fails a read at the limit
run_raid5_wes_read_case raid5-wes-read no
run_raid5_wes_read_case raid5-wes-read-rescue yes

# Reading one copy (bio->bi_read_copy), as a file system would after a
# checksum mismatch.  One member, or two for RAID6, corrupts byte 22 of
# every write while the array is filled with 'x' (0x78); readcopy.ko
# reads the 4 KiB block at sector 0 with the given copy number and logs
# bytes 20..24.  Sector 0 lives on the first member for RAID1, RAID10
# and RAID5, and on the second for RAID6, whose P is on the fourth.
GOOD=7878787878 BAD=7840787878

readcopy() {	# dev copy -> "status bytes"
	dmesg -c >/dev/null
	insmod /readcopy.ko dev=$1 sector=0 copy=$2 2>/dev/null
	dmesg | sed -n 's/.*readcopy: .* status \(-*[0-9]*\) bytes20 \([0-9a-f]*\)$/\1 \2/p' | tail -1
}

copy_is() {	# name dev copy expected what
	r=$(readcopy $2 $3)
	echo "  copy $3 of $2: $r"
	expect "$1: copy $3 $5" $([ "$r" = "$4" ]; echo $?)
}

copy_case() {	# name level members (BAD and BAD2 stand for the dm devices)
	name=$1 level=$2 members=$3
	echo "=== $name"
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	b=/dev/$(dm_node bad) b2=
	case $members in
	*BAD2*)
		dmsetup create --noudevsync bad2 --table "$(dm_table bad2 /dev/vdc good)"
		b2=/dev/$(dm_node bad2) ;;
	esac
	members=$(echo $members | sed "s|BAD2|$b2|; s|BAD|$b|")
	n=$(echo $members | wc -w)
	if mdadm --create /dev/md0 --run --quiet --level=$level --raid-devices=$n \
		--metadata=1.2 --bitmap=none --assume-clean $members; then
		dm_set bad /dev/vdd bad
		[ -n "$b2" ] && dm_set bad2 /dev/vdc bad
		dd if=$W/x of=/dev/md0 bs=64k count=16 oflag=direct 2>/dev/null
		sync
		dm_set bad /dev/vdd good
		[ -n "$b2" ] && dm_set bad2 /dev/vdc good
		max=$(cat /sys/block/md0/queue/max_read_copies)
		echo "  max_read_copies=$max"
		copy_checks
		mdadm --stop /dev/md0 >/dev/null 2>&1
	else
		expect "$name: create array" 1
	fi
	dmsetup remove --noudevsync bad
	[ -n "$b2" ] && dmsetup remove --noudevsync bad2
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

copy_checks() {
	case $level in
	1|10) copies=2 ;;
	5) copies=2 ;;
	6) copies=3 ;;
	esac
	expect "$name: max_read_copies is $copies" $([ "$max" = $copies ]; echo $?)
	# negative control: the bad copy is really there, and copy 1 reads it
	copy_is $name /dev/md0 1 "0 $BAD" "returns the corrupted data"
	case $level in
	6)
		# P is bad too, so the block rebuilt from P is wrong as well
		copy_is $name /dev/md0 2 "0 7838787878" "is rebuilt from the bad P"
		copy_is $name /dev/md0 3 "0 $GOOD" "is rebuilt from Q and is good"
		;;
	*)
		copy_is $name /dev/md0 2 "0 $GOOD" "returns the good data"
		;;
	esac
	copy_is $name /dev/md0 $((copies + 1)) "-22 0000000000" "is refused"
	# nothing was written back: the bad member still holds the bad byte
	off=$(cat /sys/block/md0/md/dev-${b#/dev/}/offset)
	byte=$(dd if=$b bs=512 skip=$off count=1 iflag=direct 2>/dev/null | od -An -tx1 -j21 -N1 | tr -d ' ')
	expect "$name: the bad member is left as it was" $([ "$byte" = 40 ]; echo $?)
	if [ $level = 6 ]; then
		# readcopy.ko tells the copies apart by byte 22 (dm-flakey
		# changed byte 21), so put 0x40 there in the data block too
		printf '\100' | dd of=$b bs=1 seek=$((off * 512 + 22)) conv=notrunc 2>/dev/null
		sync
		# copy 3 and copy 1 of one block at the same time
		dmesg -c >/dev/null
		insmod /readcopy.ko dev=/dev/md0 sector=0 copy=1 copy_b=3 count=5000 2>/dev/null &
		pid=$!
		hung=0
		wait_pid $pid 120 || hung=1
		r=$(dmesg | sed -n 's/.*readcopy-n: //p' | tail -1)
		r2=$(dmesg | sed -n 's/.*readcopy-b: //p' | tail -1)
		echo "  copy 1: $r"
		echo "  copy 3: $r2"
		expect "$name: copy 1 beside copy 3 is always the member's data" \
			$([ $hung = 0 ] && [ "$(field "$r" err)" = 0 ] && [ "$(field "$r" good)" = 0 ]; echo $?)
		expect "$name: copy 3 beside copy 1 is always rebuilt from Q" \
			$([ $hung = 0 ] && [ "$(field "$r2" err)" = 0 ] && [ "$(field "$r2" bad)" = 0 ]; echo $?)
		byte=$(dd if=$b bs=512 skip=$off count=1 iflag=direct 2>/dev/null | od -An -tx1 -j21 -N1 | tr -d ' ')
		r=$(readcopy_n /dev/md0 0 1 4096 1)
		echo "  after: member byte 22 $byte, copy 1 alone: $r"
		# copy 2 is rebuilt from P and does not need Q, on the first member
		qoff=$(cat /sys/block/md0/md/dev-vda/offset)
		qsum=$(dd if=/dev/vda bs=512 skip=$qoff count=8 iflag=direct 2>/dev/null | md5sum)
		echo "$qoff 8" > /sys/block/md0/md/dev-vda/bad_blocks
		copy_is $name /dev/md0 2 "0 7838787878" "does not need Q"
		# Q was rebuilt alongside copy 2 and is not the member's;
		# a plain read of the stripe afterwards must not write it
		# over the bad block
		dd if=/dev/md0 of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null
		sync
		sleep 1
		bb=$(cat /sys/block/md0/md/dev-vda/bad_blocks)
		echo "  Q bad_blocks after: $bb"
		expect "$name: the bad block on Q is left in place" \
			$(echo "$bb" | grep -q "^$qoff 8\$"; echo $?)
		expect "$name: Q is not rewritten with the rebuilt value" \
			$([ "$(dd if=/dev/vda bs=512 skip=$qoff count=8 iflag=direct 2>/dev/null | md5sum)" = "$qsum" ]; echo $?)
	fi
	if [ $level = 5 ]; then
		# a copy rebuilt from parity needs every member
		mdadm /dev/md0 --fail /dev/vdb >/dev/null 2>&1
		copy_is $name /dev/md0 2 "-5 0000000000" "fails once the array is degraded"
	fi
}

readcopy_n() {	# dev sector copy len count -> "count N err E good G bad B pages HEX"
	dmesg -c >/dev/null
	insmod /readcopy.ko dev=$1 sector=$2 copy=$3 len=$4 count=$5 2>/dev/null
	dmesg | sed -n 's/.*readcopy-n: //p' | tail -1
}

field() {	# line name -> value
	echo "$1" | sed -n "s/.* $2 \([0-9a-f]*\).*/\1/p"
}

wait_pid() {	# pid seconds -> 0 if it exited in time
	n=0
	while kill -0 $1 2>/dev/null; do
		n=$((n + 1))
		[ $n -gt $2 ] && return 1
		sleep 1
	done
	return 0
}

# More on RAID5, with 64 KiB chunks so that a 128 KiB read spans two
# data blocks of each stripe.  The array is filled with full-stripe
# writes, so P is computed from the good data and only the first member
# holds the corrupted byte.
r5_more_create() {
	dmsetup create --noudevsync bad --table "$(dm_table bad /dev/vdd good)"
	b=/dev/$(dm_node bad)
	# the second member through dm too, so that its reads can be delayed
	dmsetup create --noudevsync slow --table "$(dm_table slow /dev/vda good)"
	s=/dev/$(dm_node slow)
	if ! mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --metadata=1.2 --bitmap=none --assume-clean \
		$b $s /dev/vdb /dev/vdc; then
		expect "$name: create array" 1
		return 1
	fi
	dm_set bad /dev/vdd bad
	dd if=$W/x of=/dev/md0 bs=192k count=4 oflag=direct 2>/dev/null
	sync
	dm_set bad /dev/vdd good
	off=$(cat /sys/block/md0/md/dev-${b#/dev/}/offset)
}

r5_more_remove() {
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync bad
	dmsetup remove --noudevsync slow
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

h16() {	# byte -> the byte 16 times
	j=0 o=
	while [ $j -lt 16 ]; do o=$o$1; j=$((j + 1)); done
	echo $o
}

set_error() {	# dm-name dev member-offset: a read error on the 4 KiB there
	printf '0 %s linear %s 0\n%s 8 error\n%s %s linear %s %s\n' \
		$3 $2 $3 $(($3 + 8)) $((SECTORS - $3 - 8)) $2 $(($3 + 8)) |
		dmsetup reload --noudevsync $1 && dmsetup resume --noudevsync $1
}

# Copy reads against each other, against check, and against bad blocks
# and read errors on the members they need or do not need.  Sector 0 is
# block 0 of the bad member, sector 128 block 0 of the second member;
# both are in the first stripe, whose P is on the fourth member.
copy_r5_races() {
	name=copy-raid5-races
	echo "=== $name"
	r5_more_create || return
	sb=/sys/block/md0/md/dev-${b#/dev/}
	# leave the bad byte only in block 0 of the first chunk row, so that
	# a check of that row tells whether it saw the member there
	dd if=$W/x of=$b bs=512 seek=$((off + 8)) count=120 conv=notrunc \
		oflag=direct 2>/dev/null
	# dm-flakey's corrupt_bio_byte counts from 1, so it changed byte 21;
	# readcopy.ko tells the copies apart by byte 22, so put 0x40 there too
	printf '\100' | dd of=$b bs=1 seek=$((off * 512 + 22)) conv=notrunc 2>/dev/null
	sync

	# copy 1 and copy 2 of one block at the same time: each gets its own
	dmesg -c >/dev/null
	insmod /readcopy.ko dev=/dev/md0 sector=0 copy=1 copy_b=2 count=20000 2>/dev/null &
	pid=$!
	hung=0
	wait_pid $pid 120 || hung=1
	expect "$name: copy 1 and copy 2 at once finish" $hung
	[ $hung = 1 ] && { echo "  (array left as it is)"; return; }
	r=$(dmesg | sed -n 's/.*readcopy-n: //p' | tail -1)
	r2=$(dmesg | sed -n 's/.*readcopy-b: //p' | tail -1)
	echo "  copy 1: $r"
	echo "  copy 2: $r2"
	expect "$name: copy 1 beside copy 2 is always the member's data" \
		$([ "$(field "$r" err)" = 0 ] && [ "$(field "$r" good)" = 0 ]; echo $?)
	expect "$name: copy 2 beside copy 1 is always rebuilt" \
		$([ "$(field "$r2" err)" = 0 ] && [ "$(field "$r2" bad)" = 0 ]; echo $?)
	# what the member holds now, and copy 1 on its own
	byte=$(dd if=$b bs=512 skip=$off count=1 iflag=direct 2>/dev/null | od -An -tx1 -j21 -N1 | tr -d ' ')
	r=$(readcopy_n /dev/md0 0 1 4096 1)
	echo "  after: member byte 22 $byte, copy 1 alone: $r"

	# a read still waiting for a member when check starts: check waits
	# for it, and the read returns the rebuilt data
	printf '0 %s delay /dev/vda 0 3000\n' $SECTORS |
		dmsetup reload --noudevsync slow && dmsetup resume --noudevsync slow
	dmesg -c >/dev/null
	insmod /readcopy.ko dev=/dev/md0 sector=0 copy=2 2>/dev/null &
	pid=$!
	t0=$(date +%s)
	# start check only once the read has reached md; the slow member
	# holds it for 3 s
	n=0
	while [ "$(awk '{print $1}' /sys/block/md0/inflight)" = 0 ] && [ $n -lt 50 ]; do
		n=$((n + 1)); usleep 100000
	done
	echo "  reads in flight on the array: $(cat /sys/block/md0/inflight)"
	echo 0 > /sys/block/md0/md/sync_min
	echo 128 > /sys/block/md0/md/sync_max
	echo check > /sys/block/md0/md/sync_action
	hung=0
	wait_pid $pid 60 || hung=1
	t1=$(date +%s)
	dm_set slow /dev/vda good
	# init returns an error so the module is not kept, and the read can
	# be made a second time; that one starts with check running and is
	# refused.  The first is the one that was in flight.
	r=$(dmesg | sed -n 's/.*readcopy-n: //p' | head -1)
	echo "  the read took $((t1 - t0)) s"
	echo "  copy 2 with check started behind it: $r"
	expect "$name: copy 2 in flight when check starts finishes" $hung
	[ $hung = 1 ] && { echo "  (array left as it is)"; return; }
	expect "$name: copy 2 in flight when check starts is rebuilt" \
		$([ "$(field "$r" err)" = 0 ] && [ "$(field "$r" good)" = 1 ] &&
		  [ $((t1 - t0)) -ge 2 ]; echo $?)
	# check stops at sync_max and waits there; read the count, then end it
	n=0
	while [ "$(cut -d' ' -f1 /sys/block/md0/md/sync_completed)" != 128 ] &&
	      [ "$(cat /sys/block/md0/md/sync_action)" != idle ] && [ $n -lt 120 ]; do
		n=$((n + 1)); sleep 1
	done
	mm=$(cat /sys/block/md0/md/mismatch_cnt)
	echo idle > /sys/block/md0/md/sync_action
	n=0
	while [ "$(cat /sys/block/md0/md/sync_action)" != idle ] && [ $n -lt 30 ]; do
		n=$((n + 1)); sleep 1
	done
	echo max > /sys/block/md0/md/sync_max
	echo 0 > /sys/block/md0/md/sync_min
	echo "  that check, of the first chunk row: mismatch_cnt=$mm"
	# what was rebuilt is not left in the stripe cache, where check
	# would take it for the member's data
	expect "$name: check after copy 2 still sees the bad member" \
		$([ "$mm" -gt 0 ]; echo $?)

	# copy 2 of the second member's block needs the bad member's block: a
	# read error there fails it, and the member stays
	set_error bad /dev/vdd $off
	r=$(readcopy_n /dev/md0 128 2 4096 1); echo "  copy 2 needing a read error: $r"
	dm_set bad /dev/vdd good
	expect "$name: copy 2 fails on a read error where it is rebuilt from" \
		$([ "$(field "$r" err)" = 1 ]; echo $?)
	state=$(cat $sb/state)
	expect "$name: the member is not failed for it" \
		$(case $state in (*faulty*) echo 1 ;; (*) echo 0 ;; esac)

	# a bad block on the member that holds the block: copy 2 does not
	# need it and writes nothing there
	echo "$off 8" > $sb/bad_blocks
	bbl=$(cat $sb/bad_blocks)
	r=$(readcopy_n /dev/md0 0 2 4096 1); echo "  copy 2 over a bad block: $r"
	expect "$name: copy 2 is rebuilt over a bad block" \
		$([ "$(field "$r" err)" = 0 ] && [ "$(field "$r" good)" = 1 ]; echo $?)
	sleep 1
	byte=$(dd if=$b bs=512 skip=$off count=1 iflag=direct 2>/dev/null | od -An -tx1 -j21 -N1 | tr -d ' ')
	echo "  member byte 22: $byte, bad_blocks: $(cat $sb/bad_blocks | tr '\n' ' ')"
	expect "$name: nothing is written over the bad block" \
		$([ "$byte" = 40 ] && [ "$(cat $sb/bad_blocks)" = "$bbl" ]; echo $?)

	# that bad block is in the stripe of the second member's block too;
	# copy 1 of that block does not need it
	r=$(readcopy_n /dev/md0 128 1 4096 1); echo "  copy 1 beside a bad block: $r"
	expect "$name: copy 1 does not need the other members" \
		$([ "$(field "$r" err)" = 0 ] && [ "$(field "$r" good)" = 1 ]; echo $?)
	r5_more_remove
}

copy_r5_more() {
	name=copy-raid5-more
	echo "=== $name"
	r5_more_create || return

	# a read across the chunk boundary: each data block is the copy asked
	# for.  dm-flakey corrupts one byte per bio, so put the bad byte into
	# every page of the first chunk on the bad member by hand; copy 2 of
	# the second chunk is then rebuilt from P and those pages.
	j=0
	while [ $j -lt 16 ]; do
		printf '\100' | dd of=$b bs=1 seek=$(((off + j * 8) * 512 + 22)) \
			conv=notrunc 2>/dev/null
		j=$((j + 1))
	done
	sync
	r=$(readcopy_n /dev/md0 0 1 131072 1); echo "  copy 1, 128 KiB: $r"
	expect "$name: copy 1 across chunks is what the members hold" \
		$([ "$(field "$r" pages)" = "$(h16 40)$(h16 78)" ]; echo $?)
	r=$(readcopy_n /dev/md0 0 2 131072 1); echo "  copy 2, 128 KiB: $r"
	expect "$name: copy 2 across chunks rebuilds every data block" \
		$([ "$(field "$r" err)" = 0 ] &&
		  [ "$(field "$r" pages)" = "$(h16 78)$(h16 40)" ]; echo $?)

	# the choice is not passed through a stacked device
	dmsetup create --noudevsync above --table \
		"0 $(cat /sys/block/md0/size) linear /dev/md0 0"
	copy_is $name /dev/$(dm_node above) 1 "-95 0000000000" "is refused by dm on top"
	dmsetup remove --noudevsync above

	# a read error on the member that holds copy 1 fails the read; it is
	# not rebuilt from parity, and the member stays
	printf '0 %s linear /dev/vdd 0\n%s 8 error\n%s %s linear /dev/vdd %s\n' \
		$off $off $((off + 8)) $((SECTORS - off - 8)) $((off + 8)) |
		dmsetup reload --noudevsync bad && dmsetup resume --noudevsync bad
	copy_is $name /dev/md0 1 "-5 0000000000" "fails on a read error"
	dm_set bad /dev/vdd good
	state=$(cat /sys/block/md0/md/dev-${b#/dev/}/state)
	echo "  member state: $state"
	expect "$name: the member is not failed for it" \
		$(case $state in (*faulty*) echo 1 ;; (*) echo 0 ;; esac)

	# a bad block there likewise (sector 32: 16 KiB into the first chunk)
	echo "$((off + 32)) 8" > /sys/block/md0/md/dev-${b#/dev/}/bad_blocks
	r=$(readcopy_n /dev/md0 32 1 4096 1); echo "  copy 1 on a bad block: $r"
	expect "$name: copy 1 fails on a bad block" \
		$([ "$(field "$r" err)" = 1 ]; echo $?)
	r5_more_remove

	# a fresh array for what could hang
	r5_more_create || return

	# check started while copy reads run: none returns the member's data
	# as copy 2, none hangs, and the cache is left as the members are
	nbad=0 hung=0
	for i in 1 2 3; do
		dmesg -c >/dev/null
		insmod /readcopy.ko dev=/dev/md0 sector=0 copy=2 count=200000 2>/dev/null &
		pid=$!
		# let the reads start: once check runs, new ones are refused
		sleep 1
		echo check > /sys/block/md0/md/sync_action
		wait_pid $pid 60 || { hung=1; break; }
		r=$(dmesg | sed -n 's/.*readcopy-n: //p' | tail -1)
		echo "  copy 2 during check: $r"
		v=$(field "$r" bad)
		nbad=$((nbad + ${v:-1}))
		n=0
		while [ "$(cat /sys/block/md0/md/sync_action)" != idle ] && [ $n -lt 60 ]; do
			n=$((n + 1)); sleep 1
		done
	done
	expect "$name: copy reads alongside check finish" $hung
	if [ $hung = 1 ]; then
		echo "  (array left as it is)"
		return
	fi
	expect "$name: copy 2 alongside check is never the member's data" \
		$([ $nbad = 0 ]; echo $?)
	copy_is $name /dev/md0 1 "0 $BAD" "still returns the member's data"
	copy_is $name /dev/md0 2 "0 $GOOD" "is still rebuilt"

	# writes to the next data block of the same stripes (sector 192 is
	# block 8 of the second chunk) while copy 2 of block 8 of the first
	# chunk is read over and over
	dmesg -c >/dev/null
	insmod /readcopy.ko dev=/dev/md0 sector=64 copy=2 count=20000 2>/dev/null &
	pid=$!
	i=0
	while [ $i -lt 300 ]; do
		dd if=$W/x of=/dev/md0 bs=4k seek=24 count=1 oflag=direct 2>/dev/null
		i=$((i + 1))
	done
	hung=0
	wait_pid $pid 60 || hung=1
	expect "$name: copy reads alongside writes finish" $hung
	[ $hung = 1 ] && { echo "  (array left as it is)"; return; }
	r=$(dmesg | sed -n 's/.*readcopy-n: //p' | tail -1)
	echo "  copy 2 alongside writes: $r"
	expect "$name: copy reads alongside writes succeed" \
		$([ "$(field "$r" err)" = 0 ]; echo $?)
	r5_more_remove
}

if [ -f /readcopy.ko ]; then
	dd if=/dev/zero bs=64k count=16 2>/dev/null | tr '\000' x > $W/x
	copy_case copy-raid1 1 "BAD /dev/vda"
	copy_case copy-raid10 10 "BAD /dev/vda /dev/vdb /dev/vdc"
	copy_case copy-raid5 5 "BAD /dev/vda /dev/vdb /dev/vdc"
	copy_case copy-raid6 6 "/dev/vda BAD /dev/vdb BAD2"
	# negative control: a device that cannot choose refuses the request
	echo "=== copy-unsupported"
	copy_is copy-unsupported /dev/vda 1 "-95 0000000000" "is refused by a plain disk"
	copy_is copy-unsupported /dev/vda 0 "0 0000000000" "0 reads as before"
	copy_r5_races
	# last: before the fixes the reads alongside check and writes hang
	copy_r5_more
else
	echo "=== copy cases skipped: this kernel has no bi_read_copy"
fi

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
