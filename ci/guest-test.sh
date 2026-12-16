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

# --- RAID5 skewed-parity layouts (left-symmetric-skew1..4)
#
# Four members, three data chunks per row.  Array chunk c is filled with
# the byte 1 << (c % 3), so in every row the data chunks hold 1, 2 and 4
# and the parity chunk holds 7: the first byte of each member chunk says
# which data index, or parity, the kernel put there.

wait_idle() {	# md
	sleep 2
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for $1"; return 1; }
		sleep 1
	done
}

md_sum() {	# bytes: md5 of the first bytes of /dev/md0
	echo 3 > /proc/sys/vm/drop_caches
	dd if=/dev/md0 bs=64k count=$(($1 / 65536)) 2>/dev/null | md5sum | cut -d" " -f1
}

expect_pd() {	# layout row ndisks -> parity slot
	case $1 in
	left-symmetric-skew*)
		s=${1#left-symmetric-skew}
		p=$(($3 - 1 - $2 % ($3 + s)))
		[ $p -lt 0 ] && p=0
		echo $p ;;
	left-*) echo $(($3 - 1 - $2 % $3)) ;;
	right-*) echo $(($2 % $3)) ;;
	parity-first) echo 0 ;;
	parity-last) echo $(($3 - 1)) ;;
	esac
}

expect_dd() {	# layout pd data-index ndisks -> slot
	case $1 in
	*-asymmetric) [ $3 -ge $2 ] && echo $(($3 + 1)) || echo $3 ;;
	parity-first) echo $(($3 + 1)) ;;
	parity-last) echo $3 ;;
	*) echo $((($2 + 1 + $3) % $4)) ;;
	esac
}

placement_case() {	# layout rows
	l=$1 rows=$2 n=4
	echo "=== placement $l"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=$n \
		--chunk=4 --layout=$l --metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "placement $l: create array" 1; return; }
	for b in 1 2 4; do
		dd if=/dev/zero bs=4096 count=1 2>/dev/null |
			tr '\000' "\\00$b" > /run/c$b
	done
	r=0
	while [ $r -lt $rows ]; do
		cat /run/c1 /run/c2 /run/c4
		r=$((r + 1))
	done > /run/pattern
	dd if=/run/pattern of=/dev/md0 bs=12288 oflag=direct conv=fsync 2>/dev/null
	echo 3 > /proc/sys/vm/drop_caches
	bad=0 cnt0=0 cnt1=0 cnt2=0 cnt3=0
	r=0
	while [ $r -lt $rows ]; do
		pd=$(expect_pd $l $r $n)
		for d in vda vdb vdc vdd; do
			i=$(cat /sys/block/md0/md/dev-$d/slot)
			off=$(cat /sys/block/md0/md/dev-$d/offset)
			v=$(dd if=/dev/$d bs=512 skip=$((off + r * 8)) count=1 2>/dev/null |
				od -An -tu1 -N1 | tr -d ' ')
			if [ "$v" = 7 ]; then
				eval "cnt$i=\$((cnt$i + 1))"
				want=$pd
			else
				case $v in 1) j=0 ;; 2) j=1 ;; 4) j=2 ;; *) j=x ;; esac
				[ $j = x ] && want=none || want=$(expect_dd $l $pd $j $n)
			fi
			if [ "$want" != "$i" ]; then
				[ $bad -lt 3 ] && echo "  row $r slot $i: byte $v, expected parity on slot $pd"
				bad=$((bad + 1))
			fi
		done
		r=$((r + 1))
	done
	echo "PARITY $l rows=$rows: slot0=$cnt0 slot1=$cnt1 slot2=$cnt2 slot3=$cnt3"
	expect "placement $l: every chunk of $rows rows is where the layout puts it" $bad
	case $l in
	left-symmetric-skew*)
		s=${l#left-symmetric-skew} k=$((rows / (n + s)))
		expect "placement $l: slot0 holds $((k * (1 + s))) of $rows parity chunks, the others $k each" \
			$([ $cnt0 -eq $((k * (1 + s))) ] && [ $cnt1 -eq $k ] &&
			  [ $cnt2 -eq $k ] && [ $cnt3 -eq $k ]; echo $?)
		;;
	esac
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	rm -f /run/pattern /run/c1 /run/c2 /run/c4
}

f1_case() {
	l=left-symmetric-skew2 name=f1
	echo "=== $name: $l, create, write, check, fail, rebuild"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--chunk=64 --layout=$l --metadata=1.2 --bitmap=none \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; return; }
	wait_idle md0
	expect "$name: md/layout is 33" $([ "$(cat /sys/block/md0/md/layout)" = 33 ]; echo $?)
	expect "$name: --detail names the layout" \
		$(mdadm --detail /dev/md0 | grep -q "Layout : $l"; echo $?)
	expect "$name: --examine names the layout" \
		$(mdadm --examine /dev/vdc | grep -q "Layout : $l"; echo $?)

	size=$((24 * 1024 * 1024))
	dd if=/dev/urandom of=/run/f1.dat bs=64k count=$((size / 65536)) 2>/dev/null
	want=$(md5sum < /run/f1.dat | cut -d" " -f1)
	dd if=/run/f1.dat of=/dev/md0 bs=64k oflag=direct conv=fsync 2>/dev/null
	expect "$name: data reads back" $([ "$(md_sum $size)" = $want ]; echo $?)
	if check_array md0; then
		expect "$name: check finds no mismatch" \
			$([ "$(cat /sys/block/md0/md/mismatch_cnt)" = 0 ]; echo $?)
	else
		expect "$name: check completes" 1
	fi

	# reshape and takeover are refused, by mdadm and by the kernel
	for g in --level=6 --layout=left-symmetric --chunk=128; do
		out=$(mdadm --grow /dev/md0 $g 2>&1)
		expect "$name: mdadm --grow $g is refused for the layout" \
			$(echo "$out" | grep -q "skewed-parity RAID5 array"; echo $?)
	done
	for a in level=6 layout=2 layout=32 chunk_size=131072 raid_disks=5; do
		expect "$name: kernel refuses md/${a%%=*} <- ${a#*=}" \
			$( (echo ${a#*=} > /sys/block/md0/md/${a%%=*}) 2>/dev/null; [ $? -ne 0 ]; echo $?)
	done
	expect "$name: writing the same layout again is accepted" \
		$( (echo 33 > /sys/block/md0/md/layout) 2>/dev/null; echo $?)
	expect "$name: geometry unchanged" $(
		[ "$(cat /sys/block/md0/md/level)" = raid5 ] &&
		[ "$(cat /sys/block/md0/md/layout)" = 33 ] &&
		[ "$(cat /sys/block/md0/md/raid_disks)" = 4 ] &&
		[ "$(cat /sys/block/md0/md/chunk_size)" = 65536 ]; echo $?)

	mdadm --stop /dev/md0 >/dev/null 2>&1
	mdadm --assemble /dev/md0 /dev/vda /dev/vdb /dev/vdc /dev/vdd >/dev/null 2>&1
	expect "$name: assembles with the layout" \
		$([ "$(cat /sys/block/md0/md/layout 2>/dev/null)" = 33 ]; echo $?)
	expect "$name: data after assemble" $([ "$(md_sum $size)" = $want ]; echo $?)

	# slot 0 carries the most parity; lose it
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	expect "$name: degraded read" $([ "$(md_sum $size)" = $want ]; echo $?)
	dd if=/dev/urandom of=/run/f1.new bs=64k count=64 2>/dev/null
	dd if=/run/f1.new of=/run/f1.dat bs=64k seek=128 conv=notrunc 2>/dev/null
	dd if=/run/f1.new of=/dev/md0 bs=64k seek=128 oflag=direct conv=fsync 2>/dev/null
	want=$(md5sum < /run/f1.dat | cut -d" " -f1)
	expect "$name: degraded write reads back" $([ "$(md_sum $size)" = $want ]; echo $?)
	mdadm /dev/md0 --remove /dev/vda >/dev/null 2>&1
	mdadm --zero-superblock /dev/vda
	mdadm /dev/md0 --add /dev/vda >/dev/null 2>&1
	wait_idle md0
	expect "$name: rebuild completes" $([ "$(cat /sys/block/md0/md/degraded)" = 0 ]; echo $?)
	if check_array md0; then
		expect "$name: check after rebuild finds no mismatch" \
			$([ "$(cat /sys/block/md0/md/mismatch_cnt)" = 0 ]; echo $?)
	else
		expect "$name: check after rebuild completes" 1
	fi
	# lose another member, so that reads go through the rebuilt one
	mdadm /dev/md0 --fail /dev/vdc >/dev/null 2>&1
	expect "$name: data through the rebuilt member" $([ "$(md_sum $size)" = $want ]; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	rm -f /run/f1.dat /run/f1.new
}

f1_grow_case() {
	name=f1-grow
	echo "=== $name: three members and a spare, --raid-devices=4"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--layout=left-symmetric-skew1 --metadata=1.2 --bitmap=none \
		--assume-clean /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; return; }
	mdadm /dev/md0 --add /dev/vdd >/dev/null 2>&1
	out=$(mdadm --grow /dev/md0 --raid-devices=4 2>&1)
	expect "$name: mdadm --grow --raid-devices=4 is refused for the layout" \
		$(echo "$out" | grep -q "skewed-parity RAID5 array"; echo $?)
	expect "$name: still three devices, no reshape" $(
		[ "$(cat /sys/block/md0/md/raid_disks)" = 3 ] &&
		[ "$(cat /sys/block/md0/md/reshape_position)" = none ]; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
}

dmesg -c >/dev/null
f1_case
f1_grow_case
# negative control: the existing layouts still put every chunk where
# they always did
for l in left-asymmetric right-asymmetric left-symmetric right-symmetric \
	parity-first parity-last; do
	placement_case $l 16
done
for s in 1 2 3 4; do
	placement_case left-symmetric-skew$s $((4 * (4 + s)))
done

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
