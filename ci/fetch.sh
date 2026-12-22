#!/bin/sh
# The mdraid tree does not serve a bare commit: fetch the branch, deepen
# until the pinned base is there.
set -eu
base=$(cat ci/BASE)
git init -q linux
cd linux
git remote add origin https://git.kernel.org/pub/scm/linux/kernel/git/mdraid/linux.git
git fetch -q --depth 1 origin md-7.5
n=0
until git cat-file -e "$base^{commit}" 2>/dev/null; do
	n=$((n + 1)); [ $n -gt 10 ] && { echo "$base not found"; exit 1; }
	git fetch -q --deepen 100 origin md-7.5
done
git checkout -q "$base"
