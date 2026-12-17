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

# raid5/raid6: a member whose reads fail at a few places and whose
# rewrite of those places succeeds, as a drive that remaps sectors does.
# dm-dust fails reads of the listed 4 KiB blocks and forgets a block once
# it is written.  Each block costs one correction; once the corrections
# met by normal reads pass the array's max_read_errors the member is
# failed.
#
# how: check  - the errors are met by a check, which corrects them
#               without counting them, as raid1/raid10 do;
#      read   - by reading the array, with 64 KiB chunks and the bad
#               blocks in rows where the member holds data;
#      ro     - the same reads with the array read-only: nothing is
#               rewritten, so nothing is counted;
#      rescue - the same reads at the limit (raid5 only, a member
#               failed first) with rescue set: the member is kept.
run_rerr_case() {	# name level nbad max how
	name=$1 level=$2 nbad=$3 max=$4 how=${5:-check}
	echo "=== $name"
	case $level in
	5) dev=/dev/vdc members="/dev/vda /dev/vdb" n=3 ;;
	6) dev=/dev/vdd members="/dev/vda /dev/vdb /dev/vdc" n=4 ;;
	esac
	chunk=
	[ $how = check ] || chunk=--chunk=64
	dmsetup create --noudevsync dust --table "0 $SECTORS dust $dev 0 4096"
	d=$(dm_node dust)
	mdadm --create /dev/md0 --run --quiet --level=$level --raid-devices=$n \
		$chunk --metadata=1.2 --bitmap=none --assume-clean $members /dev/$d || {
		expect "$name: create array" 1; dmsetup remove --noudevsync dust; return; }
	expect "$name: max_read_errors defaults to 20" \
		$([ "$(cat /sys/block/md0/md/max_read_errors)" = 20 ]; echo $?)
	echo $max > /sys/block/md0/md/max_read_errors
	off=$(( $(cat /sys/block/md0/md/dev-$d/offset) / 8 ))
	k=0
	while [ $k -lt $nbad ]; do
		if [ $how = check ]; then
			# one bad block every 64 KiB, each in a stripe of its own
			b=$((off + k * 16))
		else
			# 64 KiB rows 1, 2, 4, 5, 7, ...: the third member
			# holds parity in rows 0, 3, 6, ...
			b=$((off + (k + k / 2 + 1) * 16))
		fi
		dmsetup message --noudevsync dust 0 addbadblock $b >/dev/null
		k=$((k + 1))
	done
	dmsetup message --noudevsync dust 0 enable
	sleep 6
	case $how in
	check)
		check_array md0 || true ;;
	ro)
		mdadm --readonly /dev/md0
		expect "$name: array is read-only" \
			$([ "$(cat /sys/block/md0/md/array_state)" = readonly ]; echo $?) ;;
	rescue)
		echo 1 > /sys/block/md0/md/rescue
		mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1 ;;
	esac
	if [ $how != check ]; then
		timeout 120 dd if=/dev/md0 of=/dev/null bs=64k count=$((3 * nbad)) \
			iflag=direct 2>/dev/null
		echo "read rc=$?"
	fi
	state=$(cat /sys/block/md0/md/dev-$d/state)
	corrected=$(cat /sys/block/md0/md/dev-$d/errors)
	echo "$d state=$state errors=$corrected array_state=$(cat /sys/block/md0/md/array_state)"
	if [ $how = rescue ]; then
		expect "$name: member is kept" \
			$(echo "$state" | grep -q faulty; [ $? = 1 ]; echo $?)
		expect "$name: array is broken" \
			$([ "$(cat /sys/block/md0/md/array_state)" = broken ]; echo $?)
	elif [ $how = ro ]; then
		expect "$name: member is not failed" \
			$(echo "$state" | grep -qv faulty; echo $?)
		expect "$name: nothing was rewritten" \
			$([ "$corrected" -eq 0 ]; echo $?)
	elif [ $how = check ] || [ $nbad -le $max ]; then
		expect "$name: member is not failed" \
			$(echo "$state" | grep -qv faulty; echo $?)
		expect "$name: every bad block was corrected" \
			$([ "$corrected" -eq $((nbad * 8)) ]; echo $?)
	else
		expect "$name: member is failed" \
			$(echo "$state" | grep -q faulty; echo $?)
		expect "$name: log names the threshold" \
			$(dmesg | grep -q "md/raid:md0: $d: Raid device exceeded read_error threshold \[cur $((max + 1)):max $max\]"; echo $?)
	fi
	echo "--- md/raid log (last 3)"
	dmesg | grep -E "md/raid:md0" | tail -3
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust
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

# a check corrects past the threshold without failing the member
run_rerr_case raid5-check-not-counted 5 8 4 check
run_rerr_case raid6-check-not-counted 6 8 4 check
# normal reads count: below the threshold first
run_rerr_case raid5-read-below-threshold 5 4 4 read
run_rerr_case raid5-read-over-threshold 5 8 4 read
run_rerr_case raid5-readonly-over-threshold 5 8 4 ro
# at the limit with rescue set, read errors keep the member however
# many there are
run_rerr_case raid5-rescue-over-threshold 5 8 4 rescue

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
