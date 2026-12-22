# Sourced by the guest scripts.  /t is a tmpfs of the guest.
fails=0
# the shell of busybox prefers its own versions of these
for c in dd cmp blkdiscard mke2fs e2fsck dmesg fstrim; do eval "$c() { /bin/$c \"\$@\"; }"; done
fio() { /bin/fio --eta=never "$@"; }
expect() {	# description condition-result
	if [ "$2" = 0 ]; then echo "PASS: $1"
	else echo "FAIL: $1"; fails=$((fails + 1)); fi
}
is() {		# description got op want
	[ "$2" "$3" "$4" ] 2>/dev/null
	expect "$1 ($2 $3 $4)" $?
}
dms() { dmsetup --noudevsync --noudevrules "$@"; }
node() {	# dm name -> /dev/dm-N
	local d
	for d in /sys/block/dm-*; do
		[ "$(cat $d/dm/name)" = "$1" ] && { echo "/dev/${d##*/}"; return; }
	done
}
secs() { cat "/sys/class/block/${1##*/}/size"; }
create() { dms create "$1" --table "$2" || expect "create $1" 1; }
swap() {	# name table
	dms suspend "$1" && dms reload "$1" --table "$2" && dms resume "$1" ||
		expect "swap $1" 1
}
# the "disk": dm-flakey, which can be told to misbehave
fk_table() {	# dev mode
	local n=$(secs "$1")
	case $2 in
	good)	 echo "0 $n flakey $1 0 1 0" ;;
	corrupt) echo "0 $n flakey $1 0 0 1 5 corrupt_bio_byte 100 w 90 0" ;;
	drop)	 echo "0 $n flakey $1 0 0 1 1 drop_writes" ;;
	werror)	 echo "0 $n flakey $1 0 0 1 1 error_writes" ;;
	rrandom) echo "0 $n flakey $1 0 0 1 2 random_read_corrupt 30000000" ;;
	esac
}
fk() { swap "fk$1" "$(fk_table "/dev/vd$1" "$2")"; }
wc_opts="6 max_blocks 65536 verify_delay_ms 2000 idle_ms 100"
wc_table() { local n=$(secs "$1"); echo "0 $n write-check $1 0 $wc_opts"; }
stat() {	# dm name, field
	dms status "$1" | tr ' ' '\n' | grep -A1 "^$2\$" | tail -1
}
verify() { dms message "$1" 0 verify; }
ddw() {		# file dev dd-args
	local i=$1 o=$2; shift 2
	dd if="$i" of="$o" oflag=direct conv=notrunc "$@" 2>/dev/null
}
ddr() {
	local i=$1 o=$2; shift 2
	dd if="$i" of="$o" iflag=direct "$@" 2>/dev/null
}
# bytes of <dev> that differ from <file>
differ() {
	ddr "$1" /t/back bs=1M count=$(($(wc -c < "$2") / 1048576)) ||
		{ echo readerror; return; }
	cmp -l "$2" /t/back 2>/dev/null | wc -l
}
kernel_clean() {
	# drbd takes a mutex and sends after prepare_to_wait() in
	# wait_for_work(), whatever it runs on; known, and shown all the same
	dmesg | grep -A25 'WARNING:.*__might_sleep.*drbd_w_'
	! dmesg | grep -v 'Speculative Return' | grep -v 'WARNING:.*__might_sleep.*drbd_w_' |
		grep -E 'BUG:|WARNING:|INFO: (possible|task|rcu)|KASAN|UBSAN|Oops|soft lockup'
	expect "$1: kernel log is clean" $?
}
md_action() {	# mdN action
	echo "$2" > "/sys/block/$1/md/sync_action"
	sleep 1
	local n=0
	while [ "$(cat "/sys/block/$1/md/sync_action")" != idle ]; do
		n=$((n + 1)); [ $n -gt 120 ] && { expect "$2 on $1 ends" 1; return; }
		sleep 1
	done
}
