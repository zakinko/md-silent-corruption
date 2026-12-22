#!/bin/sh
# Static checks of the patch series, run from the top of a kernel tree
# that has the patches applied as commits on top of the base.
#
# For each step of the series (the base, then each patch in turn) the
# objects the patches touch are built with W=123 by gcc and by clang, and with sparse; the
# warnings are counted, and those that are new against the step before
# are printed with line numbers stripped, so that a warning which only
# moved is not reported as new.  checkpatch --strict --codespell runs on
# every patch.
set -u
n=${1:?number of patches}
objs="drivers/scsi/scsi_lib.o drivers/nvme/host/core.o drivers/nvme/host/pci.o drivers/nvme/host/tcp.o drivers/nvme/host/rdma.o drivers/nvme/host/fc.o drivers/nvme/host/apple.o fs/btrfs/bio.o fs/nilfs2/file.o fs/nilfs2/super.o drivers/ata/libata-scsi.o drivers/ata/libata-eh.o drivers/ata/libata-core.o"
out=$PWD/../static
mkdir -p "$out"
rc=0

dict=$(python3 -c 'import codespell_lib, os; print(os.path.join(os.path.dirname(codespell_lib.__file__), "data", "dictionary.txt"))')
i=$n
while [ $i -ge 1 ]; do
	c=$(git rev-parse HEAD~$((i - 1)))
	echo "== checkpatch $(git log -1 --format=%s $c)"
	git format-patch -1 --stdout $c |
		perl scripts/checkpatch.pl --strict --codespell --codespellfile "$dict" - |
		grep -E '^(ERROR|WARNING|CHECK)|^total:' >"$out/checkpatch.$i"
	cat "$out/checkpatch.$i"
	grep -q '^total: 0 errors, 0 warnings, 0 checks' "$out/checkpatch.$i" || rc=1
	i=$((i - 1))
done

build() {	# tag make-args...
	tag=$1; shift
	rm -f $objs
	# one job at a time: with several, the diagnostics of different
	# objects interleave within a line; not silent, so that the CHECK
	# lines show that sparse or smatch did run
	# shellcheck disable=SC2086
	make -k -j1 "$@" $objs >"$out/$tag.log" 2>&1
	case "$*" in *C=2*)
		[ "$(grep -c '^  CHECK ' "$out/$tag.log")" -ge 10 ] ||
			{ echo "CHECKER DID NOT RUN ($tag)"; rc=1; } ;;
	esac
	# a build that stopped early would report no warnings at all
	for o in $objs; do
		[ -f "$o" ] || { echo "NOT BUILT: $o ($tag)"; tail -5 "$out/$tag.log"; rc=1; }
	done
	grep -E 'warning:|error:' "$out/$tag.log" |
		sed -E 's|^(\./)+||' |
		grep -E '^drivers/(md|scsi|nvme|ata)/|^fs/(btrfs|nilfs2)/|^include/|^arch/' |
		sed -E 's/:[0-9]+:[0-9]+:/:/; s/:[0-9]+:/:/; s/^([^ :]+):[0-9]+ /\1: /' |
		sed -E 's/__compiletime_assert_[0-9]+/__compiletime_assert_N/' |
		sort >"$out/$tag.norm"
}

head=$(git rev-parse HEAD)
for cc in gcc clang; do
	if [ $cc = clang ]; then cfg="LLVM=1"; else cfg=""; fi
	make -s $cfg defconfig
	# W=2 and W=3 warn in common headers; with WERROR the build of
	# every object stops at the first of them
	scripts/config -m MD_RAID1 -m MD_RAID10 -m MD_RAID456 -e BLK_DEV_MD -e MD -e BLK_DEV_NVME -e NVME_TCP -e INFINIBAND -e INFINIBAND_ADDR_TRANS -e NVME_RDMA -e NVME_FC -e COMPILE_TEST -e OF -e APPLE_RTKIT -e APPLE_SART -e NVME_APPLE -e BTRFS_FS -e NILFS2_FS -e ATA -e SATA_AHCI -d WERROR
	# shellcheck disable=SC2086
	make -s $cfg olddefconfig
	# shellcheck disable=SC2086
	make -s $cfg -j"$(nproc)" prepare >/dev/null
	i=$n
	prev=
	while [ $i -ge 0 ]; do
		git checkout -q $head~$i
		step=$((n - i))
		for kind in w sparse; do
			if [ $kind = w ]; then
				# shellcheck disable=SC2086
				build $cc-$kind-$step $cfg W=123
			else
				# shellcheck disable=SC2086
				build $cc-$kind-$step $cfg C=2
			fi
			cnt=$(wc -l <"$out/$cc-$kind-$step.norm")
			echo "== $cc $kind step $step ($(git log -1 --format=%s)): $cnt"
			if [ -n "$prev" ]; then
				new=$(comm -13 "$out/$cc-$kind-$prev.norm" "$out/$cc-$kind-$step.norm")
				if [ -n "$new" ]; then
					echo "NEW at step $step:"; echo "$new"; rc=1
				fi
			fi
			grep -E 'error:' "$out/$cc-$kind-$step.log" | grep -v '^\s*$' | head -5
		done
		prev=$step
		i=$((i - 1))
	done
	git checkout -q $head
	make -s mrproper
done

if command -v smatch >/dev/null; then
	make -s defconfig
	scripts/config -m MD_RAID1 -m MD_RAID10 -m MD_RAID456 -e BLK_DEV_MD -e MD -e BLK_DEV_NVME -e NVME_TCP -e INFINIBAND -e INFINIBAND_ADDR_TRANS -e NVME_RDMA -e NVME_FC -e COMPILE_TEST -e OF -e APPLE_RTKIT -e APPLE_SART -e NVME_APPLE -e BTRFS_FS -e NILFS2_FS -e ATA -e SATA_AHCI -d WERROR
	make -s olddefconfig
	make -s -j"$(nproc)" prepare >/dev/null
	for s in 0 $n; do
		git checkout -q $head~$((n - s))
		build smatch-$s C=2 CHECK="smatch -p=kernel"
		echo "== smatch step $s: $(wc -l <"$out/smatch-$s.norm")"
	done
	new=$(comm -13 "$out/smatch-0.norm" "$out/smatch-$n.norm")
	[ -z "$new" ] || { echo "$new" | sed 's/^/NEW smatch: /'; rc=1; }
	git checkout -q $head
fi
exit $rc
