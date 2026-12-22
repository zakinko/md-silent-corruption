#!/bin/sh
# The layer next to the bare device and dm-integrity.
. /lib.sh
insmod /mod/good/dm-write-check.ko
mount -t configfs configfs /sys/kernel/config
nb() {	# name mbps irqmode nsec
	local c=/sys/kernel/config/nullb/$1; mkdir $c
	echo 1024 > $c/size; echo 4096 > $c/blocksize; echo 1 > $c/memory_backed
	echo $3 > $c/irqmode; echo $4 > $c/completion_nsec
	[ $2 = 0 ] || echo $2 > $c/mbps
	echo 1 > $c/power
}
nbdev() { echo "/dev/$(ls -d /sys/block/$1 >/dev/null 2>&1 && echo $1 || echo "nullb$(cat /sys/kernel/config/nullb/$1/index)")"; }
wc_opts="0"
fill() { dd if=/dev/zero of=$1 bs=1M oflag=direct 2>/dev/null; }
busy() { awk '/^cpu /{print $2+$3+$4+$7+$8, $2+$3+$4+$5+$6+$7+$8}' /proc/stat; }
run() {	# label dev
	local p x rw bs qd b0 b1
	for p in write:1M:8 randwrite:4k:32 read:1M:8 randread:4k:32; do
		rw=${p%%:*}; x=${p#*:}; bs=${x%:*}; qd=${x#*:}
		b0=$(busy)
		fio --name=x --filename=$2 --direct=1 --ioengine=libaio --rw=$rw --bs=$bs \
			--iodepth=$qd --time_based --runtime=5 --ramp_time=1 \
			--randrepeat=0 --norandommap --output-format=terse --terse-version=3 \
			--output=/t/o || { expect "fio $1 $rw" 1; tail -5 /t/o; }
		b1=$(busy)
		awk -F';' -v l="$1" -v rw=$rw -v bs=$bs -v b0="$b0" -v b1="$b1" 'NF>50{
			split(b0,a," "); split(b1,b," "); r = (rw ~ /read/)
			printf "SPEED %s %s %s: %.0f MB/s %d iops cpu %.0f%%\n", l, rw, bs,
				(r?$7:$48)/1024, (r?$8:$49), 100*(b[1]-a[1])/(b[2]-a[2])}' /t/o
	done
}
integ() {	# dev mode(J|B) name
	local o
	dd if=/dev/zero of=$1 bs=1M count=1 oflag=direct 2>/dev/null
	integritysetup format -q --no-wipe --integrity crc32c --sector-size 4096 $1 >/dev/null 2>/t/err || cat /t/err
	[ $2 = B ] && o=--integrity-bitmap-mode
	integritysetup open --integrity crc32c $o $1 $3 2>/t/err || { cat /t/err; expect "integrity $2" 1; }
	fill $(node $3)
}
one() {	# label dev
	local x
	fill $2; run "$1 bare" $2
	create wcx "$(wc_table $2)"; fill $(node wcx)
	run "$1 write-check" $(node wcx)
	echo "status $(dms status wcx)"
	is "$1: no false alarm" "$(stat wcx mismatch)" -eq 0
	dms remove wcx
	for x in B J; do integ $2 $x ix; run "$1 integrity-$x" $(node ix); integritysetup close ix; done
}
for i in 0 1 2 3; do nb ssd$i 500 2 50000; done
nb ram 0 1 0
ls /sys/block
for round in 1 2; do
	one ssd500 $(nbdev ssd0)
	one ram $(nbdev ram)
done
one virtio /dev/vda

echo "--- raid5 of three 500 MB/s disks"
n1=$(nbdev ssd1) n2=$(nbdev ssd2) n3=$(nbdev ssd3)
r5() {	# label members
	local l=$1; shift
	mdadm --create /dev/md0 --run --assume-clean -l5 -n3 -c64 --bitmap=none -e1.2 "$@" >/t/err 2>&1 || cat /t/err
	echo 4096 > /sys/block/md0/md/stripe_cache_size
	fill /dev/md0
	run "$l" /dev/md0; mdadm --stop /dev/md0 >/dev/null 2>&1
}
for round in 1 2; do
	for x in $n1 $n2 $n3; do fill $x; done
	r5 "raid5 bare" $n1 $n2 $n3
	for x in $n1 $n2 $n3; do fill $x; done
	create w1 "$(wc_table $n1)"; create w2 "$(wc_table $n2)"; create w3 "$(wc_table $n3)"
	r5 "raid5 write-check" $(node w1) $(node w2) $(node w3)
	for i in 1 2 3; do echo "status $(dms status w$i)"; is "raid5 $i: no false alarm" "$(stat w$i mismatch)" -eq 0; dms remove w$i; done
	for x in B J; do
		integ $n1 $x i1; integ $n2 $x i2; integ $n3 $x i3
		r5 "raid5 integrity-$x" $(node i1) $(node i2) $(node i3)
		for i in 1 2 3; do integritysetup close i$i; done
	done
done
kernel_clean "speed"
[ $fails = 0 ] && echo "RESULT: ALL PASS" || echo "RESULT: $fails FAILED"
