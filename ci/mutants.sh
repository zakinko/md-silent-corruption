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
mk no-copy 's/if (wc_bio_may_change(bio) && /if (wc_bio_may_change(NULL) \&\& /; s/^static bool wc_bio_may_change(struct bio \*bio)$/&\n{ return false; }\nstatic bool __maybe_unused wc_unused(struct bio *bio)/'
mk no-overlap 's/^		other->unknown = true;$/		continue;/'
mk no-seq 's/ || (s32)(e->seq - io->seq) > 0)/)/'
