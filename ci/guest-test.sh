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

# --- Knobs that Synology DSM changes or adds, and their upstream
# counterparts.  DSM ships the dangerous setting as the default; upstream
# keeps it off and lets the administrator choose.  Each case checks the
# default first (the negative control), then the knob.  The disks are
# used whole and wiped afterwards.

K1=${K1:-vda} K2=${K2:-vdb} K3=${K3:-vdc}
KT=${KT:-/run/knobs}
MDMOD=/sys/module/md_mod/parameters
R5MOD=/sys/module/raid456/parameters
ZERO512K=$(dd if=/dev/zero bs=512 count=1024 2>/dev/null | md5sum | cut -d" " -f1)
mkdir -p $KT

md_of() {	# member -> the md device holding it
	ls /sys/block/$1/holders 2>/dev/null | grep '^md' | head -1
}

stop_all() {
	for m in /sys/block/md*; do
		[ -e "$m" ] && mdadm --stop /dev/${m##*/} >/dev/null 2>&1
	done
	sleep 1
}

wait_idle() {	# md
	n_=0
	while [ "$(cat /sys/block/$1/md/sync_action 2>/dev/null)" != idle ]; do
		n_=$((n_ + 1))
		[ $n_ -gt 300 ] && return 1
		sleep 1
	done
}

# Leave a 3-disk raid5 looking as it would after a crash: run it dirty,
# copy each member's metadata area while it says so, stop it (which
# marks it clean), then put the dirty copy back.
make_dirty_raid5() {
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/$K1 /dev/$K2 /dev/$K3 || return 1
	echo 0 > /sys/block/md0/md/safe_mode_delay
	dd if=/dev/zero of=/dev/md0 bs=64k count=16 oflag=direct 2>/dev/null
	sleep 1
	[ "$(cat /sys/block/md0/md/array_state)" = active ] ||
		{ echo "md0 is $(cat /sys/block/md0/md/array_state), not active"; return 1; }
	sync
	echo 3 > /proc/sys/vm/drop_caches
	for d in $K1 $K2 $K3; do
		dd if=/dev/$d of=$KT/meta-$d bs=512 \
			count=$(cat /sys/block/md0/md/dev-$d/offset) 2>/dev/null
	done
	mdadm --stop /dev/md0 >/dev/null 2>&1
	for d in $K1 $K2 $K3; do
		dd if=$KT/meta-$d of=/dev/$d bs=512 oflag=direct conv=notrunc 2>/dev/null
		rm -f $KT/meta-$d
	done
	echo 3 > /proc/sys/vm/drop_caches
	mdadm --examine /dev/$K1 | grep -q 'State : active'
}

knob_done() {
	stop_all
	wipe /dev/$K1 /dev/$K2 /dev/$K3
	dmesg -c >/dev/null
}

# DSM: sb_not_clean, no resync after a dirty shutdown.
# Upstream: writing "none" to md/resync_start before the array writes.
case_resync_start() {
	kn=dirty-resync
	echo "=== $kn"
	if make_dirty_raid5; then
		dmesg -c >/dev/null
		mdadm --assemble /dev/md0 /dev/$K1 /dev/$K2 /dev/$K3 >/dev/null 2>&1
		sleep 1
		wait_idle md0
		expect "$kn: default resyncs a dirty array" \
			$(dmesg | grep -q "md: resync of RAID array md0"; echo $?)
		stop_all
	else
		expect "$kn: make a dirty array" 1
	fi
	wipe /dev/$K1 /dev/$K2 /dev/$K3
	if make_dirty_raid5; then
		dmesg -c >/dev/null
		# read-only, so that nothing starts the resync before
		# resync_start is written; it takes a write only when frozen
		mdadm --assemble --readonly /dev/md0 /dev/$K1 /dev/$K2 /dev/$K3 >/dev/null 2>&1
		md=md0
		echo "  readonly: resync_start=$(cat /sys/block/$md/md/resync_start)"
		echo frozen > /sys/block/$md/md/sync_action
		echo none > /sys/block/$md/md/resync_start
		echo idle > /sys/block/$md/md/sync_action
		mdadm --readwrite /dev/$md
		dd if=/dev/zero of=/dev/$md bs=4k count=1 oflag=direct 2>/dev/null
		sleep 2
		wait_idle $md
		echo "  started: $(cat /sys/block/$md/md/array_state) resync_start=$(cat /sys/block/$md/md/resync_start)"
		expect "$kn: resync_start=none starts it" \
			$([ "$(cat /sys/block/$md/md/array_state)" != inactive ]; echo $?)
		expect "$kn: resync_start=none skips the resync" \
			$(! dmesg | grep -q "md: resync of RAID array"; echo $?)
	else
		expect "$kn: make a dirty array" 1
	fi
	knob_done
}

# DSM: start_dirty_degraded defaults to 1.
# Upstream: md_mod.start_dirty_degraded, default 0.
case_dirty_degraded() {
	kn=dirty-degraded
	echo "=== $kn"
	expect "$kn: start_dirty_degraded defaults to 0" \
		$([ "$(cat $MDMOD/start_dirty_degraded)" = 0 ]; echo $?)
	for v in 0 1; do
		wipe /dev/$K1 /dev/$K2 /dev/$K3
		make_dirty_raid5 || { expect "$kn: make a dirty array" 1; continue; }
		echo $v > $MDMOD/start_dirty_degraded
		dmesg -c >/dev/null
		mdadm --incremental /dev/$K1 >/dev/null 2>&1
		mdadm --incremental /dev/$K2 >/dev/null 2>&1
		md=$(md_of $K1)
		mdadm --run /dev/$md >/dev/null 2>&1
		sleep 1
		st=$(cat /sys/block/$md/md/array_state 2>/dev/null)
		echo "  start_dirty_degraded=$v: $md $st"
		dmesg | grep "md/raid:$md" | tail -2
		if [ $v = 0 ]; then
			expect "$kn: default refuses a dirty degraded array" \
				$(dmesg | grep -q "md/raid:$md: cannot start dirty degraded array"; echo $?)
			expect "$kn: default leaves it stopped" \
				$([ "$st" = inactive ] || [ -z "$st" ]; echo $?)
		else
			expect "$kn: start_dirty_degraded=1 starts it" \
				$(dmesg | grep -q "md/raid:$md: starting dirty degraded array"; echo $?)
			expect "$kn: start_dirty_degraded=1 leaves it running" \
				$([ -n "$st" ] && [ "$st" != inactive ]; echo $?)
		fi
		stop_all
	done
	echo 0 > $MDMOD/start_dirty_degraded
	knob_done
}

# DSM: raid456.devices_handle_discard_safely defaults to Y.
# Upstream: the same parameter, default N.  With N the array completes
# a discard without passing it on; with Y the members are discarded.
case_discard() {
	kn=raid5-discard
	echo "=== $kn"
	expect "$kn: devices_handle_discard_safely defaults to N" \
		$([ "$(cat $R5MOD/devices_handle_discard_safely)" = N ]; echo $?)
	echo "  $K1 discard_max_bytes=$(cat /sys/block/$K1/queue/discard_max_bytes)"
	for v in N Y; do
		wipe /dev/$K1 /dev/$K2 /dev/$K3
		echo $v > $R5MOD/devices_handle_discard_safely
		mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
			--chunk=64 --metadata=1.2 --bitmap=none --assume-clean \
			/dev/$K1 /dev/$K2 /dev/$K3 ||
			{ expect "$kn: create array" 1; continue; }
		dd if=/dev/urandom of=/dev/md0 bs=64k count=16 oflag=direct 2>/dev/null
		sync
		blkdiscard -o 0 -l 1048576 /dev/md0
		echo "  $v: blkdiscard rc=$?"
		sync
		echo 3 > /proc/sys/vm/drop_caches
		sum=$(dd if=/dev/$K1 bs=512 skip=$(cat /sys/block/md0/md/dev-$K1/offset) \
			count=1024 2>/dev/null | md5sum | cut -d" " -f1)
		if [ $v = N ]; then
			expect "$kn: default does not discard the members" \
				$([ "$sum" != "$ZERO512K" ]; echo $?)
		else
			expect "$kn: Y discards the members" \
				$([ "$sum" = "$ZERO512K" ]; echo $?)
		fi
		stop_all
	done
	echo N > $R5MOD/devices_handle_discard_safely
	knob_done
}

# DSM: rmw_level 0 (always reconstruct-write) while it tracks ranges it
# has not resynced.  Upstream: md/rmw_level, default 1.  Six members, so
# a 4 KiB write costs fewer reads as read-modify-write than as
# reconstruct-write.  A byte poked into stripe 0's parity survives a
# read-modify-write; a reconstruct-write recomputes the parity.
case_rmw_level() {
	kn=raid5-rmw-level
	echo "=== $kn"
	half=$(( $(cat /sys/block/$K1/size) / 2 ))
	for v in default 0; do
		parts=
		i=0
		for d in $K1 $K2 $K3; do
			for o in 0 $half; do
				echo "0 $half linear /dev/$d $o" |
					dmsetup create --noudevsync p$i
				parts="$parts /dev/$(dm_node p$i)"
				i=$((i + 1))
			done
		done
		last=$(dm_node p5)
		if mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=6 \
			--layout=left-symmetric --chunk=64 --metadata=1.2 \
			--bitmap=none --assume-clean $parts; then
			[ $v = default ] && expect "$kn: rmw_level defaults to 1" \
				$([ "$(cat /sys/block/md0/md/rmw_level)" = 1 ]; echo $?)
			[ $v = 0 ] && echo 0 > /sys/block/md0/md/rmw_level
			off=$(cat /sys/block/md0/md/dev-$last/offset)
			printf '\100' | dd of=/dev/$last bs=1 count=1 conv=notrunc \
				seek=$((off * 512 + 22)) 2>/dev/null
			sync
			dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>/dev/null
			if check_array md0; then
				cnt=$(cat /sys/block/md0/md/mismatch_cnt)
				echo "  rmw_level=$(cat /sys/block/md0/md/rmw_level): mismatch_cnt=$cnt"
				if [ $v = default ]; then
					expect "$kn: default keeps the bad parity" \
						$([ "$cnt" -gt 0 ]; echo $?)
				else
					expect "$kn: rmw_level=0 rewrites the parity" \
						$([ "$cnt" -eq 0 ]; echo $?)
				fi
			else
				expect "$kn: check completes" 1
			fi
		else
			expect "$kn: create array" 1
		fi
		stop_all
		for i in 0 1 2 3 4 5; do dmsetup remove --noudevsync p$i; done
		wipe /dev/$K1 /dev/$K2 /dev/$K3
	done
	knob_done
}

# Byte-swap a 0.90 superblock in place, as a host of the other byte order
# would have written it: every 32-bit word reversed, and the events and
# cp_events halves (words 39-42) exchanged, as mdadm's
# super0_swap_endian() does.
swap_sb090() {	# dev
	off=$(( ($(cat /sys/block/$1/size) / 128 - 1) * 128 ))
	dd if=/dev/$1 of=$KT/sb bs=512 skip=$off count=8 2>/dev/null
	od -An -v -tx1 $KT/sb | awk '
	BEGIN { for (i = 0; i < 256; i++) h[sprintf("%02x", i)] = i }
	{ for (i = 1; i <= NF; i++) b[n++] = $i }
	END {
		for (w = 0; w < 1024; w++) {
			s = w
			if (w >= 39 && w <= 42) s = (w % 2) ? w + 1 : w - 1
			for (j = 3; j >= 0; j--) printf "\\%03o", h[b[s * 4 + j]]
		}
	}' > $KT/sb.esc
	printf "$(cat $KT/sb.esc)" > $KT/sb.swapped
	[ "$(wc -c < $KT/sb.swapped)" -eq 4096 ] ||
		{ echo "swap_sb090: $(wc -c < $KT/sb.swapped) bytes"; return 1; }
	dd if=$KT/sb.swapped of=/dev/$1 bs=512 seek=$off count=8 \
		oflag=direct conv=notrunc 2>/dev/null
	rm -f $KT/sb $KT/sb.esc $KT/sb.swapped
}

# DSM: writes 0.90 superblocks big-endian.  Upstream: host order, and
# mdadm --update=byteorder to bring an array over from the other order.
case_byteorder() {
	kn=sb090-byteorder
	echo "=== $kn"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=0.90 --assume-clean /dev/$K1 /dev/$K2 ||
		{ expect "$kn: create array" 1; knob_done; return; }
	dd if=/dev/urandom of=/dev/md0 bs=64k count=16 oflag=direct 2>/dev/null
	before=$(dd if=/dev/md0 bs=64k count=16 2>/dev/null | md5sum)
	stop_all
	swap_sb090 $K1 && swap_sb090 $K2
	echo 3 > /proc/sys/vm/drop_caches
	mdadm --assemble /dev/md0 /dev/$K1 /dev/$K2 >/dev/null 2>&1
	expect "$kn: a byte-swapped 0.90 superblock is not assembled" \
		$([ ! -e /sys/block/md0/md/array_state ] ||
		  [ "$(cat /sys/block/md0/md/array_state)" = inactive ]; echo $?)
	stop_all
	mdadm --assemble /dev/md0 --update=byteorder /dev/$K1 /dev/$K2 >/dev/null 2>&1
	sleep 1
	after=$(dd if=/dev/md0 bs=64k count=16 2>/dev/null | md5sum)
	expect "$kn: --update=byteorder assembles it with the data" \
		$([ "$before" = "$after" ]; echo $?)
	stop_all
	mdadm --assemble /dev/md0 /dev/$K1 /dev/$K2 >/dev/null 2>&1
	expect "$kn: --update=byteorder wrote it back in host order" \
		$([ "$(cat /sys/block/md0/md/array_state 2>/dev/null)" = clean ]; echo $?)
	knob_done
}

knob_cases() {
	dmesg -c >/dev/null
	case_resync_start
	case_dirty_degraded
	case_discard
	case_rmw_level
	case_byteorder
}

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

knob_cases

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
