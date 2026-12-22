#!/bin/sh
# Runs in the guest, one case per boot: guest.sh <case>
# The members are ram disks.
c=$1 A=/dev/ram0 B=/dev/ram1 S=/sys/block/md0/md
fails=0
# version, block of the superblock, sbtool command
V=1.2 K=1 T=bitmap
case $c in *-0.90) V=0.90 K=16368 T=bitmap90 ;; esac
expect() {	# description result
	if [ "$2" = 0 ]; then echo "PASS: $c: $1"
	else echo "FAIL: $c: $1"; fails=$((fails + 1)); fi
}
fill() { dd if=/dev/urandom of=/t/data bs=1M count=16 2>/dev/null
	dd if=/t/data of=$1 bs=1M conv=fsync 2>/dev/null; }
same() { echo 3 > /proc/sys/vm/drop_caches
	dd if=$1 bs=1M count=16 2>/dev/null | cmp -s - /t/data; }
stop() { mdadm --stop /dev/md0 2>&1; }
mk() {		# level: raid0 and linear alike
	k=; [ $1 = raid0 ] && k=--chunk=64
	l=$1
	# mdadm does not make a v0.90 raid0 here: turn a linear one into it
	[ $1$V = raid00.90 ] && l=linear
	mdadm --create /dev/md0 --run --metadata=$V --level=$l \
		--raid-devices=2 $k $A $B 2>&1 || return
	[ $l = $1 ] || { stop; sbtool raid0_90 $A $B && mdadm --assemble /dev/md0 $A $B 2>&1 &&
		[ "$(cat $S/level)" = $1 ]; }
}
sysfs_members() {
	[ -d $S ] || echo md0 > /sys/module/md_mod/parameters/new_array
	echo $V > $S/metadata_version
	for d in $A $B; do cat /sys/block/${d#/dev/}/dev > $S/new_dev; done
}
run_state() { sh -c "echo $1 > $S/array_state" 2>&1; }
log() { echo "--- dmesg"; dmesg; echo "---"; }

crafted() {	# level, sysfs or mdadm
	mk $1; expect "create $1" $?
	fill /dev/md0; stop
	for i in 0 1; do dd if=/dev/ram$i of=/t/sb$i bs=4k skip=$K count=1 2>/dev/null; done
	sbtool $T $A $B; expect "edit superblocks" $?
	dmesg -c >/dev/null
	if [ $2 = sysfs ]; then
		sysfs_members; run_state readonly > /t/out
	else
		sh -c "exec mdadm --assemble /dev/md0 --run $A $B" > /t/out 2>&1
	fi
	rc=$?
	cat /t/out; echo "exit status $rc"
	log
	[ $rc != 0 ] && grep -q 'Invalid argument' /t/out
	expect "refused with EINVAL" $?
	dmesg | grep -q "md0: bitmaps are not supported for $1\$"
	expect "the log says why" $?
	! dmesg | grep -q 'BUG:\|Oops\|WARNING:'; clean=$?
	expect "no oops" $clean
	[ $clean = 0 ] || return
	stop
	for i in 0 1; do dd if=/t/sb$i of=/dev/ram$i bs=4k seek=$K conv=fsync 2>/dev/null; done
	mdadm --assemble /dev/md0 $A $B 2>&1; expect "assembles with the old superblocks" $?
	same /dev/md0; expect "data unchanged" $?
	stop
}

plain() {
	for l in raid0 linear; do
		mk $l; expect "create $l" $?
		fill /dev/md0; stop
		mdadm --assemble /dev/md0 $A $B 2>&1; expect "assemble $l" $?
		[ "$(cat $S/level)" = $l ]; expect "level is $l" $?
		same /dev/md0; expect "$l data" $?
		stop
		sysfs_members; run_state readonly; expect "$l through sysfs" $?
		same /dev/md0; expect "$l data" $?
		stop
		mdadm --zero-superblock $A $B
	done
}

takeover() {
	mdadm --create /dev/md0 --run --quiet --metadata=1.2 --level=1 \
		--raid-devices=2 --bitmap=internal --assume-clean $A $B
	expect "create raid1 with a bitmap" $?
	fill /dev/md0
	mdadm /dev/md0 --fail $B --remove $B 2>&1
	dmesg -c >/dev/null
	echo "bitmap/location $(cat $S/bitmap/location)"
	sh -c "echo raid0 > $S/level" 2>&1; echo "level write: $?, level now $(cat $S/level)"
	log
	dmesg | grep -q 'cannot takeover array with bitmap'; expect "refused for the bitmap" $?
	[ "$(cat $S/level)" = raid1 ]; expect "still raid1" $?
	same /dev/md0; expect "data" $?
	mdadm --grow /dev/md0 --bitmap=none 2>&1; expect "remove the bitmap" $?
	sh -c "echo raid0 > $S/level" 2>&1; echo "level write: $?, level now $(cat $S/level)"
	[ "$(cat $S/level)" = raid0 ]; expect "raid0 without the bitmap" $?
	same /dev/md0; expect "data" $?
	stop
	mdadm --assemble /dev/md0 --run $A 2>&1; expect "assemble as raid0" $?
	[ "$(cat $S/level)" = raid0 ]; expect "level is raid0" $?
	same /dev/md0; expect "data" $?
	stop
	dmsetup create --noudevsync --noudevrules r0 \
		--table "0 131072 raid raid0 1 128 2 - /dev/ram2 - /dev/ram3"
	expect "dm-raid raid0" $?
	n=/dev/dm-0; fill $n; same $n; expect "dm-raid data" $?
	dmsetup remove --noudevsync --noudevrules r0
}

# The other ways to give an inactive array a bitmap.  What the kernel does
# with them is only shown, except that it must not oops.
other() {
	mk raid0; stop
	dmesg -c >/dev/null
	sysfs_members
	if [ $1 = file ]; then
		dd if=/dev/zero of=/t/bitmap bs=64k count=1 2>/dev/null
		sbtool file /dev/md0 /t/bitmap; echo "status $?"
	else
		ls $S/bitmap
		echo external > $S/bitmap/metadata
		echo 67108864 > $S/bitmap/chunksize
		sh -c "echo +8 > $S/bitmap/location" 2>&1; echo "status $?"
		echo "location $(cat $S/bitmap/location)"
	fi
	run_state readonly; echo "run: $?"
	log
	! dmesg | grep -q 'BUG:\|Oops\|WARNING:'; expect "no oops" $?
}

echo "=== $c, $(uname -r)"
case $c in
plain) plain ;;
takeover) takeover ;;
raid0-sysfs) crafted raid0 sysfs ;;
raid0-mdadm) crafted raid0 mdadm ;;
linear-sysfs) crafted linear sysfs ;;
raid0-0.90) crafted raid0 sysfs ;;
linear-0.90) crafted linear sysfs ;;
linear-mdadm) crafted linear mdadm ;;
bitmap-file) other file ;;
bitmap-location) other location ;;
esac
dmesg | grep -v 'Speculative Return' | grep 'WARNING:\|KASAN: \|UBSAN: \|INFO: \(possible\|task\|rcu\)' && expect "kernel log is clean" 1
echo "CASE-DONE $c fails=$fails"
