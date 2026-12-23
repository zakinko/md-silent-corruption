#!/bin/sh
# Runs in the guest: guest.sh <case>, the case being delay-<ms>.
c=$1 ms=${1#delay-} C=/sys/kernel/config/nullb S=/sys/block/md0/md
D="/dev/nullb0 /dev/nullb1 /dev/nullb2"
rounds=${rounds:-60} none=0 one=0 two=0 odd=0
mount -t configfs configfs /sys/kernel/config 2>/dev/null
echo "=== $c, $(uname -r), $(nproc) CPUs"
for i in 0 1 2; do
	d=$C/nullb$i; mkdir $d
	for a in size=64 blocksize=512 memory_backed=1 queue_mode=2 submit_queues=4 \
		irqmode=2 completion_nsec=50000 power=1; do
		echo ${a#*=} > $d/${a%=*} || echo "SETUP-FAILED $a"
	done
done
ls -l /dev/nullb*
echo $ms > /sys/module/raid456/parameters/error_delay
r=0
while [ $r -lt $rounds ]; do
	r=$((r + 1))
	mdadm --zero-superblock $D 2>/dev/null
	mdadm --create /dev/md0 --run --quiet --assume-clean --metadata=1.2 --bitmap=none \
		--level=5 --chunk=64 --raid-devices=3 $D 2>&1 | grep -v '^mdadm: array'
	[ "$(cat $S/degraded)" = 0 ] || { echo "SETUP-FAILED round $r"; break; }
	echo 4 > $S/group_thread_cnt; echo 32 > $S/stripe_cache_size
	o=$(cat $S/dev-nullb0/offset)
	for i in 0 1; do echo "+$o-$((o + 32767))" > $C/nullb$i/badblocks; done
	dmesg -c > /dev/null
	bad=$(readers /dev/md0 64 96)
	sleep 0.2
	f=0; for i in 0 1 2; do
		case $(cat $S/dev-nullb$i/state 2>/dev/null) in *faulty*) f=$((f + 1)) ;; esac
	done
	k=$(dmesg | grep -c 'Disk failure on')
	b=$(dmesg | grep -c 'Cannot continue operation')
	echo "round $r: $bad reads failed, $f faulty, $k failures logged, broken $b, bad blocks $(cat $S/dev-nullb0/bad_blocks $S/dev-nullb1/bad_blocks 2>/dev/null | wc -l)"
	case $f in 0) none=$((none + 1)) ;; 1) one=$((one + 1)) ;; *) two=$((two + 1)) ;; esac
	if [ $r = 1 ] || [ $f$two = 21 ]; then echo "--- dmesg"; dmesg | grep -v 'read error' | head -30; echo "---"; fi
	dmesg | grep 'BUG:\|WARNING:\|INFO: ' && odd=1
	mdadm --stop /dev/md0 2>&1 | grep -v '^mdadm: stopped'
	for i in 0 1; do echo "-$o-$((o + 32767))" > $C/nullb$i/badblocks; done
done
echo "CASE-DONE $c rounds=$r none=$none one=$one two=$two odd=$odd"
