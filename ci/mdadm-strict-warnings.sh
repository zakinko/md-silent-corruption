#!/bin/sh
# Compare strict warnings between two mdadm trees, in the files a patch
# touches.  Fails when an object does not build or is missing, which the
# old inline step in the mdadm-* workflows did not: it piped make into
# grep, so a failed build looked like "no new warnings", and its comm ran
# without LC_ALL=C and could print nothing for a real difference.
#
# usage: mdadm-strict-warnings.sh BASE_TREE FIX_TREE file.c...
#   objects are file.o; a file missing from BASE is compiled in FIX only.
# 2026-12-22
set -u
base=$1 fix=$2; shift 2
X="-Wall -Wextra -Wno-unused-parameter -Wshadow -Wconversion -Wsign-conversion -Wcast-qual -Wformat=2 -Wnull-dereference -Wduplicated-cond -Wlogical-op -Wimplicit-fallthrough"
XC="-Wall -Wextra -Wno-unused-parameter -Wshadow -Wconversion -Wsign-conversion -Wcast-qual -Wformat=2 -Wnull-dereference -Wimplicit-fallthrough -Wunreachable-code"
pat=$(printf '%s\n' "$@" | sed 's/\.c$//; s/\./\\./g' | paste -sd'|' -)
fail=0
for t in "$base" "$fix"; do
	tag=$(basename "$t")
	for cc in gcc clang; do
		if [ $cc = gcc ]; then f="$X"; else f="$XC"; fi
		objs=
		for c in "$@"; do [ -f "$t/$c" ] && objs="$objs ${c%.c}.o"; done
		make -C "$t" clean >/dev/null 2>&1 || true
		# no -j: parallel compilers interleave stderr mid-line, and the
		# counts then change from run to run
		if ! make -C "$t" CC=$cc CWFLAGS="$f" $objs > "sw-log-$tag-$cc.txt" 2>&1; then
			echo "BUILD FAILED: $t $cc"; tail -30 "sw-log-$tag-$cc.txt"; fail=1
		fi
		for o in $objs; do [ -f "$t/$o" ] || { echo "MISSING $t/$o ($cc)"; fail=1; }; done
		grep -E "($pat)\.c:[0-9]+:[0-9]+: (warning|error)" "sw-log-$tag-$cc.txt" > "sw-raw-$tag-$cc.txt" || true
		sed -E 's/:[0-9]+:[0-9]+:/:/' "sw-raw-$tag-$cc.txt" | LC_ALL=C sort > "sw-w-$tag-$cc.txt"
		echo "$tag $cc: $(wc -l < "sw-w-$tag-$cc.txt") warnings in $*"
	done
done
b=$(basename "$base") x=$(basename "$fix")
for cc in gcc clang; do
	echo "== $cc: warnings in $x that $b does not have (by file: message)"
	LC_ALL=C comm -13 "sw-w-$b-$cc.txt" "sw-w-$x-$cc.txt"
	echo "== $cc: all warnings in $x, with lines"
	cat "sw-raw-$x-$cc.txt"
done
exit $fail
