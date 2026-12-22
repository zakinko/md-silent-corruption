#!/bin/sh
# From the top of the kernel tree, the patch being HEAD.  Prints warnings of
# the md objects that are there with the patch and not without it.
set -u
objs="drivers/md/md.o drivers/md/raid0.o drivers/md/md-linear.o"
rc=0; t=$(mktemp -d); new=$(git rev-parse HEAD)
# the clone is shallow and does not have the commit of the Fixes tag
git format-patch -1 --stdout | perl scripts/checkpatch.pl --strict --ignore UNKNOWN_COMMIT_ID - || rc=1
for cc in gcc clang; do
	L=; [ $cc = clang ] && L=LLVM=1
	make -s mrproper; make -s $L defconfig
	scripts/kconfig/merge_config.sh -m .config ../ci/kernel.config >/dev/null
	scripts/config -d WERROR
	make -s $L olddefconfig; make -s $L -j"$(nproc)" prepare >/dev/null
	for how in W=1 W=2 W=3 C=2; do
		for s in old new; do
			[ $s = old ] && git checkout -q "$new~1" || git checkout -q "$new"
			rm -f $objs
			make -k -j1 $L $how $objs > $t/log 2>&1
			for o in $objs; do [ -f $o ] || { echo "NOT BUILT $o"; tail -5 $t/log; rc=1; }; done
			[ $how != C=2 ] || [ "$(grep -c '^  CHECK .*drivers/md/' $t/log)" = 3 ] || { echo "sparse did not run"; head -5 $t/log; rc=1; }
			grep -E '(warning|error):' $t/log | sed -E 's/:[0-9]+(:[0-9]+)?:/:/' | sort > $t/$s
		done
		echo "== $cc $how: $(wc -l < $t/old) without, $(wc -l < $t/new) with; in drivers/md $(grep -c '^drivers/md' $t/old), $(grep -c '^drivers/md' $t/new)"
		comm -13 $t/old $t/new > $t/d
		[ -s $t/d ] && { echo NEW; cat $t/d; rc=1; }
	done
done
exit $rc
