# md-silent-corruption

Patches for Linux md so that a member which returns wrong data without
reporting an error can be located, and a QEMU test that reproduces such a
member with dm-flakey.

This came out of a NAS whose four-way RAID1 system partition had one drive
setting the same bit in every 64 bytes it wrote.  SMART reported the drive
as healthy and no I/O error was ever logged.  `check` raised the array's
`mismatch_cnt`, but md had no way to say which of the four copies was the
odd one out, although three of them agreed.

## Layout

- `patches/` — kernel patches, in `git am` order, against the commit in
  `ci/BASE` of the tree named in `ci/BASE_REPO` (mdraid md-7.5).  0001-0003
  are the RAID1 patches of the md-7.5 branch; 0004-0007 are write_verify.
- `control/wv-before-copy/` — the write_verify patches as they were before
  sampled writes were given a private copy, kept to show that the test
  catches the difference.
- `ci/` — kernel config fragment, initramfs builder, and the test that runs
  inside the guest.
- `.github/workflows/test.yml` — builds the patched kernel and runs the test
  under QEMU with KVM.

## Test cases

- four-way mirror, no corruption: every counter stays at zero.
- four-way mirror, one member corrupting writes: only that member is
  charged, and the log names it.
- two-way mirror, one member corrupting writes: both members are charged,
  since there is no majority.
- four-way mirror, first member corrupting writes, then `repair`: every
  member ends up with the correct data.
- `md/write_verify` (patches 4 and 5) on a two-way mirror: with it off,
  nothing is charged; with it on and no corruption, nothing is charged;
  with it on (every write, and 1 in 4) and one member corrupting writes,
  that member alone is charged as the data is written, without a check;
  the same with the corrupting member write-mostly under write-behind.
- `md/write_verify` (patches 6 and 7) on RAID10 (near 2 on two disks,
  near 3 on three), RAID5 (with and without `skip_copy`) and RAID6 on
  four disks: the corrupting member alone is charged on write; off, or
  without corruption, nothing is.
- `md/write_verify` on RAID1, RAID10 and RAID5 while the writer keeps
  changing its O_DIRECT buffer (`ci/flipw.c`): no member is charged.

The kernel is built with KASAN, and a case fails if the kernel log shows
a KASAN report, a BUG or a WARNING.
