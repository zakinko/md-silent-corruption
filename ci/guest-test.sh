#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.  The raid1 cases come
# first, then the raid5 lost-stripe cases at the end.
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

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes
run_case three-way-first-bad-repair 3f yes
run_case four-way-no-majority-repair 4 abc
badblock_case two-way-badblock-repair

# --- raid5: stripes lost to bad blocks
#
# An "error" segment over the same member sectors on two members stands
# in for two drives that cannot write that area.  The region is well
# past the data offset and before the end of the 64 MiB disks.
ERR_START=65536 ERR_LEN=4096

err_create() {	# name dev
	n=$(cat /sys/block/${2#/dev/}/size)
	e=$((ERR_START + ERR_LEN))
	printf '0 %s linear %s 0\n%s %s error\n%s %s linear %s %s\n' \
		$ERR_START $2 $ERR_START $ERR_LEN $e $((n - e)) $2 $e |
		dmsetup create --noudevsync $1
}

fill_array() {	# write every MiB of md0 separately, ignoring errors
	mib=$(( $(cat /sys/block/md0/size) / 2048 ))
	i=0
	while [ $i -lt $mib ]; do
		dd if=/dev/zero of=/dev/md0 bs=1M seek=$i count=1 oflag=direct 2>/dev/null
		i=$((i + 1))
	done
	sync
}

can_write() {	# 0 if a write to the start of md0 succeeds
	dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>/dev/null
}

can_read() {
	dd if=/dev/md0 of=/dev/null bs=4k count=1 iflag=direct 2>/dev/null
}

has_bb() {	# md member: 0 if the member has bad blocks recorded
	[ -n "$(cat /sys/block/$1/md/dev-$2/bad_blocks)" ]
}

raid5_done() {
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync e1 2>/dev/null
	dmsetup remove --noudevsync e2 2>/dev/null
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

raid5_two_members() {	# name knob
	name=$1 knob=$2
	echo "=== $name"
	err_create e1 /dev/vda
	err_create e2 /dev/vdb
	a=$(dm_node e1) b=$(dm_node e2)
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/$a /dev/$b /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo $knob > /sys/block/md0/md/lost_stripe_readonly
	fill_array
	lost=$(cat /sys/block/md0/md/stripe_lost)
	echo "stripe_lost=$lost degraded=$(cat /sys/block/md0/md/degraded)"
	for m in $a $b; do
		echo "  $m bad_blocks: $(head -2 /sys/block/md0/md/dev-$m/bad_blocks | tr '\n' ' ')"
	done
	expect "$name: both members have bad blocks" \
		$(has_bb md0 $a && has_bb md0 $b; echo $?)
	expect "$name: reads still work" $(can_read; echo $?)
	if [ $knob = 1 ]; then
		expect "$name: stripe_lost is set" $([ "$lost" = 1 ]; echo $?)
		expect "$name: writes are refused" $(can_write; [ $? != 0 ]; echo $?)
		expect "$name: log says why" \
			$(dmesg | grep -q "md/raid:md0: stripe at sector .* lost, refusing writes"; echo $?)
		echo 0 > /sys/block/md0/md/stripe_lost
		expect "$name: writes resume after clearing" $(can_write; echo $?)
	else
		expect "$name: stripe_lost stays clear" $([ "$lost" = 0 ]; echo $?)
		expect "$name: writes still accepted" $(can_write; echo $?)
		echo 1 > /sys/block/md0/md/stripe_lost
		expect "$name: writes refused when set by hand" $(can_write; [ $? != 0 ]; echo $?)
	fi
	raid5_done
}

# A member has a bad block and another member is being rebuilt onto
# the spare: the rebuild reaches a stripe it cannot reconstruct.  The
# bad block is recorded through sysfs, as mdadm does when assembling.
raid5_recovery() {	# name knob
	name=$1 knob=$2
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--spare-devices=1 --metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo "$ERR_START 512" > /sys/block/md0/md/dev-vda/bad_blocks
	expect "$name: first member has bad blocks" $(has_bb md0 vda; echo $?)
	echo $knob > /sys/block/md0/md/lost_stripe_readonly
	mdadm /dev/md0 --fail /dev/vdc
	n=0
	while [ "$(cat /sys/block/md0/md/sync_action)" = idle ]; do
		n=$((n + 1))
		[ $n -gt 20 ] && { echo "recovery did not start"; break; }
		sleep 1
	done
	n=0
	while :; do
		act=$(cat /sys/block/md0/md/sync_action)
		[ "$act" = recover ] || break
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for recovery"; break; }
		sleep 1
	done
	lost=$(cat /sys/block/md0/md/stripe_lost)
	st=$(cat /sys/block/md0/md/dev-vdd/state)
	echo "sync_action=$act stripe_lost=$lost vdd state=$st"
	if [ $knob = 1 ]; then
		expect "$name: stripe_lost is set" $([ "$lost" = 1 ]; echo $?)
		expect "$name: recovery is stopped" $([ "$act" != recover ]; echo $?)
		expect "$name: spare is not made active" \
			$(echo "$st" | grep -q in_sync; [ $? != 0 ]; echo $?)
		expect "$name: writes are refused" $(can_write; [ $? != 0 ]; echo $?)
	else
		expect "$name: stripe_lost stays clear" $([ "$lost" = 0 ]; echo $?)
		expect "$name: recovery completes" \
			$(echo "$st" | grep -q in_sync; echo $?)
		expect "$name: spare inherits the bad block" $(has_bb md0 vdd; echo $?)
	fi
	raid5_done
}

# negative controls first: with the switch off nothing changes
raid5_two_members raid5-knob-off-two-members 0
raid5_two_members raid5-knob-on-two-members 1
raid5_recovery raid5-knob-off-recovery 0
raid5_recovery raid5-knob-on-recovery 1

# --- what lifts stripe_lost (review of 2026-12-16)

write_err() {	# 0 if a write to md0 fails with an I/O error
	dd if=/dev/zero of=/dev/md0 bs=4k count=1 oflag=direct 2>&1 |
		grep -qE 'I/O error|Input/output error'
}

flush_ok() {	# an empty flush, as fsync of the block device sends
	dd if=/dev/zero of=/dev/md0 bs=4k count=0 conv=fsync 2>/dev/null
}

discard_ok() {
	blkdiscard -o 0 -l 1048576 /dev/md0 2>/dev/null
}

still_lost() {	# what: stripe_lost and refused writes survive <what>
	expect "$name: stripe_lost stays set after $1" \
		$([ "$(cat /sys/block/md0/md/stripe_lost)" = 1 ]; echo $?)
	expect "$name: writes stay refused after $1" $(write_err; echo $?)
}

# set by hand: writes fail with EIO, empty flushes pass, discards fail;
# nothing but writing 0 lifts it
raid5_lost_sticky() {
	name=raid5-lost-sticky
	echo "=== $name"
	echo Y > /sys/module/raid456/parameters/devices_handle_discard_safely 2>/dev/null
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=4 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo "discard_max_bytes=$(cat /sys/block/md0/queue/discard_max_bytes)"
	expect "$name: discard works before" $(discard_ok; echo $?)
	echo 1 > /sys/block/md0/md/stripe_lost
	grep '^md0' /proc/mdstat
	expect "$name: mdstat shows it" \
		$(grep -q '^md0 : active (data-lost) raid5' /proc/mdstat; echo $?)
	expect "$name: writes fail with EIO" $(write_err; echo $?)
	expect "$name: reads still work" $(can_read; echo $?)
	expect "$name: empty flush passes" $(flush_ok; echo $?)
	expect "$name: discard is refused" $(discard_ok; [ $? != 0 ]; echo $?)
	echo check > /sys/block/md0/md/sync_action 2>/dev/null
	rc=$?
	sleep 1
	expect "$name: check is refused" \
		$([ $rc != 0 ] && [ "$(cat /sys/block/md0/md/sync_action)" != check ]; echo $?)
	still_lost "check"
	echo idle > /sys/block/md0/md/sync_action
	still_lost "idle"
	mdadm --readonly /dev/md0
	mdadm --readwrite /dev/md0
	still_lost "readonly and readwrite"
	echo 0 > /sys/block/md0/md/stripe_lost
	expect "$name: writes resume after writing 0" $(can_write; echo $?)
	expect "$name: mdstat clears" \
		$(grep -q '(data-lost)' /proc/mdstat; [ $? != 0 ]; echo $?)
	expect "$name: check runs again" \
		$(echo check > /sys/block/md0/md/sync_action; echo $?)
	echo N > /sys/module/raid456/parameters/devices_handle_discard_safely 2>/dev/null
	raid5_done
}

# a recovery stopped at a lost stripe stays stopped through "idle",
# "check", a spare being added and readonly/readwrite, and goes on once
# stripe_lost is cleared
raid5_lost_recovery_sticky() {
	name=raid5-lost-recovery-sticky
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--spare-devices=1 --metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo "$ERR_START 512" > /sys/block/md0/md/dev-vda/bad_blocks
	echo 1 > /sys/block/md0/md/lost_stripe_readonly
	mdadm /dev/md0 --fail /dev/vdc
	n=0
	until [ "$(cat /sys/block/md0/md/stripe_lost)" = 1 ]; do
		n=$((n + 1))
		[ $n -gt 120 ] && { echo "TIMEOUT waiting for stripe_lost"; break; }
		sleep 1
	done
	sleep 2
	echo "after loss: sync_action=$(cat /sys/block/md0/md/sync_action) vdd=$(dev_state vdd)"
	not_rebuilt() {	# what
		sleep 3
		expect "$name: no recovery after $1" \
			$([ "$(cat /sys/block/md0/md/sync_action)" != recover ] &&
			  ! dev_state vdd | grep -q in_sync; echo $?)
		still_lost "$1"
	}
	echo idle > /sys/block/md0/md/sync_action
	not_rebuilt "idle"
	echo check > /sys/block/md0/md/sync_action 2>/dev/null
	not_rebuilt "check"
	echo frozen > /sys/block/md0/md/sync_action
	echo idle > /sys/block/md0/md/sync_action
	not_rebuilt "frozen then idle"
	mdadm /dev/md0 --remove /dev/vdc >/dev/null 2>&1
	mdadm /dev/md0 --add /dev/vdc >/dev/null 2>&1
	not_rebuilt "adding a spare"
	mdadm --readonly /dev/md0
	mdadm --readwrite /dev/md0
	not_rebuilt "readonly and readwrite"
	echo 0 > /sys/block/md0/md/lost_stripe_readonly
	echo 0 > /sys/block/md0/md/stripe_lost
	n=0
	until dev_state vdd | grep -q in_sync; do
		n=$((n + 1))
		[ $n -gt 120 ] && { echo "TIMEOUT waiting for recovery"; break; }
		sleep 1
	done
	expect "$name: recovery completes after writing 0" \
		$(dev_state vdd | grep -q in_sync; echo $?)
	raid5_done
}

# set by hand before anything is lost: a recovery does not start at all
raid5_lost_preset() {
	name=raid5-lost-preset
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--spare-devices=1 --metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb /dev/vdc /dev/vdd || {
		expect "$name: create array" 1; raid5_done; return; }
	echo 1 > /sys/block/md0/md/lost_stripe_readonly
	echo 1 > /sys/block/md0/md/stripe_lost
	mdadm /dev/md0 --fail /dev/vdc
	sleep 5
	echo "sync_action=$(cat /sys/block/md0/md/sync_action) vdd=$(dev_state vdd)"
	expect "$name: no recovery onto the spare" \
		$(dev_state vdd | grep -q in_sync; [ $? != 0 ]; echo $?)
	expect "$name: stripe_lost stays set" \
		$([ "$(cat /sys/block/md0/md/stripe_lost)" = 1 ]; echo $?)
	raid5_done
}

dev_state() {	# member
	cat /sys/block/md0/md/dev-$1/state 2>/dev/null
}

raid5_lost_sticky
raid5_lost_recovery_sticky
raid5_lost_preset

# --- mdadm --monitor: POLICY badblocks=
#
# Bad blocks are recorded through sysfs, as mdadm itself does when it
# assembles an array whose superblock lists them.  Events go to
# /run/events through /ev.sh.

mon_start() {	# policy-line (may be empty)
	printf '%s\n' "$1" > /etc/mdadm.conf
	rm -f /run/events
	touch /run/events
	mdadm --monitor --config=/etc/mdadm.conf --program=/ev.sh \
		--delay=1 /dev/md0 >/run/monitor.log 2>&1 3<&- &
	monpid=$!
	sleep 2
}

mon_stop() {
	sleep 3
	kill $monpid 2>/dev/null
	wait $monpid 2>/dev/null
	echo "--- monitor events"
	cat /run/events
	echo "--- monitor log"
	cat /run/monitor.log
}

has_event() {	# event member: 0 if Monitor raised it
	grep -q "^$1 /dev/md0 /dev/$2\$" /run/events
}

dev_state() {	# member
	cat /sys/block/md0/md/dev-$1/state 2>/dev/null
}

set_bb() {	# member sector
	echo "$2 8" > /sys/block/md0/md/dev-$1/bad_blocks
}

mon_create() {	# raid-devices spares devices...
	nr=$1 ns=$2; shift 2
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=$nr \
		--spare-devices=$ns --metadata=1.2 --bitmap=none --assume-clean "$@"
}

mon_done() {
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync e1 2>/dev/null
	dmsetup remove --noudevsync e2 2>/dev/null
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# no policy: the member is reported, and left alone
mon_report() {
	name=mon-bb-report
	echo "=== $name"
	mon_create 3 1 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	mon_start ""
	set_bb vda $ERR_START
	mon_stop
	expect "$name: BadBlocks is raised for the member" $(has_event BadBlocks vda; echo $?)
	expect "$name: without a policy the member is left alone" \
		$(dev_state vda | grep -qE 'faulty|want_replacement'; [ $? != 0 ]; echo $?)
	expect "$name: without a policy nothing else is raised" \
		$(grep -qE '^BadBlocks(Replace|Fail|StopWrites) ' /run/events; [ $? != 0 ]; echo $?)
	mon_done
}

# a spare: the member is replaced, not failed
mon_replace() {
	name=mon-bb-replace
	echo "=== $name"
	mon_create 3 1 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	mon_start "POLICY badblocks=replace"
	set_bb vda $ERR_START
	mon_stop
	echo "vda: $(dev_state vda)  vdd slot: $(cat /sys/block/md0/md/dev-vdd/slot)"
	expect "$name: BadBlocksReplace is raised" $(has_event BadBlocksReplace vda; echo $?)
	expect "$name: the spare takes the member's place" \
		$([ "$(cat /sys/block/md0/md/dev-vdd/slot)" != none ]; echo $?)
	expect "$name: the member is not failed outright" \
		$(has_event BadBlocksFail vda; [ $? != 0 ]; echo $?)
	mon_done
}

# no spare: the blocks are written back from the other members, the
# record is cleared, and the member is kept
mon_fail() {
	name=mon-bb-rewrite
	echo "=== $name"
	mon_create 3 0 /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	mon_start "POLICY badblocks=replace"
	dmesg -n 8
	set_bb vda $ERR_START
	for i in 1 2 3 4 5 6 7 8; do
		echo "t=$i action=$(cat /sys/block/md0/md/sync_action) completed=$(cat /sys/block/md0/md/sync_completed) min=$(cat /sys/block/md0/md/sync_min) mismatch=$(cat /sys/block/md0/md/mismatch_cnt) bb=$(cat /sys/block/md0/md/dev-vda/bad_blocks | tr '\n' ' ') vda=$(dev_state vda)"
		sleep 1
	done
	dmesg -n 4
	mon_stop
	echo "vda: $(dev_state vda) bad_blocks: $(cat /sys/block/md0/md/dev-vda/bad_blocks | tr '\n' ' ')"
	echo "sync_min=$(cat /sys/block/md0/md/sync_min) sync_action=$(cat /sys/block/md0/md/sync_action)"
	expect "$name: BadBlocksRepaired is raised" $(has_event BadBlocksRepaired vda; echo $?)
	expect "$name: the record is cleared" $(has_bb md0 vda; [ $? != 0 ]; echo $?)
	expect "$name: the member is kept" $(dev_state vda | grep -q in_sync; echo $?)
	expect "$name: sync_min is put back" \
		$([ "$(cat /sys/block/md0/md/sync_min)" = 0 ]; echo $?)
	mon_done
}

# a member that has failed writes: md does not write back to it, and
# asks for its replacement itself (want_replacement); Monitor leaves it
# to that, and neither writes back nor fails it
mon_rewrite_fails() {
	name=mon-bb-rewrite-fails
	echo "=== $name"
	err_create e1 /dev/vda
	a=$(dm_node e1)
	mon_create 3 0 /dev/$a /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	fill_array
	expect "$name: the member has bad blocks" $(has_bb md0 $a; echo $?)
	echo "bad_blocks: $(head -3 /sys/block/md0/md/dev-$a/bad_blocks | tr '\n' ' ') state=$(dev_state $a) offset=$(cat /sys/block/md0/md/dev-$a/offset)"
	mon_start "POLICY badblocks=replace"
	for i in 1 2 3 4 5 6 7 8; do
		echo "t=$i action=$(cat /sys/block/md0/md/sync_action) completed=$(cat /sys/block/md0/md/sync_completed) min=$(cat /sys/block/md0/md/sync_min) $a=$(dev_state $a)"
		sleep 1
	done
	mon_stop
	expect "$name: BadBlocksRepaired is not raised" \
		$(has_event BadBlocksRepaired $a; [ $? != 0 ]; echo $?)
	expect "$name: it is not failed" $(has_event BadBlocksFail $a; [ $? != 0 ]; echo $?)
	expect "$name: md asked for its replacement" \
		$(dev_state $a | grep -q want_replacement; echo $?)
	mon_done
}

# two members with bad blocks over the same stripe, no spare: the
# blocks cannot be rebuilt to be written back, so writes stop; the
# kernel's own switch is off, so this is Monitor's doing
mon_stop_writes() {	# name policy
	name=$1
	echo "=== $name"
	mon_create 4 0 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	set_bb vda $ERR_START
	set_bb vdb $ERR_START
	mon_start "$2"
	sleep 6
	mon_stop
	lost=$(cat /sys/block/md0/md/stripe_lost)
	echo "stripe_lost=$lost degraded=$(cat /sys/block/md0/md/degraded)"
	if [ -n "$2" ]; then
		expect "$name: BadBlocksStopWrites is raised once" \
			$([ "$(grep -c '^BadBlocksStopWrites /dev/md0' /run/events)" = 1 ]; echo $?)
		expect "$name: writes are refused" $(can_write; [ $? != 0 ]; echo $?)
		expect "$name: no member is failed" \
			$([ "$(cat /sys/block/md0/md/degraded)" = 0 ]; echo $?)
	else
		expect "$name: without a policy writes go on" $(can_write; echo $?)
		expect "$name: without a policy nothing is failed" \
			$([ "$(cat /sys/block/md0/md/degraded)" = 0 ]; echo $?)
	fi
	mon_done
}

# a member gains bad blocks during a rebuild, behind the point the
# rebuild has reached: nothing is done until it ends, then the member is
# replaced onto the spare that is left
mon_after_rebuild() {
	name=mon-bb-after-rebuild
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--spare-devices=1 --metadata=1.2 --bitmap=none \
		/dev/vda /dev/vdb missing /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	echo 2000 > /sys/block/md0/md/sync_speed_max
	mon_start "POLICY badblocks=replace"
	sleep 2
	set_bb vda $((4096 + 512))
	mdadm -v /dev/md0 --add /dev/vdc
	echo "after add: vda $(dev_state vda), vdc slot $(cat /sys/block/md0/md/dev-vdc/slot 2>&1)"
	echo system > /sys/block/md0/md/sync_speed_max
	n=0
	until [ "$(cat /sys/block/md0/md/sync_action)" = idle ] &&
	      [ "$(cat /sys/block/md0/md/degraded)" = 0 ]; do
		n=$((n + 1))
		[ $n -gt 120 ] && { echo "TIMEOUT"; break; }
		sleep 1
	done
	mon_stop
	echo "vda: $(dev_state vda)"
	expect "$name: BadBlocks is raised during the rebuild" $(has_event BadBlocks vda; echo $?)
	expect "$name: BadBlocksReplace is raised after it" $(has_event BadBlocksReplace vda; echo $?)
	expect "$name: the member is not failed" \
		$(has_event BadBlocksFail vda; [ $? != 0 ]; echo $?)
	mon_done
}

# a member gains bad blocks during a rebuild that uses up the only
# spare: once the rebuild ends the blocks are written back
mon_after_rebuild_no_spare() {
	name=mon-bb-after-rebuild-no-spare
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--spare-devices=1 --metadata=1.2 --bitmap=none \
		/dev/vda /dev/vdb missing /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	echo 2000 > /sys/block/md0/md/sync_speed_max
	mon_start "POLICY badblocks=replace"
	sleep 2
	set_bb vda $((4096 + 512))
	echo "during: vda $(dev_state vda), sync_action $(cat /sys/block/md0/md/sync_action)"
	echo system > /sys/block/md0/md/sync_speed_max
	n=0
	until [ "$(cat /sys/block/md0/md/sync_action)" = idle ] &&
	      [ "$(cat /sys/block/md0/md/degraded)" = 0 ]; do
		n=$((n + 1))
		[ $n -gt 120 ] && { echo "TIMEOUT"; break; }
		sleep 1
	done
	sleep 3
	mon_stop
	echo "vda: $(dev_state vda)"
	expect "$name: BadBlocks is raised during the rebuild" $(has_event BadBlocks vda; echo $?)
	expect "$name: BadBlocksRepaired is raised after it" $(has_event BadBlocksRepaired vda; echo $?)
	expect "$name: the member is kept" $(dev_state vda | grep -q in_sync; echo $?)
	mon_done
}

# a degraded array, no spare: one member with bad blocks is already past
# the redundancy, so writes stop
mon_degraded_stop_writes() {
	name=mon-bb-degraded-stop-writes
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--metadata=1.2 --bitmap=none --assume-clean \
		/dev/vda /dev/vdb missing ||
		{ expect "$name: create array" 1; mon_done; return; }
	set_bb vda $ERR_START
	mon_start "POLICY badblocks=replace"
	mon_stop
	echo "stripe_lost=$(cat /sys/block/md0/md/stripe_lost) vda: $(dev_state vda)"
	expect "$name: BadBlocksStopWrites is raised" \
		$(grep -q '^BadBlocksStopWrites /dev/md0' /run/events; echo $?)
	expect "$name: the member is kept" $(dev_state vda | grep -q faulty; [ $? != 0 ]; echo $?)
	mon_done
}

mon_report
mon_replace
mon_fail
mon_rewrite_fails
# negative control first: no policy, nothing happens
mon_stop_writes mon-off-stop-writes ""
mon_stop_writes mon-bb-stop-writes "POLICY badblocks=replace"
mon_after_rebuild
mon_after_rebuild_no_spare
mon_degraded_stop_writes

# --- review of 2026-12-16

# more ranges than fit in a 64-byte buffer
mon_many_ranges() {
	name=mon-bb-many-ranges
	echo "=== $name"
	mon_create 3 0 /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	for i in 0 1 2 3 4 5 6 7; do
		set_bb vda $((ERR_START + i * 64))
	done
	echo "vda bad_blocks: $(wc -c < /sys/block/md0/md/dev-vda/bad_blocks) bytes"
	mon_start "POLICY badblocks=replace"
	sleep 6
	mon_stop
	expect "$name: BadBlocks is raised" $(has_event BadBlocks vda; echo $?)
	expect "$name: every range is written back" \
		$(has_event BadBlocksRepaired vda && ! has_bb md0 vda; echo $?)
	mon_done
}

# a journal device is not a spare: with no spare the blocks are written
# back, and no replacement that never comes is asked for
mon_journal() {
	name=mon-bb-journal
	echo "=== $name"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--metadata=1.2 --assume-clean --write-journal /dev/vdd \
		/dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	echo "vdd: $(dev_state vdd)"
	mon_start "POLICY badblocks=replace"
	set_bb vda $ERR_START
	sleep 6
	mon_stop
	echo "vda: $(dev_state vda)"
	expect "$name: BadBlocksRepaired is raised" $(has_event BadBlocksRepaired vda; echo $?)
	expect "$name: no replacement is asked for" \
		$(has_event BadBlocksReplace vda; [ $? != 0 ]; echo $?)
	expect "$name: the journal is left alone" \
		$(dev_state vdd | grep -q journal; echo $?)
	mon_done
}

# MAILADDR alone hears about bad blocks
mon_mail() {
	name=mon-bb-mail
	echo "=== $name"
	mon_create 3 1 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	rm -f /run/mail
	printf 'MAILADDR root@localhost\nPOLICY badblocks=replace\n' > /etc/mdadm.conf
	mdadm --monitor --config=/etc/mdadm.conf --delay=1 /dev/md0 \
		>/run/monitor.log 2>&1 &
	monpid=$!
	sleep 2
	set_bb vda $ERR_START
	sleep 4
	kill $monpid 2>/dev/null
	wait $monpid 2>/dev/null
	echo "--- mail subjects"
	grep '^Subject:' /run/mail 2>/dev/null
	expect "$name: BadBlocks is mailed" \
		$(grep -q '^Subject: BadBlocks event' /run/mail; echo $?)
	expect "$name: BadBlocksReplace is mailed" \
		$(grep -q '^Subject: BadBlocksReplace event' /run/mail; echo $?)
	mon_done
}

# writes stopped for want of a spare, after write-back could not clear
# two members bad over the same stripe; a spare added afterwards takes one,
# and the other is not failed meanwhile
mon_spare_later() {
	name=mon-bb-spare-later
	echo "=== $name"
	a=vda b=vdb
	mon_create 3 0 /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	set_bb vda $ERR_START
	set_bb vdb $ERR_START
	mon_start "POLICY badblocks=replace"
	sleep 6
	expect "$name: writes were stopped first" \
		$(grep -q '^BadBlocksStopWrites /dev/md0' /run/events; echo $?)
	mdadm /dev/md0 --add /dev/vdd >/dev/null
	sleep 3
	echo "$a: $(dev_state $a) $b: $(dev_state $b) vdd: $(dev_state vdd)"
	expect "$name: the added spare replaces a member" \
		$(grep -qE "^BadBlocksReplace /dev/md0 /dev/($a|$b)\$" /run/events; echo $?)
	expect "$name: the other member is not failed meanwhile" \
		$(grep -q '^BadBlocksFail ' /run/events; [ $? != 0 ]; echo $?)
	mon_stop
	mon_done
}

# bad blocks appear while sync_action is frozen: nothing is done until
# it reads idle, and then the spare is used
mon_frozen() {
	name=mon-bb-frozen
	echo "=== $name"
	mon_create 3 1 /dev/vda /dev/vdb /dev/vdc /dev/vdd ||
		{ expect "$name: create array" 1; mon_done; return; }
	echo frozen > /sys/block/md0/md/sync_action
	mon_start "POLICY badblocks=replace"
	set_bb vda $ERR_START
	sleep 3
	expect "$name: nothing is done while frozen" \
		$(grep -qE '^BadBlocks(Replace|Fail) ' /run/events; [ $? != 0 ]; echo $?)
	echo idle > /sys/block/md0/md/sync_action
	mon_stop
	expect "$name: the member is replaced once idle" \
		$(has_event BadBlocksReplace vda; echo $?)
	mon_done
}

# a kernel without stripe_lost: STOP_ARRAY_RO fails while the array is
# open; that is reported once and retried until it works
mon_stop_busy() {
	name=mon-bb-stop-busy
	echo "=== $name"
	mon_create 3 0 /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create array" 1; mon_done; return; }
	if [ -e /sys/block/md0/md/stripe_lost ]; then
		echo "SKIP: $name: the kernel has stripe_lost"; mon_done; return
	fi
	set_bb vda $ERR_START
	set_bb vdb $ERR_START
	exec 3</dev/md0
	mon_start "POLICY badblocks=replace"
	sleep 6
	echo "while open: $(cat /sys/block/md0/md/array_state)"
	expect "$name: the failure is raised once" \
		$([ "$(grep -c '^BadBlocksCannotStopWrites /dev/md0' /run/events)" = 1 ]; echo $?)
	exec 3<&-
	mon_stop
	echo "after close: $(cat /sys/block/md0/md/array_state)"
	expect "$name: writes are stopped once closed" \
		$(grep -q '^BadBlocksStopWrites /dev/md0' /run/events; echo $?)
	expect "$name: the array is read-only" \
		$(grep -q readonly /sys/block/md0/md/array_state; echo $?)
	mon_done
}

mon_many_ranges
mon_journal
mon_mail
mon_spare_later
mon_frozen
mon_stop_busy

# --- why mdadm --add was refused on a degraded raid5 (2026-12-13)
add_diag() {	# name use-error-target
	name=$1
	echo "=== $name"
	if [ $2 = yes ]; then
		err_create e1 /dev/vda; m=/dev/$(dm_node e1)
	else
		m=/dev/vda
	fi
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--metadata=1.2 --bitmap=none --assume-clean $m /dev/vdb /dev/vdc
	[ $2 = yes ] && fill_array
	mdadm /dev/md0 --fail /dev/vdc
	sleep 1
	mdadm /dev/md0 --remove /dev/vdc
	dmesg -n 8
	dmesg -c >/dev/null
	if [ -x /sbin/strace ]; then
		strace -f -e trace=ioctl,openat,write -o /run/add.strace \
			mdadm -v /dev/md0 --add /dev/vdd; rc=$?
		grep -E 'ioctl\(.*(ADD_NEW_DISK|0x921|SET_ARRAY|GET_DISK)|E[A-Z]+ \(' /run/add.strace | tail -15
	else
		mdadm -v /dev/md0 --add /dev/vdd; rc=$?
	fi
	echo "add rc=$rc"
	mdadm --examine /dev/vdd 2>&1 | grep -E 'Data Offset|Super Offset|Avail Dev|Used Dev|Bad Block|Device Role|Events'
	echo "--- array member offsets"
	for x in /sys/block/md0/md/dev-*; do echo "  ${x##*/} offset=$(cat $x/offset) size=$(cat $x/size)"; done
	echo "--- dmesg"
	dmesg -c
	dmesg -n 4
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync e1 2>/dev/null
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
}
add_diag add-diag-plain no
add_diag add-diag-error-member yes
# the refusal was seen with the distribution's mdadm; try that one too
if [ -x /sbin/mdadm-distro ]; then
	mdadm --version 2>&1; mdadm-distro --version 2>&1
	mkdir -p /run/distro
	ln -sf /sbin/mdadm-distro /run/distro/mdadm
	PATH=/run/distro:$PATH add_diag add-diag-distro-plain no
	PATH=/run/distro:$PATH add_diag add-diag-distro-error-member yes
fi

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
