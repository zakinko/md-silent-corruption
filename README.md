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
  `ci/BASE`.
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
- RAID5, one member failed, a second one unreadable on 256 KiB:
  - with a bad block log, the reader gets an error for the stripes on
    the bad range and the rest reads back (before a2aa0cff131d in md-7.5
    the read loops for ever), and the array stays writable;
  - the same with `md/rescue` set: the array becomes read-only;
  - without one, the member is failed and the array loses what it
    could still have read (negative control, today's behaviour);
  - without one and with `md/rescue` set, the member is kept for reads
    only: the rest reads back, writes are refused and a check changes
    nothing.
- RAID5 at its limit, a member whose writes fail on 256 KiB that is then
  written over: without a bad block log the member is failed, with
  `md/rescue` set or not, and nothing reads back wrong; with one the
  failed write is recorded and the member stays.
- RAID5 with nothing missing, a member that cannot read 256 KiB but can
  write it: the rewrite does not read back, a bad block is recorded and
  the member stays, with `md/rescue` set or not.
- RAID5 at its limit with `md/rescue` set, a member whose superblock or
  PPL write fails: the member is failed, as after a data write error.
- RAID5 rebuilding onto a spare when it breaks with `md/rescue` set: the
  rebuild does not go on from the member kept for reads.
- raid5 and raid6, one member (dm-dust) failing reads at a few places
  that a rewrite clears, with max_read_errors at 4: a check corrects
  eight such places and the member stays, since only normal reads are
  counted; normal reads over four keep it, over eight fail it; on a
  read-only array nothing is rewritten and nothing is counted.
- RAID5 at its limit with `md/rescue` set and more read errors than
  max_read_errors: the member is kept and the array is broken.
