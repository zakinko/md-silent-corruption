#!/bin/sh
# Does the target find what it should and nothing else?
. /lib.sh
insmod /mod/good/dm-write-check.ko || { expect insmod 1; exit; }

# without the byte that "corrupt" writes, or a block here and there would not be
rnd() { tr '\132' '\133' < /dev/urandom | head -c $1; }
rnd 8388608 > /t/p1; rnd 8388608 > /t/p2; rnd 262144 > /t/p3
for i in a b c d e f; do create fk$i "$(fk_table /dev/vd$i good)"; done

# build a stack of disks, with the layer or without; sets $m
stack() {	# with|without letters...
	local i w=$1; shift
	for i; do
		if [ $w = with ]; then
			create wc$i "$(wc_table "$(node fk$i)")"
			m="$m $(node wc$i)"
		else
			m="$m $(node fk$i)"
		fi
	done
}
unstack() { local i; for i; do dms remove wc$i 2>/dev/null; done; m=; }
wipe() { local i; for i; do dd if=/dev/zero of=/dev/vd$i bs=1M oflag=direct 2>/dev/null; done; m=; }
mdc() { mdadm --create "$@" --run --assume-clean -e1.2 $m >/t/err 2>&1 || { cat /t/err; expect "mdadm create" 1; }; }
mda() { mdadm --assemble "$1" --run $m >/t/err 2>&1 || { cat /t/err; expect "mdadm assemble" 1; }; }
mds() { mdadm --stop "$1" >/dev/null 2>&1; }

raid5() {	# with|without corrupt|drop
	local bad
	echo "--- raid5, $1 the layer, one disk: $2"
	wipe a b c
	stack $1 a b c
	mdc /dev/md0 -l5 -n3 -c64 --bitmap=none
	ddw /t/p1 /dev/md0 bs=1M
	fk b $2
	ddw /t/p2 /dev/md0 bs=1M
	fk b good
	# the stripe cache still has the good data; get rid of it
	mds /dev/md0; mda /dev/md0
	bad=$(differ /dev/md0 /t/p2)
	echo "RESULT raid5 $1 $2: bytes wrong when read: $bad"
	if [ $1 = without ]; then
		is "raid5 without the layer, $2: reads return wrong data" "$bad" -gt 0
		md_action md0 check
		echo "RESULT raid5 $1 $2: mismatch_cnt $(cat /sys/block/md0/md/mismatch_cnt)"
		md_action md0 repair
		bad=$(differ /dev/md0 /t/p2)
		echo "RESULT raid5 $1 $2: bytes wrong after repair: $bad"
		is "raid5 without the layer, $2: repair does not bring it back" "$bad" -gt 0
	else
		is "raid5 with the layer, $2: reads return the right data" "$bad" -eq 0
		# small writes into stripes whose parity may still be bad
		cp /t/p2 /t/want
		dd if=/t/p3 of=/t/want bs=4k seek=100 conv=notrunc 2>/dev/null
		ddw /t/p3 /dev/md0 bs=4k seek=100
		# parity nobody reads: found by reading back, mended by md
		verify wcb
		echo "status: $(dms status wcb)"
		is "raid5 with the layer, $2: read-back finds bad parity" "$(stat wcb bad)" -gt 0
		is "raid5 with the layer, $2: other disks not blamed" "$(($(stat wca mismatch) + $(stat wcc mismatch)))" -eq 0
		md_action md0 check
		verify wcb
		echo "status: $(dms status wcb)"
		is "raid5 with the layer, $2: nothing bad after check" "$(stat wcb bad)" -eq 0
		is "raid5 with the layer, $2: no disk was failed" "$(cat /sys/block/md0/md/degraded)" -eq 0
		mds /dev/md0
		unstack a b c
		# what is on the disks now, without the layer
		stack without a b c; mda /dev/md0
		bad=$(differ /dev/md0 /t/want)
		md_action md0 check
		echo "RESULT raid5 $1 $2: on the disks afterwards: bytes wrong $bad, mismatch_cnt $(cat /sys/block/md0/md/mismatch_cnt)"
		is "raid5 with the layer, $2: the disks hold the right data" "$bad" -eq 0
		is "raid5 with the layer, $2: parity agrees" "$(cat /sys/block/md0/md/mismatch_cnt)" -eq 0
	fi
	mds /dev/md0
	unstack a b c
}
for f in corrupt drop; do raid5 without $f; raid5 with $f; done

echo "--- raid1: md counts corrected read errors against a disk"
for max in 20 100000; do
	wipe a b; stack with a b
	mdc /dev/md0 -l1 -n2 --bitmap=none
	echo $max > /sys/block/md0/md/max_read_errors
	fk b corrupt; ddw /t/p2 /dev/md0 bs=4k; fk b good
	# have md read from the bad one; it counts one error a bio
	echo writemostly > /sys/block/md0/md/dev-$(basename $(node wca))/state
	ddr /dev/md0 /dev/null bs=4k count=2048
	is "raid1 max_read_errors=$max: right data" "$(differ /dev/md0 /t/p2)" -eq 0
	echo "RESULT raid1 max_read_errors=$max: after reading: mismatch $(stat wcb mismatch), degraded $(cat /sys/block/md0/md/degraded)"
	verify wcb
	found=$(stat wcb mismatch)
	md_action md0 check
	verify wcb
	echo "RESULT raid1 max_read_errors=$max: mismatch $found, bad now $(stat wcb bad), degraded $(cat /sys/block/md0/md/degraded)"
	is "raid1 max_read_errors=$max: right data after check" "$(differ /dev/md0 /t/p2)" -eq 0
	[ $max = 20 ] && is "raid1 with the default limit: md gives up the disk" "$(cat /sys/block/md0/md/degraded)" -eq 1
	if [ $max = 100000 ]; then
		is "raid1 with the limit raised: mended" "$(stat wcb bad)" -eq 0
		is "raid1 with the limit raised: disk kept" "$(cat /sys/block/md0/md/degraded)" -eq 0
	fi
	mds /dev/md0; unstack a b
done

echo "--- found with nobody reading, and announced"
wipe a; stack with a; d=$(node wca)
wct uevent 15 > /t/uev &
fk a corrupt; ddw /t/p3 $d bs=4k; fk a good
sleep 16
echo "status: $(dms status wca)"; head -2 /t/uev
is "idle read-back finds every bad block" "$(stat wca mismatch)" -eq 64
is "uevent was sent" "$(grep -c DM_WRITE_CHECK_SECTOR /t/uev)" -gt 0
ddr $d /dev/null bs=4k count=1; r=$?
is "the bad block cannot be read" $r -ne 0
ddr $d /dev/null bs=4k skip=64 count=1; expect "its neighbour can" $?
ddw /t/p3 $d bs=4k
ddr $d /t/back bs=4k count=64
is "right data after it is written again" "$(cmp -l /t/back /t/p3 | wc -l)" -eq 0
is "and none left bad" "$(stat wca bad)" -eq 0
is "rewritten is counted" "$(stat wca rewritten)" -eq 64

echo "--- wrong once, on the way up"
fk a rrandom
i=0; while [ $i -lt 20 ]; do
	ddr $d /t/back bs=4k count=64; r=$?
	cmp -s /t/back /t/p3 && [ $r = 0 ] || expect "read $i right in spite of transient errors" 1
	i=$((i + 1))
done
fk a good
echo "status: $(dms status wca)"
is "into memory that could have changed: counted apart" "$(stat wca unsure)" -gt 0
# apart from each other, to be read back one by one
j=0; while [ $j -lt 400 ]; do ddw /t/p3 $d bs=4k count=1 seek=$((2048 + 2 * j)); j=$((j + 1)); done
fk a rrandom; verify wca; fk a good
echo "status: $(dms status wca)"
is "read back into our own memory: transient" "$(stat wca transient)" -gt 0
is "and the medium is not blamed" "$(stat wca mismatch)" -eq 64

echo "--- failed writes, discard, write zeroes, forget, writes behind our back"
fk a werror; ddw /t/p2 $d bs=4k; fk a good
ddr $d /dev/null bs=1M count=8; expect "after failed writes, reads pass" $?
fk a corrupt; ddw /t/p3 $d bs=4k count=8; fk a good; verify wca
fk a werror; dd if=/t/p2 of=$d bs=4k count=8 oflag=direct conv=notrunc,noerror 2>/dev/null; fk a good
ddw /t/p2 $d bs=512 count=1 seek=9
is "bad blocks stay bad when writing them again fails or is partial" "$(stat wca bad)" -eq 8
ddr $d /dev/null bs=512 count=1 skip=12; expect "part of a block is not checked" $?
ddr $d /dev/null bs=4k count=1; r=$?
is "and cannot be read whole" $r -ne 0
ddw /t/p2 $d bs=4k count=8; is "until written whole" "$(stat wca bad)" -eq 0
ddw /t/p2 $d bs=1M; blkdiscard $d 2>/dev/null || echo "note: no discard"
ddr $d /dev/null bs=1M count=8; expect "after discard, reads pass" $?
ddw /t/p2 $d bs=1M; blkdiscard -z -l 4M $d; expect "write zeroes" $?
ddr $d /dev/null bs=1M count=8; expect "after write zeroes, reads pass" $?
verify wca; is "no false alarm from any of these" "$(stat wca mismatch)" -eq 72
ddw /t/p2 $d bs=1M
ddw /t/p1 $(node fka) bs=1M
dms message wca 0 forget 0 16384
ddr $d /dev/null bs=1M count=8; expect "written behind our back, then forgotten: reads pass" $?
ddw /t/p1 $d bs=4k count=8; ddw /t/p2 $(node fka) bs=4k count=8
ddr $d /dev/null bs=4k count=8; r=$?
is "written behind our back, not forgotten: reads fail, as documented" $r -ne 0
unstack a

echo "--- more writes than can be remembered"
wc_save=$wc_opts; wc_opts="6 max_blocks 1024 verify_delay_ms 2000 idle_ms 100"
stack with a; d=$(node wca)
ddw /t/p1 $d bs=1M; ddw /t/p2 $d bs=1M seek=8
echo "status: $(dms status wca)"
is "blocks are dropped and counted" "$(stat wca dropped)" -gt 0
ddr $d /dev/null bs=1M count=16; verify wca
is "no false alarm when full" "$(stat wca mismatch)" -eq 0
unstack a; wc_opts=$wc_save

echo "--- what may look like corruption but is not"
fioq() {	# name args...
	local r x=$1; shift
	fio --name=$x --direct=1 --ioengine=libaio --time_based --output=/t/fio.$x "$@"; r=$?
	[ $r = 0 ] || tail -20 /t/fio.$x
	expect "fio $x" $r
}
# md changes a page of its bitmap while it is being written; sets $f4
bitmap() {
	wc_opts="6 max_blocks 65536 verify_delay_ms 0 idle_ms 0"
	m=; for i in e f; do dd if=/dev/zero of=$(node fk$i) bs=1M count=16 oflag=direct 2>/dev/null; done
	stack with e f
	# 160K bits (mdadm leaves room for one page below 8 GiB): the first page of the bitmap is written whole
	mdc /dev/md0 -l1 -n2 --bitmap=internal --bitmap-chunk=64K
	echo 1 > /sys/block/md0/md/bitmap/time_base
	fioq bitmap --filename=/dev/md0 --rw=randwrite --bs=4k --iodepth=8 \
		--size=2g --numjobs=8 --runtime=30
	echo "bitmap: $(dms status wce)"; verify wce; verify wcf; echo "bitmap: $(dms status wce)"
	f4=$(($(stat wce mismatch) + $(stat wcf mismatch)))
	mds /dev/md0; unstack e f; wc_opts=$wc_save
}
clean() {	# module directory
	local r n c i l fs fpid
	wc_opts="6 max_blocks 65536 verify_delay_ms 0 idle_ms 0"
	wipe a; stack with a; d=$(node wca)
	wct flipw $d 4000; r=$?
	verify wca; echo "flipw: $(dms status wca)"; f1=$(stat wca mismatch)
	[ $1 = good ] && expect "writes with a changing buffer" $r
	wct flipr $d 4000; r=$?
	echo "flipr: $(dms status wca)"; f2=$(($(stat wca mismatch) - f1))
	[ $1 = good ] && expect "reads with a changing buffer" $r
	dms message wca 0 forget
	f3=$(($(stat wca mismatch) + $(stat wca transient) + $(stat wca unsure)))
	wct overlap $d 20; r=$?
	verify wca; echo "overlap: $(dms status wca)"
	# nobody touches the buffers here: not even a first look may differ
	f3=$(($(stat wca mismatch) + $(stat wca transient) + $(stat wca unsure) - f3))
	[ $1 = good ] || { unstack a; wc_opts=$wc_save; return; }
	expect "overlapping I/O" $r
	is "false alarms, buffer changed during write" $f1 -eq 0
	is "false alarms, buffer changed during read" $f2 -eq 0
	is "false alarms, overlapping writes, reads, zeroes, discards" $f3 -eq 0
	fioq verify --filename=$d --rw=randwrite --bsrange=4k-256k --iodepth=32 \
		--size=64m --verify=crc32c --verify_backlog=64 --runtime=20
	fioq overlap --filename=$d --rw=randrw --norandommap --bs=4k --iodepth=32 \
		--numjobs=4 --size=4m --runtime=15
	verify wca; echo "fio: $(dms status wca)"
	is "false alarms, fio" "$(stat wca mismatch)" -eq 0
	is "blocks were compared" "$(stat wca verified)" -gt 10000
	for fs in "ext4" "ext4 -O ^has_journal"; do
		mke2fs -q -F -t $fs $d >/t/err 2>&1 && mount -t ext4 $d /mnt; r=$?
		[ $r = 0 ] || { cat /t/err; expect "mkfs and mount $fs" 1; continue; }
		fio --name=m --directory=/mnt --ioengine=mmap --rw=randwrite --bs=512 \
			--size=8m --numjobs=2 --time_based --runtime=10 --output=/t/fio &
		n=0; while [ $n -lt 40 ]; do
			mkdir /mnt/d$n; cp /t/p3 /mnt/d$n/f; [ $n -gt 5 ] && rm -r /mnt/d$((n - 5))
			sync; n=$((n + 1)); sleep 0.2
		done
		wait; fstrim /mnt 2>/dev/null; umount /mnt
		e2fsck -fn $d >/dev/null 2>&1; expect "$fs: fsck" $?
		verify wca; echo "$fs: $(dms status wca)"
		is "false alarms, $fs with mmap" "$(($(stat wca mismatch)))" -eq 0
	done
	echo "--- table changes and removal under load"
	fio --name=l --filename=$d --direct=1 --ioengine=libaio --rw=randrw --bs=4k \
		--iodepth=32 --numjobs=2 --size=32m --time_based --runtime=10 --output=/t/fio &
	fpid=$!
	c=0; while [ $c -lt 15 ]; do
		swap wca "$(wc_table "$(node fka)")"; verify wca; sleep 0.4; c=$((c + 1))
	done; wait $fpid; expect "I/O while the table changes" $?
	verify wca
	is "false alarms, table changed under load" "$(stat wca mismatch)" -eq 0
	unstack a
	# raid5 writes from its own pages, raid1 from those of the submitter
	for l in 1 5; do
		wipe a b c; stack with a b c
		mdc /dev/md0 -l$l -n3 --bitmap=internal
		wct flipw /dev/md0 2000; expect "flipw raid$l" $?
		wct overlap /dev/md0 10; expect "overlap raid$l" $?
		md_action md0 check
		for i in a b c; do verify wc$i; done
		is "false alarms under raid$l" "$(($(stat wca mismatch) + $(stat wcb mismatch) + $(stat wcc mismatch)))" -eq 0
		mds /dev/md0; unstack a b c
	done
	wc_opts=$wc_save
}
clean good
bitmap; is "false alarms, bitmap of md" $f4 -eq 0

echo "--- the same with a safeguard taken out: the test must notice"
for x in no-copy no-overlap no-seq; do
	rmmod dm_write_check; insmod /mod/$x/dm-write-check.ko; expect "insmod $x" $?
	clean $x
	echo "RESULT mutant $x: flipw $f1 flipr $f2 overlap $f3"
	is "without its safeguard ($x) false alarms appear" "$((f1 + f2 + f3))" -gt 0
done
rmmod dm_write_check; insmod /mod/no-kernel-copy/dm-write-check.ko
bitmap; echo "RESULT mutant no-kernel-copy: bitmap $f4"
rmmod dm_write_check; insmod /mod/good/dm-write-check.ko

. /guest-drbd.sh
kernel_clean "all"
[ $fails = 0 ] && echo "RESULT: ALL PASS" || echo "RESULT: $fails FAILED"
