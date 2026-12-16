#!/bin/sh
# Static checks of the patches under review, run before and after them.
#
# ci/REVIEW_PATCHES names how many of the last patches in patches/ are
# under review; "before" is the tree without them.  Every mdadm patch is
# under review.  Warnings are compared by file and message, without line
# numbers, so the new ones are the patches' own.
set -u
top=$PWD
log=$top/static-logs
mkdir -p "$log"
n=$(cat ci/REVIEW_PATCHES)
j=$(nproc)

cd linux
git -c user.name=ci -c user.email=ci@localhost am -q ../patches/*.patch
git tag after
git tag before "HEAD~$n"
git log --oneline before..after
git diff -U0 before after > "$log/kernel.diff"

for p in $(ls ../patches/*.patch | tail -n "$n"); do
	echo "== checkpatch $(basename "$p")"
	perl scripts/checkpatch.pl --strict --codespell \
		--codespellfile="$CODESPELL_DICT" "$p" |
		tee "$log/checkpatch-$(basename "$p").txt" | tail -n 3
done

for cc in gcc clang; do
	o=$top/o-$cc
	mk="make -s O=$o"
	[ $cc = clang ] && mk="$mk LLVM=1"
	git checkout -q before
	$mk allmodconfig >/dev/null
	scripts/config --file "$o/.config" -d WERROR -d OBJTOOL_WERROR \
		-d KCOV -d GCOV_KERNEL -d DEBUG_INFO_BTF
	$mk olddefconfig >/dev/null
	$mk -j"$j" prepare modules_prepare >/dev/null 2>&1
	for rev in before after; do
		git checkout -q $rev
		rm -rf "$o/drivers/md"
		$mk -j"$j" -Otarget W=123 drivers/md/ >/dev/null 2>"$log/$cc-W123-$rev.txt"
		echo "== $cc W=123 $rev: rc=$?"
		$mk -j"$j" -Otarget C=2 CHECK="$top/tools/bin/sparse" drivers/md/ \
			>/dev/null 2>"$log/$cc-sparse-$rev.txt"
		if [ $cc = gcc ]; then
			$mk -j"$j" -Otarget C=2 CHECK="$top/tools/smatch/smatch -p=kernel" \
				drivers/md/ >"$log/smatch-$rev.txt" 2>&1
		fi
	done
done
cd "$top"

cd mdadm
git tag before
git -c user.name=ci -c user.email=ci@localhost am -q ../mdadm-patches/*.patch
git tag after
git diff -U0 before after > "$log/mdadm.diff"
for rev in before after; do
	git checkout -q $rev
	for cc in gcc clang; do
		make -s clean
		make -s -j"$j" -Otarget CC=$cc CXFLAGS="-Wall -Wextra -Wpedantic" \
			mdadm mdmon >/dev/null 2>"$log/mdadm-$cc-$rev.txt"
		make -s clean
		make -s -j"$j" CC=$cc CXFLAGS="-Wall -Wextra -Wpedantic -Werror" \
			mdadm mdmon >/dev/null 2>&1
		echo "== mdadm $cc -Werror -Wpedantic $rev: rc=$?"
	done
	make -s clean
	scan-build --status-bugs -o "$top/scan-$rev" make -s -j"$j" CC=clang \
		mdadm mdmon >"$log/mdadm-scan-build-$rev.txt" 2>&1
	echo "== mdadm scan-build $rev: rc=$?"
done
cd "$top"

python3 ci/warn-diff.py "$log"
