#!/bin/bash
# Take each guard in cache.c out again: the section of cache-fake-ata.sh that
# tests it must then fail.
# usage: cache-mutations.sh FIX_TREE cache-fake-ata.sh cache-fake-ata.so
fix=$1 t=$(realpath $2) so=$(realpath $3) bad=
# m <section> <what> <sed expression>...
m() {
	sec=$1 what=$2; shift 2
	rm -rf mut; cp -a $fix mut
	for e in "$@"; do
		cp mut/cache.c mut/cache.c.orig
		sed -i "$e" mut/cache.c
		if cmp -s mut/cache.c mut/cache.c.orig; then
			echo "$sec: sed changed nothing: $e"; bad="$bad $sec"; return
		fi
	done
	make -C mut -j4 mdadm mdmon > mut.log 2>&1 ||
		{ echo "$sec: build failed"; tail -5 mut.log; bad="$bad $sec"; return; }
	if sudo env ONLY=$sec timeout 300 bash $t $PWD/mut/mdadm $so > mut-$sec.log 2>&1; then
		echo "$sec: still passes, $what"; bad="$bad $sec"
	elif ! grep -q '^FAIL' mut-$sec.log; then
		echo "$sec: did not get to the end, $what"; tail -5 mut-$sec.log; bad="$bad $sec"
	else
		echo "$sec: ok, $what: $(grep -m1 ^FAIL mut-$sec.log)"
	fi
	for md in 9 10 126 127; do sudo mut/mdadm -S /dev/md$md 2>/dev/null; done
	sudo udevadm settle
	sudo rmmod scsi_debug 2>/dev/null
}
needs='s/^	    !strstr(val, "in_sync") \&\& !strstr(val, "journal"))/	    0)/'
m failturn "a failed write is not waited for" 's/^	if (how == CACHE_MONITOR) {/	if (how == CACHE_MONITOR \&\& !err) {/'
m turn "no disk waits for another" 's/} else if (cache_last) {/} else if (cache_last \&\& 0) {/'
m twoarrays "a turn for each array" 's/} else if (cache_last) {/} else if (cache_last \&\& strcmp(cache_last_dev, cache_report_dev) == 0) {/'
m joinwait "a member that waits is not come back to" 's/done = cache_last_mute;/done = true;/'
m joinstandby "a member that joins in standby is not come back to" 's/return cd->handled != 0;/return true;/'
m joinearly "a member being rebuilt counts as needed" "$needs"
m event "no time between two writes" 's/^\(#define CACHE_SETTLE_SECS	*\)5/\10/'
m eh "error handling is not waited for" 's/disk_host_recovering(sysdir) \&\&/(disk_host_recovering(sysdir) \&\& 0) \&\&/' 's/disk_answers(sysdir)) {/disk_answers(sysdir) || 1) {/'
m mute "the disk is not asked after its write" 's/disk_answers(sysdir)) {/disk_answers(sysdir) || 1) {/'
m notready "NOT READY is no answer" 's/^		if (n == -1 \&\& key != SENSE_ILLEGAL_REQUEST)$/		if (0)/' 's/return n != -2;/return n >= 0 || key == SENSE_ILLEGAL_REQUEST;/'
m atamute "ABORTED COMMAND from libata is an answer" 's/^		if (n == -1 \&\& key != SENSE_ILLEGAL_REQUEST)$/		if (0)/'
m gone "a member whose disk is gone counts" 's,md/%s/block/dev",md/%s/state",'
m once "a mute disk is waited for with --oneshot" 's/cache_waiting |= !cache_last_mute;/cache_waiting = true;/'
m once "a disk is handled again in one run" 's/ \&\& !(cache_oneshot \&\& cd->handled)) {/) {/'
m suspended "a suspended disk is woken" 's/if (how == CACHE_MONITOR \&\& disk_suspended(sysdir)) {/if (how == CACHE_MONITOR \&\& disk_suspended(sysdir) \&\& 0) {/'
m lastwins "the first line wins" 's/if (\*write_cache < 0)/if (1)/'
m container "a volume goes by the map file" 's/cache_external(devnm) == CACHE_SUBARRAY)/0)/'
m noread "superblocks are read for lines by name" 's/for (cr = cache_rules; cr \&\& !cr->uuid_set; cr = cr->next)/for (cr = cache_rules; 0; cr = cr->next)/'
m rfail "an unreadable superblock is read every pass" 's/|| cache_pass_now < ca->read_at)/|| 0)/'
m badblock "unrecorded bad blocks make a member faulty" 's/return strstr(state, "faulty") \&\& !strstr(state, "in_sync");/return strstr(state, "faulty") != NULL;/'
m held "the redundancy warning is not limited" 's/cache_daily(cd, CACHE_DAILY_HELD)/1/'
m raid5lost "redundancy is not asked for" 's/if (disk_holders(sysdir, holder_needs)) {/if (disk_holders(sysdir, holder_needs) \&\& 0) {/'
m probe "a mute disk is asked at every check" 's/if (cd->mute >= CACHE_TRIES \&\& cache_pass_now < cd->ask_at)/if (0)/'
echo "failed:$bad"
[ -z "$bad" ]
