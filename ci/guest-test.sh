#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Four virtio disks,
# /dev/vda../dev/vdd, each starting out zeroed.
#
# timeout-mark: a member whose requests time out is failed and its state
# reads "faulty,timeout"; a member failed by a plain I/O error reads
# "faulty" alone.  The members are memory-backed null_blk devices: its
# timeout_inject holds a request back until the block layer times it out
# and completes it with BLK_STS_TIMEOUT, and its badblocks list fails
# requests with BLK_STS_IOERR.

fails=0
CFS=/sys/kernel/config/nullb

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

check_array() {	# md
	echo check > /sys/block/$1/md/sync_action
	sleep 1
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 300 ] && { echo "TIMEOUT waiting for check on $1"; return 1; }
		sleep 1
	done
	[ "$(cat /sys/block/$1/md/last_sync_action)" = check ] ||
		{ echo "check did not run on $1"; return 1; }
}

nb_create() {	# name
	mkdir $CFS/$1 || return 1
	echo 64 > $CFS/$1/size
	echo 1 > $CFS/$1/memory_backed
	echo 4096 > $CFS/$1/blocksize
	echo 1 > $CFS/$1/power
	echo 1000 > /sys/block/$1/queue/io_timeout
}

nb_remove() {	# name...
	for d in "$@"; do
		echo 0 > $CFS/$d/power
		rmdir $CFS/$d
	done
}

state_of() {	# md member
	cat /sys/block/$1/md/dev-$2/state 2>/dev/null
}

# fail one member of a raid$1 array with a timeout or an I/O error
fail_case() {	# level ndisks how(timeout|ioerr)
	level=$1 n=$2 how=$3
	name="raid$level-$how"
	echo "=== $name"
	members= members_nb=
	i=0
	while [ $i -lt $n ]; do
		nb_create nt$i || { expect "$name: null_blk nt$i" 1; return; }
		members="$members /dev/nt$i"
		members_nb="$members_nb nt$i"
		i=$((i + 1))
	done
	chunk=
	[ $level = 1 ] || chunk=--chunk=64
	mdadm --create /dev/md0 --run --quiet --level=$level --raid-devices=$n \
		$chunk --metadata=1.2 --bitmap=none --assume-clean $members &&
	mdadm --stop /dev/md0 >/dev/null 2>&1 &&
	# without a bad block list a failed write fails the member at once,
	# instead of being retried and recorded as bad blocks
	mdadm --assemble /dev/md0 --run --quiet --update=no-bbl $members || {
		expect "$name: create array" 1; nb_remove $members_nb; return; }

	if [ $how = timeout ]; then
		echo 1 > $CFS/nt1/timeout_inject/interval
		echo 1 > $CFS/nt1/timeout_inject/times
		echo 100 > $CFS/nt1/timeout_inject/probability
	else
		echo "+0-131071" > $CFS/nt1/badblocks
	fi
	# a full stripe from the start of every member, nt1 included
	dd if=/dev/urandom of=/dev/md0 bs=1M count=1 oflag=direct 2>/dev/null
	sync
	t=0
	while ! state_of md0 nt1 | grep -q faulty; do
		t=$((t + 1))
		[ $t -gt 30 ] && break
		sleep 1
	done
	st=$(state_of md0 nt1)
	echo "  nt1 state: $st"
	expect "$name-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	if [ $how = timeout ]; then
		expect "timeout-mark: $name: state says timeout" \
			$(echo "$st" | grep -qw timeout; echo $?)
	else
		expect "$name: state does not say timeout" \
			$(echo "$st" | grep -qw timeout; [ $? -ne 0 ]; echo $?)
	fi
	other=$(state_of md0 nt0)
	expect "$name: the other member is not marked" \
		$(echo "$other" | grep -qwE 'faulty|timeout'; [ $? -ne 0 ]; echo $?)

	mdadm --stop /dev/md0 >/dev/null 2>&1
	nb_remove $members_nb
	dmesg -c >/dev/null
}

# The same mark on real drivers.  A scsi_debug disk told to answer
# nothing: the SCSI error handler gives up on the command with
# DID_TIME_OUT.  An NVMe disk (QEMU's) whose fault injection completes
# commands with Command Abort Requested, the status a command aborted by
# the timeout handler comes back with; a Write Fault is the control.
sd_disk() {
	for d in /sys/block/sd*; do
		grep -q scsi_debug $d/device/model 2>/dev/null && { echo ${d##*/}; return; }
	done
}

real_case() {	# name dev arm-command
	name=$1 dev=$2
	echo "=== $name"
	nb_create nt0 || { expect "$name: null_blk nt0" 1; return; }
	mdadm --create /dev/md0 --run --quiet --level=1 --raid-devices=2 \
		--metadata=1.2 --bitmap=none --assume-clean /dev/nt0 /dev/$dev &&
	mdadm --stop /dev/md0 >/dev/null 2>&1 &&
	mdadm --assemble /dev/md0 --run --quiet --update=no-bbl /dev/nt0 /dev/$dev || {
		expect "$name: create array" 1; nb_remove nt0; return; }
	eval "$3"
	dd if=/dev/urandom of=/dev/md0 bs=1M count=1 oflag=direct 2>/dev/null &
	ddpid=$!
	t=0
	while ! state_of md0 $dev | grep -q faulty; do
		t=$((t + 1))
		[ $t -gt 120 ] && break
		sleep 1
	done
	st=$(state_of md0 $dev)
	echo "  $dev state: $st after ${t}s"
}

real_done() {	# disarm-command
	eval "$1"
	t=0
	while kill -0 $ddpid 2>/dev/null && [ $t -lt 60 ]; do
		sleep 1; t=$((t + 1))
	done
	kill -0 $ddpid 2>/dev/null && echo "  the write to md0 did not finish"
	mdadm --stop /dev/md0 >/dev/null 2>&1
	nb_remove nt0
	dmesg -c >/dev/null
}

scsi_timeout_case() {
	sd=$(sd_disk)
	[ -n "$sd" ] || { expect "scsi_debug disk present" 1; return; }
	echo 2 > /sys/block/$sd/device/timeout
	SD=/sys/bus/pseudo/drivers/scsi_debug
	real_case scsi-timeout $sd "echo 1 > $SD/every_nth; echo 4 > $SD/opts"
	expect "scsi-timeout-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	expect "timeout-mark-scsi: state says timeout" \
		$(echo "$st" | grep -qw timeout; echo $?)
	real_done "echo 0 > $SD/opts; echo 0 > $SD/every_nth"
}

nvme_case() {	# how(timeout|ioerr) status
	FI=/sys/kernel/debug/nvme0n1/fault_inject
	[ -d $FI ] || { expect "nvme fault_inject present" 1; return; }
	real_case nvme-$1 nvme0n1 "echo $2 > $FI/status; echo 1 > $FI/dont_retry; echo 0 > $FI/verbose; echo -1 > $FI/times; echo 100 > $FI/probability"
	expect "nvme-$1-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	if [ $1 = timeout ]; then
		expect "timeout-mark-nvme: state says timeout" \
			$(echo "$st" | grep -qw timeout; echo $?)
	else
		expect "nvme-$1: state does not say timeout" \
			$(echo "$st" | grep -qw timeout; [ $? -ne 0 ]; echo $?)
	fi
	real_done "echo 0 > $FI/probability"
}

mount -t configfs none /sys/kernel/config 2>/dev/null
mount -t debugfs none /sys/kernel/debug 2>/dev/null
if [ -d $CFS ]; then
	# negative controls first: an I/O error must not read as a timeout
	fail_case 1 2 ioerr
	fail_case 10 4 ioerr
	fail_case 5 3 ioerr
	fail_case 1 2 timeout
	fail_case 10 4 timeout
	fail_case 5 3 timeout
	# a Write Fault (0x280) must not read as a timeout; Command Abort
	# Requested (0x7) must
	nvme_case ioerr 0x280
	nvme_case timeout 0x7
	# last: the scsi_debug disk may be left offline
	scsi_timeout_case
else
	expect "null_blk configfs present" 1
fi

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
