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

nvme_ns() {	# serial -> the namespace of the controller with it
	for c in /sys/class/nvme/nvme*; do
		[ "$(cat $c/serial 2>/dev/null | tr -d ' ')" = "$1" ] &&
			{ echo ${c##*/}n1; return; }
	done
}

# A status injected on a command that never timed out is not a timeout,
# whatever it is: the mark comes only from the timeout handler.
nvme_case() {	# how status
	ns=$(nvme_ns mdtest)
	FI=/sys/kernel/debug/$ns/fault_inject
	[ -d "$FI" ] || { expect "nvme fault_inject present" 1; return; }
	real_case nvme-$1 $ns "echo $2 > $FI/status; echo 1 > $FI/dont_retry; echo 0 > $FI/verbose; echo -1 > $FI/times; echo 100 > $FI/probability"
	expect "nvme-$1-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	expect "nvme-$1: state does not say timeout" \
		$(echo "$st" | grep -qw timeout; [ $? -ne 0 ]; echo $?)
	real_done "echo 0 > $FI/probability"
}

# A real timeout over NVMe/TCP.  The target in the same guest exports a
# null_blk disk that holds the next request for 30 seconds; the host
# times it out after 500 ms with no retries, tears the queues down, and
# the request comes back cancelled with Host Aborted Command.
#
# A timeout on the QEMU NVMe disk cannot be made to end this way: QEMU
# completes the outstanding I/O when the controller is reset, so the
# request the host gave up on comes back successful and nothing is
# cancelled (tried with a disk throttled to 5 I/Os a second: the
# controller was reset and the member stayed in_sync).
NVMET=/sys/kernel/config/nvmet
nvme_tcp_case() {
	[ -d $NVMET ] || { expect "nvmet configfs present" 1; return; }
	ip link set lo up
	mkdir $CFS/ntt0 || { expect "nvme-tcp: null_blk ntt0" 1; return; }
	echo 64 > $CFS/ntt0/size
	echo 1 > $CFS/ntt0/memory_backed
	echo 4096 > $CFS/ntt0/blocksize
	echo 1 > $CFS/ntt0/power
	echo 30000 > /sys/block/ntt0/queue/io_timeout
	sub=$NVMET/subsystems/mdtcp
	mkdir $sub && echo 1 > $sub/attr_allow_any_host &&
	mkdir $sub/namespaces/1 && echo -n /dev/ntt0 > $sub/namespaces/1/device_path &&
	echo 1 > $sub/namespaces/1/enable &&
	mkdir $NVMET/ports/1 && echo tcp > $NVMET/ports/1/addr_trtype &&
	echo ipv4 > $NVMET/ports/1/addr_adrfam &&
	echo 127.0.0.1 > $NVMET/ports/1/addr_traddr &&
	echo 4420 > $NVMET/ports/1/addr_trsvcid &&
	ln -s $sub $NVMET/ports/1/subsystems/mdtcp &&
	echo "transport=tcp,traddr=127.0.0.1,trsvcid=4420,nqn=mdtcp" > /dev/nvme-fabrics ||
		{ expect "nvme-tcp: target and connect" 1; return; }
	ctrl=
	for c in /sys/class/nvme/nvme*; do
		[ "$(cat $c/transport 2>/dev/null)" = tcp ] && ctrl=${c##*/}
	done
	t=0
	while [ -n "$ctrl" ] && [ ! -b /dev/${ctrl}n1 ] && [ $t -lt 10 ]; do
		sleep 1; t=$((t + 1))
	done
	ns=${ctrl}n1
	[ -b /dev/$ns ] || { expect "nvme-tcp: namespace present" 1; return; }
	P=/sys/module/nvme_core/parameters
	TI=$CFS/ntt0/timeout_inject
	real_case nvme-tcp $ns "echo 0 > $P/max_retries; echo 500 > /sys/block/$ns/queue/io_timeout; echo 1 > $TI/interval; echo 1 > $TI/times; echo 100 > $TI/probability"
	expect "nvme-tcp-failed: the member is faulty" \
		$(echo "$st" | grep -q faulty; echo $?)
	expect "nvme-tcp-control: the host timed the request out" \
		$(dmesg | grep -qiE "nvme.*timeout"; echo $?)
	expect "timeout-mark-nvme-tcp: state says timeout" \
		$(echo "$st" | grep -qw timeout; echo $?)
	echo "$st" | grep -qw timeout ||
		dmesg | grep -E "nvme|md0" | tail -15
	real_done "echo 0 > $TI/probability; echo 5 > $P/max_retries"
	echo 1 > /sys/class/nvme/$ctrl/delete_controller 2>/dev/null
	rm $NVMET/ports/1/subsystems/mdtcp
	rmdir $NVMET/ports/1
	echo 0 > $sub/namespaces/1/enable
	rmdir $sub/namespaces/1 $sub
	nb_remove ntt0
}

# btrfs on a null_blk disk whose next request times out: the write that
# hit the timeout has to show in the device error counters.  The control
# is that btrfs saw the failed bio at all, counted or only warned about.
btrfs_timeout_case() {
	echo "=== btrfs-timeout"
	command -v mkfs.btrfs >/dev/null || { expect "mkfs.btrfs present" 1; return; }
	mkdir $CFS/nbt0 || { expect "btrfs-timeout: null_blk nbt0" 1; return; }
	echo 256 > $CFS/nbt0/size
	echo 1 > $CFS/nbt0/memory_backed
	echo 4096 > $CFS/nbt0/blocksize
	echo 1 > $CFS/nbt0/power
	echo 1000 > /sys/block/nbt0/queue/io_timeout
	mkdir -p /mnt/bt
	mkfs.btrfs -q -f /dev/nbt0 >/dev/null 2>&1 &&
	mount -t btrfs /dev/nbt0 /mnt/bt || {
		expect "btrfs-timeout: mkfs and mount" 1; nb_remove nbt0; return; }
	dmesg -c >/dev/null
	echo 1 > $CFS/nbt0/timeout_inject/interval
	echo 1 > $CFS/nbt0/timeout_inject/times
	echo 100 > $CFS/nbt0/timeout_inject/probability
	dd if=/dev/urandom of=/mnt/bt/f bs=64k count=1 oflag=direct conv=fsync 2>/dev/null
	sync
	sleep 3
	# whole, so that any warning the timeout set off shows with its head
	dmesg | tail -60
	expect "btrfs-timeout-control: btrfs saw the failed bio" \
		$(dmesg | grep -qE "unexpected block io error|errs: wr"; echo $?)
	expect "btrfs-timeout: device stats count the timed-out write" \
		$(dmesg | grep -qE "errs: wr [1-9]"; echo $?)
	umount /mnt/bt 2>/dev/null
	nb_remove nbt0
	dmesg -c >/dev/null
}

# nilfs2 on a null_blk disk with a volatile write cache, whose cache
# flush times out: fsync has to report it.  Mounted with nobarrier, an
# fsync writes the segment and leaves the flush owed; remounted with
# barrier, an fsync of the now clean file sends that flush alone, and
# only then is the next request made to time out.
nilfs_timeout_case() {
	echo "=== nilfs-timeout"
	command -v mkfs.nilfs2 >/dev/null || { expect "mkfs.nilfs2 present" 1; return; }
	mkdir $CFS/nbf0 || { expect "nilfs-timeout: null_blk nbf0" 1; return; }
	echo 256 > $CFS/nbf0/size
	echo 1 > $CFS/nbf0/memory_backed
	echo 4096 > $CFS/nbf0/blocksize
	echo 64 > $CFS/nbf0/cache_size
	echo 1 > $CFS/nbf0/power
	echo 1000 > /sys/block/nbf0/queue/io_timeout
	echo "write cache: $(cat /sys/block/nbf0/queue/write_cache)"
	mkdir -p /mnt/nf
	# mkfs.nilfs2 asks /etc/mtab whether the disk is mounted
	[ -e /etc/mtab ] || ln -s /proc/mounts /etc/mtab
	mkfs.nilfs2 -q -f /dev/nbf0 2>&1 | tail -5
	mount -t nilfs2 -o nobarrier /dev/nbf0 /mnt/nf 2>&1 || {
		dmesg | tail -10
		expect "nilfs-timeout: mkfs and mount" 1; nb_remove nbf0; return; }
	dd if=/dev/urandom of=/mnt/nf/g bs=4k count=1 conv=fsync 2>/dev/null
	mount -o remount,barrier /mnt/nf 2>&1
	grep nbf0 /proc/mounts
	sleep 1
	dmesg -c >/dev/null
	f0=$(awk '{print $16}' /sys/block/nbf0/stat)
	echo 1 > $CFS/nbf0/timeout_inject/interval
	echo 1 > $CFS/nbf0/timeout_inject/times
	echo 100 > $CFS/nbf0/timeout_inject/probability
	dd if=/dev/null of=/mnt/nf/g conv=notrunc,fsync 2>/dev/null
	rc=$?
	sleep 2
	echo "fsync rc=$rc, flushes sent $(( $(awk '{print $16}' /sys/block/nbf0/stat) - f0 ))"
	dmesg | tail -30
	expect "nilfs-timeout-control: the injected timeout fired on the flush" \
		$(dmesg | grep -q "timeout error, dev nbf0, sector 0 op 0x2:(FLUSH)\|null_blk: rq .* timed out"; echo $?)
	expect "nilfs-timeout: fsync reports the timed-out flush" \
		$([ $rc -ne 0 ]; echo $?)
	umount /mnt/nf 2>/dev/null
	nb_remove nbf0
	dmesg -c >/dev/null
}

# A write that outlives its command timeout on an AHCI disk: libata EH
# takes the command over, and the block layer has to report the error
# as a timeout, not as a plain I/O error.
# the disk on the AHCI controller
find_sata() {
	sd=
	for d in /sys/block/sd*; do
		grep -q "QEMU HARDDISK" $d/device/model 2>/dev/null && sd=${d##*/}
	done
	[ -n "$sd" ] || expect "$1: AHCI disk present" 1
	[ -n "$sd" ]
}

iotmo() {	# sd or sr
	echo $(($(cat /sys/block/$1/device/iotmo_cnt)))
}

sata_race_case() {
	echo "=== libata-race"
	knob=/sys/module/libata/parameters/eh_test_delay_ms
	[ -f $knob ] || { echo "libata-race: skipped, no EH delay knob"; return; }
	sd=
	for d in /sys/block/sd*; do
		grep -q "QEMU HARDDISK" $d/device/model 2>/dev/null && sd=${d##*/}
	done
	[ -n "$sd" ] || { expect "libata-race: AHCI disk present" 1; return; }
	echo 1 > /sys/block/$sd/device/timeout
	tmo=$(cat /sys/block/$sd/device/iotmo_cnt)
	dmesg -c >/dev/null
	# the second 64 KiB is charged four seconds at 16 KiB a second: it
	# times out after one, which the block layer rounds up to about two,
	# and the drive completes it while EH sleeps
	echo "QMP-THROTTLE sata0dev 16384"
	sleep 5
	echo 8000 > $knob
	dd if=/dev/zero of=/dev/$sd bs=64k count=2 oflag=direct 2>&1
	rc=$?
	echo 0 > $knob
	echo "dd rc=$rc iotmo_cnt $tmo -> $(cat /sys/block/$sd/device/iotmo_cnt)"
	dmesg | grep -E "ata[0-9]|$sd" | tail -20
	expect "libata-race-control: the write timed out" \
		$([ $(($(cat /sys/block/$sd/device/iotmo_cnt))) -gt $((tmo)) ]; echo $?)
	expect "libata-race-control: EH found nothing to recover" \
		$(dmesg | grep -qE "ata[0-9.]+: .*(frozen|exception)"; [ $? -ne 0 ]; echo $?)
	expect "libata-race: a write the drive completed succeeds" $rc
}

# checksum of 64 KiB at $1 MiB, read past the page cache
region() {
	dd if=/dev/$sd bs=64k count=1 skip=$(($1 * 16)) iflag=direct 2>/dev/null | md5sum | cut -d' ' -f1
}

# A command that cannot be queued next to NCQ commands waits in libata
# until they are done.  When it times out there it was never sent to the
# drive, so whatever it was to change is unchanged, and it has to fail.
# "%" in the command stands for the MiB it is to work on: 16 with the
# drive idle, to see that the command does change the data, and 32 while
# a write holds the drive.
sata_deferred_case() {	# name write-bytes-per-second command
	echo "=== libata-deferred-$1"
	name=$1 bps=$2 cmd=$3
	echo 120 > /sys/block/$sd/device/timeout
	for m in 16 32; do
		tr '\0' '\245' < /dev/zero |
			dd of=/dev/$sd bs=64k count=16 seek=$((m * 16)) iflag=fullblock oflag=direct 2>/dev/null
	done
	idle0=$(region 16) held0=$(region 32)
	sh -c "$(echo "$cmd" | sed 's/%/16/g')" 2>&1 | tail -5
	idle1=$(region 16)
	echo "idle: $idle0 -> $idle1"
	expect "libata-deferred-$name-control: the command works on an idle drive" \
		$([ "$idle0" != "$idle1" ]; echo $?)
	tmo=$(iotmo $sd)
	dmesg -c >/dev/null
	echo "QMP-THROTTLE sata0dev $bps"
	sleep 5
	# the first 64 KiB goes at once, the second is the one that holds
	dd if=/dev/zero of=/dev/$sd bs=64k count=2 oflag=direct 2>/dev/null &
	holder=$!
	sleep 2
	echo "in flight: $(cat /sys/block/$sd/inflight)"
	t0=$(cut -d. -f1 /proc/uptime)
	sh -c "$(echo "$cmd" | sed 's/%/32/g')" > /out 2>&1
	rc=$?
	t1=$(cut -d. -f1 /proc/uptime)
	wait $holder
	hrc=$?
	echo "QMP-THROTTLE sata0dev 0"
	sleep 5
	held1=$(region 32)
	head -20 /out
	echo "held: rc=$rc after $((t1 - t0)) s, holder rc=$hrc, iotmo_cnt $tmo -> $(iotmo $sd), $held0 -> $held1"
	dmesg | grep -E "ata[0-9]|$sd" | tail -20
	expect "libata-deferred-$name-control: only the deferred command timed out" \
		$([ $(iotmo $sd) -eq $((tmo + 1)) ] && [ $hrc -eq 0 ]; echo $?)
	expect "libata-deferred-$name-control: the drive never got it" \
		$([ "$held0" = "$held1" ]; echo $?)
	expect "libata-deferred-$name: a command that was never sent fails" \
		$([ $rc -ne 0 ]; echo $?)
}

deferred_case() {
	find_sata libata-deferred || return
	dd if=/dev/zero of=/zero bs=512 count=1 2>/dev/null
	# ATA_16, WRITE DMA of one sector at 16 or 32 MiB, 7 s timeout, the
	# least SG_IO takes; the drive is held for 16 s.  With no retries
	# left it fails without going through EH
	sata_deferred_case write 4096 \
		'case % in 16) h=00 m=80;; 32) h=01 m=00;; esac; sg_raw -t 7 -s 512 -i /zero /dev/'$sd' 85 0c 06 00 00 00 01 00 00 00 $m 00 $h 40 ca 00'
	# a discard, for which sd sets 30 s; the drive is held for 51 s
	echo "discard_max_bytes $(cat /sys/block/$sd/queue/discard_max_bytes)"
	sata_deferred_case discard 1280 \
		'blkdiscard -f -o $((% * 1048576)) -l 1048576 /dev/'$sd
}

# SG_IO commands the drive completes after the timeout, before EH runs:
# the second read is charged four seconds, and EH held back eight.
# SG_IO raises any timeout to at least 7 s (BLK_MIN_SG_TIMEOUT), and the
# block layer may see it a second or two later: the drive is held for
# 12 s, and EH for another 10 s after the timeout
sg_race_case() {	# name device throttle-id prefill-size length cdb...
	echo "=== passthru-race-$1"
	name=$1 dev=$2 id=$3 fill=$4 len=$5
	shift 5
	echo "QMP-THROTTLE $id 0 $((${fill%k} * 1024 / 12))"
	sleep 5
	dd if=$dev of=/dev/null bs=$fill count=1 iflag=direct 2>/dev/null
	tmo=$(iotmo ${dev#/dev/})
	dmesg -c >/dev/null
	echo 10000 > $knob
	out=$(sg_raw -v -t 7 -r $len $dev "$@" 2>&1)
	rc=$?
	echo 0 > $knob
	echo "sg_raw rc=$rc iotmo_cnt $tmo -> $(iotmo ${dev#/dev/})"
	echo "$out" | head -20
	echo "QMP-THROTTLE $id 0 0"
	expect "passthru-race-$name-control: the command timed out" \
		$([ $(iotmo ${dev#/dev/}) -gt $tmo ]; echo $?)
	expect "passthru-race-$name-control: EH found nothing to recover" \
		$(dmesg | grep -qE "ata[0-9.]+: .*(frozen|exception|resetting)"; [ $? -ne 0 ]; echo $?)
	sleep 5
}

passthru_race_case() {
	knob=/sys/module/libata/parameters/eh_test_delay_ms
	[ -f $knob ] || { echo "passthru-race: skipped, no EH delay knob"; return; }
	find_sata passthru-race || return
	sg_race_case ata /dev/$sd sata0dev 64k 512 \
		85 0c 0e 00 00 00 01 00 00 00 00 00 00 40 c8 00
	expect "passthru-race-ata: a read the drive completed succeeds" $rc
	# the same with CK_COND: CHECK CONDITION with the registers, as ever
	sg_race_case ckcond /dev/$sd sata0dev 64k 512 \
		85 0c 2e 00 00 00 01 00 00 00 00 00 00 40 c8 00
	expect "passthru-race-ckcond: the registers come back" \
		$(echo "$out" | grep -qi "recovered error" && ! echo "$out" | grep -q DID_TIME_OUT; echo $?)
	[ -b /dev/sr0 ] || { expect "passthru-race: ATAPI drive present" 1; return; }
	sg_race_case atapi /dev/sr0 cd0dev 32k 2048 \
		28 00 00 00 00 00 00 00 01 00
	expect "passthru-race-atapi: fails, as it always did" $([ $rc -ne 0 ]; echo $?)
}

# A command sent through SG_IO that times out: the host_status user space
# gets back has to say so.  A read at full speed first leaves the drive
# charged for a minute or two, against a 2 s timeout.
sg_timeout_case() {	# name device throttle-id prefill-size length cdb...
	echo "=== passthru-timeout-$1"
	name=$1 dev=$2 id=$3 fill=$4 len=$5
	shift 5
	echo "QMP-THROTTLE $id 0 512"
	sleep 5
	dd if=$dev of=/dev/null bs=$fill count=1 iflag=direct 2>&1
	dmesg -c >/dev/null
	tmo=$(cat /sys/block/${dev#/dev/}/device/iotmo_cnt)
	out=$(sg_raw -v -t 7 -r $len $dev "$@" 2>&1)
	echo "sg_raw rc=$?"
	echo "$out" | head -30
	dmesg | grep -E "ata[0-9]" | tail -20
	# not from the log: libata does not report a failed ATA pass-through
	expect "passthru-timeout-$name-control: the command timed out" \
		$([ $(($(cat /sys/block/${dev#/dev/}/device/iotmo_cnt))) -gt $((tmo)) ]; echo $?)
	expect "passthru-timeout-$name: SG_IO host_status says timeout" \
		$(echo "$out" | grep -q "DID_TIME_OUT"; echo $?)
	echo "QMP-THROTTLE $id 0 0"
	sleep 5
}

passthru_timeout_case() {
	sd=
	for d in /sys/block/sd*; do
		grep -q "QEMU HARDDISK" $d/device/model 2>/dev/null && sd=${d##*/}
	done
	[ -n "$sd" ] || { expect "passthru-timeout: AHCI disk present" 1; return; }
	# ATA_16, READ DMA of one sector
	sg_timeout_case ata /dev/$sd sata0dev 64k 512 \
		85 0c 0e 00 00 00 01 00 00 00 00 00 00 40 c8 00
	[ -b /dev/sr0 ] || { expect "passthru-timeout: ATAPI drive present" 1; return; }
	# READ(10) of one block
	sg_timeout_case atapi /dev/sr0 cd0dev 32k 2048 \
		28 00 00 00 00 00 00 00 01 00
}

sata_timeout_case() {
	echo "=== libata-timeout"
	sd=
	for d in /sys/block/sd*; do
		grep -q "QEMU HARDDISK" $d/device/model 2>/dev/null && sd=${d##*/}
	done
	[ -n "$sd" ] || { expect "libata-timeout: AHCI disk present" 1; return; }
	echo 1 > /sys/block/$sd/device/timeout
	dmesg -c >/dev/null
	# QEMU lets one request through at once and charges it to the next:
	# after the first 64 KiB, the second waits two minutes at 512 bytes
	# a second, against a 1 s timeout
	echo "QMP-THROTTLE sata0dev 512"
	sleep 5
	dd if=/dev/zero of=/dev/$sd bs=64k count=2 oflag=direct 2>&1
	rc=$?
	echo "dd rc=$rc"
	dmesg | grep -E "ata[0-9]|$sd" | tail -40
	expect "libata-timeout-control: libata EH saw the command time out" \
		$(dmesg | grep -qE "ata[0-9.]+: .*(timeout|frozen)"; echo $?)
	expect "libata-timeout: block layer reports a timeout" \
		$(dmesg | grep -q "timeout error, dev $sd"; echo $?)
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
	# neither a Write Fault (0x280) nor Command Abort Requested (0x7)
	# that came without a timeout reads as one
	nvme_case ioerr 0x280
	nvme_case abort-status 0x7
	nvme_tcp_case
	btrfs_timeout_case
	nilfs_timeout_case
	# last: the scsi_debug disk may be left offline
	scsi_timeout_case
	# after everything: EH may leave the AHCI link reset or the disk disabled
	sata_race_case
	deferred_case
	passthru_race_case
	passthru_timeout_case
	sata_timeout_case
else
	expect "null_blk configfs present" 1
fi

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
