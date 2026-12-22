# DRBD across two "nodes" in one kernel, each a raid0 of two disks.
echo "--- drbd: $(head -1 /proc/drbd)"
ip link set lo up
A=ipv4:127.0.0.1:7788 B=ipv4:127.0.0.2:7788
dstate() { drbdsetup dstate $1 2>/dev/null; }
wait_sync() {
	local s n=0
	while :; do
		s=$(grep '^ 0:' /proc/drbd)
		case $s in *cs:Connected*ds:UpToDate/UpToDate*) return 0 ;; esac
		n=$((n + 1)); [ $n -gt 60 ] && { echo "not in sync: $s"; cat /proc/drbd; return 1; }
		sleep 1
	done
}
conn() {
	drbdsetup connect r0 $A $B --protocol=C --verify-alg=crc32c &&
	drbdsetup connect r1 $B $A --protocol=C --verify-alg=crc32c
}
disconn() { drbdsetup disconnect $A $B; drbdsetup disconnect $B $A 2>/dev/null; sleep 1; }
wait_verify() {
	local n=0; sleep 1
	while grep -q 'cs:Verify' /proc/drbd; do
		n=$((n + 1)); [ $n -gt 60 ] && { expect "drbd verify ends" 1; return; }; sleep 1
	done
}
oos() { grep -A1 '^ *0: ' /proc/drbd | grep -o 'oos:[0-9]*'; }
drbd_up() {	# with|without on-io-error
	local n
	wipe a b c d
	stack $1 a b; mdc /dev/md10 -l0 -n2 -c64
	m=; stack $1 c d; mdc /dev/md11 -l0 -n2 -c64
	for n in 0 1; do
		drbdmeta --force $n v08 /dev/md1$n internal create-md >/dev/null 2>/t/err || { cat /t/err; return 1; }
		drbdsetup new-resource r$n &&
		drbdsetup new-minor r$n $n 0 &&
		drbdsetup attach $n /dev/md1$n /dev/md1$n internal --on-io-error=$2 --c-plan-ahead=0 --resync-rate=200M || return 1
	done
	conn || return 1
	sleep 1
	drbdsetup primary 0 --force || return 1
	wait_sync
}
drbd_down() {
	drbdsetup down r0; drbdsetup down r1
	mds /dev/md10; mds /dev/md11
	unstack a b c d
}
drbd_case() {	# with|without on-io-error disk
	local i n bad t="$1 the layer, on-io-error=$2, disk $3"
	echo "--- drbd over raid0, $t corrupts"
	drbd_up $1 $2 || { expect "drbd set up" 1; dmesg | tail -20; drbd_down; return; }
	ddw /t/p1 /dev/drbd0 bs=1M
	fk $3 corrupt; ddw /t/p2 /dev/drbd0 bs=1M; fk $3 good
	if [ $3 = a ]; then	# the side that is read
		bad=$(differ /dev/drbd0 /t/p2)
		echo "RESULT drbd $t: bytes wrong when read: $bad; $(oos), dstate $(dstate 0)"
		if [ $1 = with ]; then is "drbd $t: reads return the right data" "$bad" -eq 0
		else is "drbd $t: reads return wrong data" "$bad" -gt 0; fi
	fi
	if [ $2 = pass_on ] && [ $1 = with ]; then
		drbdsetup verify 0; wait_verify
		echo "RESULT drbd $t: after verify: $(oos), dstate $(dstate 0)"
		disconn; conn; sleep 1; wait_sync; expect "drbd $t: resync" $?
		for i in a b c d; do verify wc$i; done
		echo "status: $(dms status wc$3)"
		is "drbd $t: found" "$(stat wc$3 mismatch)" -gt 0
		is "drbd $t: nothing bad after resync" "$(stat wc$3 bad)" -eq 0
		echo "RESULT drbd $t: after resync $(oos), dstate $(dstate 0)"
	fi
	drbdsetup secondary 0
	if [ $2 = pass_on ]; then
		disconn
		for n in 0 1; do
			drbdsetup primary $n --force
			bad=$(differ /dev/drbd$n /t/p2)
			echo "RESULT drbd $t: node $n alone: bytes wrong $bad"
			[ $1 = with ] && is "drbd $t: node $n alone holds the right data" "$bad" -eq 0
			drbdsetup secondary $n
		done
	fi
	drbd_down
}
for disk in a c; do
	drbd_case without pass_on $disk
	drbd_case with pass_on $disk
done
drbd_case with detach a
