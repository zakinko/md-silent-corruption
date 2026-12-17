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

dmesg -c >/dev/null
# negative control first: a clean array must report nothing
run_case four-way-clean 4 no
run_case four-way-one-bad 4 yes
run_case two-way-one-bad 2 yes
run_case four-way-first-bad-repair 4f yes

# ---- events: what userspace can wait on
#
# Checks named "events:" need the event patches; "events-control:" ones are
# negative controls that must hold with or without them.

arm() {	# file timeout out: start sysfs-wait in the background
	: > "$3"
	sysfs-wait "$1" "$2" > "$3" &
	waitpid=$!
	n=0
	until grep -q ARMED "$3"; do
		n=$((n + 1)); [ $n -gt 50 ] && break
		sleep 0.1
	done
}

fired() {	# out: 0 if the event arrived
	wait $waitpid
	cat "$1" | sed 's/^/    sysfs-wait: /'
	grep -q '^EVENT' "$1"
}

ev=/run/ev.out

events_read_error() {
	echo "=== events: corrected read error"
	dmsetup create --noudevsync dust --table "0 $SECTORS dust /dev/vdb 0 512"
	dust=$(dm_node dust)
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/$dust || {
		expect "events: create read-error array" 1; return; }
	# keep reads away from vda so that they reach the dust device
	echo writemostly > /sys/block/md0/md/dev-vda/state
	dd if=/dev/zero of=/dev/md0 bs=64k count=64 oflag=direct 2>/dev/null
	off=$(cat /sys/block/md0/md/dev-$dust/offset)
	bad=$((off + 1024))

	mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null
	echo blk > /sys/kernel/tracing/current_tracer
	echo 1 > /sys/block/md0/trace/enable

	# control: a clean read raises nothing
	arm /sys/block/md0/md/dev-$dust/errors 3 $ev
	dd if=/dev/md0 of=/dev/null bs=4k count=1 skip=64 iflag=direct 2>/dev/null
	fired $ev; rc=$?
	expect "events-control: clean read raises no errors event" $([ $rc -ne 0 ]; echo $?)

	dmsetup message --noudevsync dust 0 addbadblock $bad
	dmsetup message --noudevsync dust 0 enable
	arm /sys/block/md0/md/dev-$dust/errors 10 $ev
	dd if=/dev/md0 of=/dev/null bs=4k count=1 skip=128 iflag=direct 2>/dev/null
	fired $ev; rc=$?
	expect "events: errors is notified when a read error is corrected" $rc
	errs=$(cat /sys/block/md0/md/dev-$dust/errors)
	echo "  errors=$errs, bad sector $bad on $dust"
	expect "events-control: errors counts the correction" \
		$([ "$errs" -gt 0 ]; echo $?)
	expect "events-control: log reports the correction" \
		$(dmesg | grep -q "md/raid1:md0: read error corrected"; echo $?)
	echo 0 > /sys/block/md0/trace/enable
	grep 'read error corrected' /sys/kernel/tracing/trace | sed 's/^/  trace: /'
	expect "events: block trace names the device and sector" \
		$(grep -q "md read error corrected $dust $bad+" \
			/sys/kernel/tracing/trace; echo $?)
	echo nop > /sys/kernel/tracing/current_tracer
	expect "events-control: the member stays in the array" \
		$(grep -qv faulty /sys/block/md0/md/dev-$dust/state; echo $?)

	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dust
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

events_bad_block() {
	echo "=== events: new bad block, native metadata"
	dmsetup create --noudevsync werr --table "0 $SECTORS linear /dev/vdb 0"
	werr=$(dm_node werr)
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/$werr || {
		expect "events: create bad-block array" 1; return; }
	off=$(cat /sys/block/md0/md/dev-$werr/offset)
	a=$((off + 2048))
	printf '0 %d linear /dev/vdb 0\n%d 64 error\n%d %d linear /dev/vdb %d\n' \
		$a $a $((a + 64)) $((SECTORS - a - 64)) $((a + 64)) |
		dmsetup reload --noudevsync werr && dmsetup resume --noudevsync werr

	# control: a write that succeeds raises nothing
	arm /sys/block/md0/md/dev-$werr/bad_blocks 3 $ev
	dd if=/dev/zero of=/dev/md0 bs=4k count=1 seek=64 oflag=direct 2>/dev/null
	fired $ev; rc=$?
	expect "events-control: good write raises no bad_blocks event" $([ $rc -ne 0 ]; echo $?)

	arm /sys/block/md0/md/dev-$werr/bad_blocks 10 $ev
	dd if=/dev/zero of=/dev/md0 bs=4k count=1 seek=256 oflag=direct 2>/dev/null
	fired $ev; rc=$?
	expect "events: bad_blocks is notified when a bad block is recorded" $rc
	echo "  bad_blocks: $(cat /sys/block/md0/md/dev-$werr/bad_blocks | tr '\n' ' ')"
	expect "events-control: the bad block is listed" \
		$([ -n "$(cat /sys/block/md0/md/dev-$werr/bad_blocks)" ]; echo $?)

	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync werr
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

result() {	# md
	cat /sys/block/$1/md/last_sync_result 2>/dev/null || echo "(no last_sync_result)"
}

wait_recover() {	# md member: until member is in sync and nothing runs
	n=0
	while :; do
		n=$((n + 1)); [ $n -gt 120 ] && { echo "TIMEOUT waiting for recover"; return 1; }
		sleep 1
		[ "$(cat /sys/block/$1/md/sync_action)" = idle ] || continue
		st=$(cat /sys/block/$1/md/dev-$2/state)
		case $st in *replacement*) continue ;; *in_sync*) return 0 ;; esac
	done
}

events_sync_result() {
	echo "=== events: how the last sync ended"
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/vda /dev/vdb || {
		expect "events: create sync array" 1; return; }
	md=/sys/block/md0/md
	echo "  before any sync: $(result md0)"

	# a check that runs to the end
	check_array md0 check
	r=$(result md0); echo "  check: $r"
	expect "events: a finished check reports completed" \
		$([ "$r" = completed ]; echo $?)

	# a check frozen half way
	echo 1 > $md/sync_speed_min
	echo 1000 > $md/sync_speed_max
	echo check > $md/sync_action
	sleep 2
	echo frozen > $md/sync_action
	n=0
	while grep -q running $md/last_sync_result 2>/dev/null || [ "$(cat $md/sync_completed)" != none ]; do
		n=$((n + 1)); [ $n -gt 30 ] && break
		sleep 1
	done
	r=$(result md0); echo "  frozen check: $r, last_sync_action=$(cat $md/last_sync_action)"
	expect "events: a frozen check reports interrupted" \
		$([ "$r" = interrupted ]; echo $?)
	echo idle > $md/sync_action
	echo system > $md/sync_speed_min
	echo system > $md/sync_speed_max

	# replacement of vdb by vdc
	mdadm /dev/md0 --add /dev/vdc >/dev/null
	echo want_replacement > $md/dev-vdb/state
	wait_recover md0 vdc
	r=$(result md0); echo "  want_replacement: $r, last_sync_action=$(cat $md/last_sync_action)"
	expect "events-control: replacement is reported as recover" \
		$([ "$(cat $md/last_sync_action)" = recover ]; echo $?)
	expect "events: replacement reports completed,replacement" \
		$([ "$r" = completed,replacement ]; echo $?)

	# rebuild onto a spare after a failure: not a replacement
	sleep 2
	mdadm /dev/md0 --fail /dev/vdc >/dev/null 2>&1
	sleep 1
	mdadm /dev/md0 --remove /dev/vdc >/dev/null 2>&1
	mdadm /dev/md0 --add /dev/vdd >/dev/null
	wait_recover md0 vdd
	r=$(result md0); echo "  rebuild onto spare: $r"
	expect "events: rebuild onto a spare reports completed alone" \
		$([ "$r" = completed ]; echo $?)
	echo "  members: $(cat $md/dev-*/state | tr '\n' ' ')"

	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd
	dmesg -c >/dev/null
}

# An array made through new_array as md_NAME outlives a stop: its
# hold_active is UNTIL_STOP, which md_clean() keeps under
# legacy_async_del_gendisk, so the next array on md_ev is built in the
# same struct mddev.  mdadm will not name such a device, so the array is
# put together through sysfs, without metadata.
ev_build() {
	md=/sys/block/md_ev/md
	ev_set none metadata_version && ev_set raid1 level &&
	ev_set 2 raid_disks || return 1
	for d in vda vdb; do ev_set "$(cat /sys/block/$d/dev)" new_dev || return 1; done
	ev_set 0 dev-vda/slot && ev_set 1 dev-vdb/slot &&
	ev_set 16384 component_size && ev_set none resync_start &&
	ev_set active array_state || return 1
	case $(cat $md/array_state) in
	clean|active) ;;
	*) echo "  md_ev is $(cat $md/array_state)"; dmesg | tail -5; return 1 ;;
	esac
}

ev_set() {	# value attribute
	echo "$1" > $md/$2 ||
		{ echo "  writing $1 to $2 failed"; dmesg | tail -3; return 1; }
}

events_sync_result_reset() {
	echo "=== events: last_sync_result after the array is stopped"
	echo md_ev > /sys/module/md_mod/parameters/new_array
	ev_build || { expect "events: build md_ev" 1; return; }
	echo "  built: $(cat $md/array_state) $(cat $md/dev-*/state | tr '\n' ' ')"
	check_array md_ev check
	r=$(result md_ev); echo "  after check: $r"
	expect "events: check on md_ev reports completed" \
		$([ "$r" = completed ]; echo $?)
	# inactive first: clear alone leaves the sync_action group in place,
	# and creating it again on the next run then removes all its files
	echo inactive > $md/array_state
	echo clear > $md/array_state
	expect "events-control: md_ev outlives the stop" \
		$([ -d /sys/block/md_ev/md ]; echo $?)
	ev_build || { expect "events: rebuild md_ev" 1; return; }
	r=$(result md_ev); echo "  rebuilt: $r"
	expect "events-control: the rebuilt array has sync_action" \
		$([ -f $md/sync_action ]; echo $?)
	expect "events: a rebuilt array reports none" \
		$([ "$r" = none ]; echo $?)
	echo inactive > $md/array_state
	echo clear > $md/array_state
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

# A check that meets a block no member can read cannot finish: raid1
# stops the sync there, and what was in that block is lost.
events_sync_result_lost() {
	echo "=== events: a check that finds a block no member can read"
	dmsetup create --noudevsync dusta --table "0 $SECTORS dust /dev/vda 0 512" &&
	dmsetup create --noudevsync dustb --table "0 $SECTORS dust /dev/vdb 0 512" || {
		expect "events: create dust devices" 1; return; }
	da=$(dm_node dusta) db=$(dm_node dustb)
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/$da /dev/$db || {
		expect "events: create lost-data array" 1
		dmsetup remove --noudevsync dusta; dmsetup remove --noudevsync dustb
		return; }
	off=$(cat /sys/block/md0/md/dev-$da/offset)
	for d in dusta dustb; do
		dmsetup message --noudevsync $d 0 addbadblock $((off + 1024))
		dmsetup message --noudevsync $d 0 enable
	done
	check_array md0 check
	r=$(result md0); echo "  check over an unreadable block: $r"
	expect "events-control: the log says the check was interrupted" \
		$(dmesg | grep -q "md: md0: check interrupted"; echo $?)
	expect "events: a check that loses a block reports interrupted" \
		$([ "$r" = interrupted ]; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	dmsetup remove --noudevsync dusta
	dmsetup remove --noudevsync dustb
	wipe /dev/vda /dev/vdb
	dmesg -c >/dev/null
}

events_read_error
events_bad_block
events_sync_result
events_sync_result_lost
events_sync_result_reset

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
