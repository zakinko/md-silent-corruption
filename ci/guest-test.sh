#!/bin/sh
# Runs inside the QEMU guest as part of /init.  Seven zeroed virtio
# disks: vda, vdc, vdd, vde are 64 MiB, vdb and vdf 40 MiB, vdg 24 MiB.
#
# The parity-last-disk layout (40) makes each data device one column of
# the array.  Each column gets a block device of its own from md/columns
# and dm-linear, and a filesystem of its own.

fails=0

expect() {	# description condition-result
	if [ "$2" = 0 ]; then
		echo "PASS: $1"
	else
		echo "FAIL: $1"
		fails=$((fails + 1))
	fi
}

ok() { [ "$@" ]; echo $?; }

wait_idle() {	# md
	sleep 2
	n=0
	while [ "$(cat /sys/block/$1/md/sync_action)" != idle ]; do
		n=$((n + 1))
		[ $n -gt 600 ] && { echo "TIMEOUT waiting for $1"; return 1; }
		sleep 1
	done
}

check_array() {	# md
	echo check > /sys/block/$1/md/sync_action
	wait_idle $1 &&
		[ "$(cat /sys/block/$1/md/last_sync_action)" = check ]
}

wipe() {
	for d in "$@"; do
		dd if=/dev/zero of=$d bs=1M count=4 2>/dev/null
		mdadm --zero-superblock $d 2>/dev/null
	done
}

reads() {	# disk: read requests completed
	set -- $(cat /sys/block/$1/stat)
	echo $1
}

# dm-linear device per column, named col0, col1, ...
map_columns() {	# md
	i=0
	while read -r start len; do
		dmsetup create --noudevsync col$i \
			--table "0 $len linear /dev/$1 $start" || return 1
		i=$((i + 1))
	done < /sys/block/$1/md/columns
}

unmap_columns() {
	for i in 0 1 2; do
		dmsetup remove --noudevsync col$i 2>/dev/null
	done
}

dm_node() {	# name -> dm-N
	for d in /sys/block/dm-*; do
		[ "$(cat $d/dm/name)" = "$1" ] && { echo "${d##*/}"; return; }
	done
}

fill() {	# column-index: filesystem with one file of its own
	mke2fs -q /dev/$(dm_node col$1) >/dev/null 2>&1 || return 1
	mkdir -p /mnt/c$1
	mount -t ext2 /dev/$(dm_node col$1) /mnt/c$1 || return 1
	dd if=/dev/urandom of=/mnt/c$1/f bs=64k count=64 2>/dev/null
	md5sum < /mnt/c$1/f | cut -d" " -f1 > /run/sum$1
	umount /mnt/c$1
}

verify() {	# column-index: file reads back
	mount -t ext2 -o ro /dev/$(dm_node col$1) /mnt/c$1 2>/dev/null || return 1
	echo 3 > /proc/sys/vm/drop_caches
	s=$(md5sum < /mnt/c$1/f | cut -d" " -f1)
	umount /mnt/c$1
	[ "$s" = "$(cat /run/sum$1)" ]
}

whole_case() {	# level
	lvl=$1
	if [ $lvl = 5 ]; then
		members="/dev/vda /dev/vdb /dev/vdc" spare=/dev/vdd n=3
	else
		members="/dev/vda /dev/vdb /dev/vdc /dev/vdd" spare=/dev/vde n=4
	fi
	name=raid$lvl
	echo "=== $name parity-last-disk: $members"
	mdadm --create /dev/md0 --run --quiet --level=$lvl --raid-devices=$n \
		--layout=parity-last-disk --chunk=64 --metadata=1.2 \
		--bitmap=internal $members ||
		{ expect "$name: create with a short data member" 1; return; }
	wait_idle md0
	expect "$name: md/layout is 40" $(ok "$(cat /sys/block/md0/md/layout)" = 40)
	expect "$name: --detail names the layout" \
		$(mdadm --detail /dev/md0 | grep -q "Layout : parity-last-disk"; echo $?)
	comp=$(($(cat /sys/block/md0/md/component_size) * 2))
	cat /sys/block/md0/md/columns | sed 's/^/  column /'
	set -- $(sed -n 2p /sys/block/md0/md/columns)
	short=$2
	off=$(cat /sys/block/md0/md/dev-vdb/offset)
	want=$((($(cat /sys/block/vdb/size) - off) / 128 * 128))
	expect "$name: column 0 is full size" \
		$(ok "$(sed -n 1p /sys/block/md0/md/columns)" = "0 $comp")
	expect "$name: column 1 starts one member in and ends with vdb" \
		$(ok "$1 $2" = "$comp $want" -a $want -lt $comp)

	map_columns md0 || { expect "$name: map columns" 1; return; }
	fill 0 && fill 1
	expect "$name: a filesystem on each column" $?
	sync

	# reading one column touches only its own device
	echo 3 > /proc/sys/vm/drop_caches
	for d in vda vdb vdc vdd vde; do eval "r0_$d=$(reads $d)"; done
	dd if=/dev/$(dm_node col1) of=/dev/null bs=64k iflag=direct 2>/dev/null
	for d in vda vdb vdc vdd vde; do
		eval "r_$d=\$((\$(reads $d) - \$r0_$d))"
	done
	echo "  reads while reading column 1: vda=$r_vda vdb=$r_vdb vdc=$r_vdc vdd=$r_vdd vde=$r_vde"
	expect "$name: reading column 1 reads vdb" $(ok $r_vdb -gt 0)
	expect "$name: reading column 1 reads no other device" \
		$(ok $((r_vda + r_vdc + r_vdd + r_vde)) -eq 0)

	# past the end of the short column: zeros, and no writing
	z=$(dd if=/dev/md0 bs=512 skip=$((comp + short)) count=128 2>/dev/null |
		tr -d '\000' | wc -c)
	expect "$name: past the short column reads zeros" $(ok "$z" -eq 0)
	dd if=/dev/urandom of=/dev/md0 bs=512 seek=$((comp + short)) count=8 \
		oflag=direct conv=fsync 2>/dev/null
	expect "$name: past the short column cannot be written" $(ok $? -ne 0)

	if check_array md0; then
		echo "  mismatch_cnt=$(cat /sys/block/md0/md/mismatch_cnt)"
		expect "$name: check finds no mismatch" \
			$(ok "$(cat /sys/block/md0/md/mismatch_cnt)" = 0)
	else
		expect "$name: check completes" 1
	fi

	# no reshape, layout change or resize
	for g in --layout=parity-last --chunk=128 --raid-devices=$((n + 1)); do
		mdadm --grow /dev/md0 $g >/dev/null 2>&1
		expect "$name: mdadm --grow $g is refused" $(ok $? -ne 0)
	done
	for a in layout=5 chunk_size=131072 component_size=32768; do
		(echo ${a#*=} > /sys/block/md0/md/${a%%=*}) 2>/dev/null
		expect "$name: kernel refuses md/${a%%=*} <- ${a#*=}" $(ok $? -ne 0)
	done
	expect "$name: geometry unchanged" \
		$(ok "$(cat /sys/block/md0/md/layout) $(($(cat /sys/block/md0/md/component_size) * 2))" = "40 $comp")

	# a short device cannot take the place of a full column
	mdadm /dev/md0 --fail /dev/vda >/dev/null 2>&1
	expect "$name: column 0 from parity, vda failed" $(verify 0; echo $?)
	expect "$name: column 1 still reads" $(verify 1; echo $?)
	mount -t ext2 /dev/$(dm_node col0) /mnt/c0 &&
		dd if=/dev/urandom of=/mnt/c0/g bs=64k count=16 2>/dev/null &&
		md5sum < /mnt/c0/g | cut -d" " -f1 > /run/sumg && umount /mnt/c0
	expect "$name: degraded write to column 0" $?
	mdadm /dev/md0 --remove /dev/vda >/dev/null 2>&1
	unmap_columns
	mdadm /dev/md0 --add $spare >/dev/null 2>&1
	wait_idle md0
	expect "$name: rebuild onto $spare completes" \
		$(ok "$(cat /sys/block/md0/md/degraded)" = 0)
	if check_array md0; then
		expect "$name: check after rebuild finds no mismatch" \
			$(ok "$(cat /sys/block/md0/md/mismatch_cnt)" = 0)
	else
		expect "$name: check after rebuild completes" 1
	fi
	map_columns md0
	mount -t ext2 -o ro /dev/$(dm_node col0) /mnt/c0 2>/dev/null &&
		s=$(md5sum < /mnt/c0/g | cut -d" " -f1) && umount /mnt/c0
	expect "$name: degraded write survives the rebuild" $(ok "$s" = "$(cat /run/sumg)")
	# lose another member, so that column 0 is read through the rebuilt one
	mdadm /dev/md0 --fail /dev/vdc >/dev/null 2>&1
	expect "$name: column 0 through the rebuilt $spare" $(verify 0; echo $?)
	expect "$name: column 1 after it all" $(verify 1; echo $?)

	mdadm /dev/md0 --re-add /dev/vdc >/dev/null 2>&1 ||
		mdadm /dev/md0 --add /dev/vdc >/dev/null 2>&1
	wait_idle md0
	unmap_columns
	mdadm --stop /dev/md0 >/dev/null 2>&1

	# the column is the member: with md stopped, its filesystem mounts
	# from vdb alone
	dmsetup create --noudevsync raw --table "0 $short linear /dev/vdb $off"
	mkdir -p /mnt/raw
	s=
	mount -t ext2 -o ro /dev/$(dm_node raw) /mnt/raw &&
		s=$(md5sum < /mnt/raw/f | cut -d" " -f1) && umount /mnt/raw
	expect "$name: column 1 reads straight off vdb, without md" \
		$(ok "$s" = "$(cat /run/sum1)")
	dmsetup remove --noudevsync raw

	# negative control: change column 1 behind md's back, and check
	# must see it
	dd if=/dev/urandom of=/dev/vdb bs=512 seek=$((off + 2048)) count=8 \
		conv=notrunc,fsync 2>/dev/null
	if [ $lvl = 5 ]; then
		members="$spare /dev/vdb /dev/vdc"
	else
		members="$spare /dev/vdb /dev/vdc /dev/vdd"
	fi
	mdadm --assemble /dev/md0 $members >/dev/null 2>&1
	expect "$name: assembles with the short member" \
		$(ok "$(cat /sys/block/md0/md/layout 2>/dev/null)" = 40)
	if check_array md0; then
		expect "$name: control: check sees a column changed under md" \
			$(ok "$(cat /sys/block/md0/md/mismatch_cnt)" -gt 0)
	else
		expect "$name: control: check completes" 1
	fi

	unmap_columns
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd /dev/vde /dev/vdf /dev/vdg
	rm -f /run/sum*
}

# negative control: parity-last stripes, so the same read touches both
# data devices; the read counting can tell the layouts apart
control_case() {
	echo "=== control parity-last"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--layout=parity-last --chunk=64 --metadata=1.2 --bitmap=none \
		--assume-clean /dev/vda /dev/vdc /dev/vdd ||
		{ expect "control: create" 1; return; }
	expect "control: md/columns is empty" \
		$(ok -z "$(cat /sys/block/md0/md/columns)")
	echo 3 > /proc/sys/vm/drop_caches
	a=$(reads vda) c=$(reads vdc)
	dd if=/dev/md0 of=/dev/null bs=64k count=16 iflag=direct 2>/dev/null
	a=$(($(reads vda) - a)) c=$(($(reads vdc) - c))
	echo "  reads of the first 1 MiB: vda=$a vdc=$c"
	expect "control: parity-last reads both data devices" $(ok $a -gt 0 -a $c -gt 0)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdc /dev/vdd
	# and the short member still sets the size of every member
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--layout=parity-last --chunk=64 --metadata=1.2 --bitmap=none \
		--assume-clean /dev/vda /dev/vdb /dev/vdc >/dev/null 2>&1
	off=$(cat /sys/block/md0/md/dev-vdb/offset)
	comp=$(($(cat /sys/block/md0/md/component_size) * 2))
	expect "control: parity-last is cut to the short member" \
		$(ok $comp -le $(($(cat /sys/block/vdb/size) - off)))
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd /dev/vde /dev/vdf /dev/vdg
}

# a short column keeps its length while its device is away, and is
# rebuilt onto a device of the same size; a smaller one is refused
short_case() {
	name=short-replace
	echo "=== $name: lose vdb, restart, rebuild onto vdf"
	mdadm --create /dev/md0 --run --quiet --level=5 --raid-devices=3 \
		--layout=parity-last-disk --chunk=64 --metadata=1.2 \
		--bitmap=internal /dev/vda /dev/vdb /dev/vdc ||
		{ expect "$name: create" 1; return; }
	wait_idle md0
	cols=$(cat /sys/block/md0/md/columns)
	map_columns md0 && fill 1
	expect "$name: a filesystem on column 1" $?
	unmap_columns
	mdadm --examine /dev/vda | grep "Column Sizes" | sed 's/^ */  /'
	expect "$name: --examine shows the column sizes" \
		$(mdadm --examine /dev/vda | grep -q "Column Sizes : $(echo "$cols" |
			while read -r a b; do printf "%s " $b; done)sectors"; echo $?)

	mdadm /dev/md0 --fail /dev/vdb >/dev/null 2>&1
	mdadm /dev/md0 --remove /dev/vdb >/dev/null 2>&1
	mdadm --stop /dev/md0 >/dev/null 2>&1
	mdadm --assemble --run /dev/md0 /dev/vda /dev/vdc >/dev/null 2>&1
	expect "$name: assembles without vdb" \
		$(ok "$(cat /sys/block/md0/md/degraded 2>/dev/null)" = 1)
	expect "$name: column 1 keeps its length with vdb away" \
		$(ok "$(cat /sys/block/md0/md/columns)" = "$cols")

	mdadm /dev/md0 --add /dev/vdg >/dev/null 2>&1
	r=$?
	expect "$name: the smaller vdg is refused" \
		$(ok $r -ne 0 -a ! -e /sys/block/md0/md/dev-vdg)
	mdadm --zero-superblock /dev/vdg 2>/dev/null

	mdadm /dev/md0 --add /dev/vdf >/dev/null 2>&1
	expect "$name: vdf, the size of vdb, is taken" $?
	wait_idle md0
	expect "$name: rebuild onto vdf completes" \
		$(ok "$(cat /sys/block/md0/md/degraded)" = 0 -a \
			"$(cat /sys/block/md0/md/dev-vdf/slot 2>/dev/null)" = 1)
	if check_array md0; then
		expect "$name: check after rebuild finds no mismatch" \
			$(ok "$(cat /sys/block/md0/md/mismatch_cnt)" = 0)
	else
		expect "$name: check after rebuild completes" 1
	fi
	map_columns md0
	expect "$name: column 1 reads back from vdf" $(verify 1; echo $?)
	unmap_columns
	mdadm --stop /dev/md0 >/dev/null 2>&1
	mdadm --assemble /dev/md0 /dev/vda /dev/vdf /dev/vdc >/dev/null 2>&1
	expect "$name: assembles again with vdf" \
		$(ok "$(cat /sys/block/md0/md/degraded 2>/dev/null)" = 0 -a \
			"$(cat /sys/block/md0/md/columns)" = "$cols")
	mdadm --stop /dev/md0 >/dev/null 2>&1

	# a recorded size the array cannot have is refused, not trusted:
	# write 1000 sectors, not a multiple of the chunk, as column 1 on
	# every member and let mdadm sign it
	for d in /dev/vda /dev/vdf /dev/vdc; do
		maxdev=$(od -An -tu4 -j $((4096 + 220)) -N4 $d | tr -d ' ')
		at=$((4096 + (256 + 2 * maxdev + 7) / 8 * 8 + 8))
		printf '\350\003\000\000\000\000\000\000' |
			dd of=$d bs=1 seek=$at conv=notrunc 2>/dev/null
	done
	dmesg -c >/dev/null
	mdadm --assemble --update=resync /dev/md0 /dev/vda /dev/vdf /dev/vdc \
		>/dev/null 2>&1
	expect "$name: a column size off the chunk is refused" \
		$(ok ! -e /sys/block/md0/md/columns -o \
			"$(cat /sys/block/md0/md/array_state 2>/dev/null)" = inactive)
	dmesg | grep "column 1 is out of range" | sed 's/^/  /'
	expect "$name: the kernel names the column" \
		$(dmesg | grep -q "recorded size 1000 of column 1 is out of range"; echo $?)
	mdadm --stop /dev/md0 >/dev/null 2>&1
	wipe /dev/vda /dev/vdb /dev/vdc /dev/vdd /dev/vde /dev/vdf /dev/vdg
	rm -f /run/sum*
}

dmesg -n 4
short_case
whole_case 5
whole_case 6
control_case
echo "--- md log"
dmesg | grep -E "md/raid|md:" | tail -15

if [ $fails -eq 0 ]; then
	echo "RESULT: ALL PASS"
else
	echo "RESULT: $fails FAILED"
fi
