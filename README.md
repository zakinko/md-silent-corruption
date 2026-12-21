# md-silent-corruption: raid1/raid10, max_read_errors on the last copy

Branch `raid1-10-max-read-errors`.  One kernel patch in `patches/`, in
`git am` order against the commit in `ci/BASE` (mdraid md-7.5).

A raid1/raid10 read error on the last copy is returned upwards when the
read completes.  If another member is failed before the error is
handled, as when two members fail reads at once, the error reaches
exceed_read_errors() on what is now the last copy, and md_error() then
sets MD_BROKEN: the array stops taking writes.  The patch keeps such a
member and records the range as a bad block, as raid5 does.

## Test cases (`ci/guest-test.sh`)

- raid1-redundant, raid10-redundant: one dm-dust member fails reads at 8
  places, max_read_errors is 4; the member is failed once past it, as
  before.
- raid1-two-failing, raid10-two-failing: both copies fail reads at the
  same 32 places, max_read_errors is 0, 32 reads at once.  One member is
  failed; the other is kept with bad blocks, and the array still takes
  writes.

The `without-fix` leg runs the base unpatched and expects the
two-failing items about the kept member to fail.  The static job (W=123
gcc/clang, sparse, smatch, checkpatch --strict --codespell) runs on
`workflow_dispatch`.
