#!/bin/sh
# Copies of the module with one safeguard removed each.
# Usage: mutants.sh <module dir> <output dir>
set -eu
src=$1 out=$2
mk() {	# name sed-expression
	mkdir -p "$out/$1"; cp "$src/Makefile" "$out/$1/"
	sed "$2" "$src/dm-write-check.c" > "$out/$1/dm-write-check.c"
	! cmp -s "$src/dm-write-check.c" "$out/$1/dm-write-check.c" ||
		{ echo "mutant $1 is no different"; exit 1; }
}
mkdir -p "$out/good"; cp "$src/Makefile" "$src/dm-write-check.c" "$out/good/"
mk no-copy 's/^	if (!wc_copy_bio(io, bio, gfp))$/	if (0 \&\& !wc_copy_bio(io, bio, gfp))/'
# what the first version did: trust the pages the kernel allocated itself
mk no-kernel-copy 's/^	if (!wc_copy_bio(io, bio, gfp))$/	if (wc_page_may_change(bio_page(bio)) \&\& !wc_copy_bio(io, bio, gfp))/'
mk no-overlap 's/^		other->unknown = true;$/		continue;/'
mk no-seq 's/^		if (wc_state(e) != WC_BAD && (s32)(e->seq - io->seq) > 0)$/		if (0)/'
