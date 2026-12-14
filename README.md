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
- reading one copy (`bio->bi_read_copy`, patches 0004-0006): one member
  of a RAID1, RAID10 and RAID5, and a data member and P of a RAID6,
  corrupt writes.  `ci/readcopy/readcopy.ko` reads sector 0 with each
  copy number, as a file system would after a checksum mismatch:
  - copy 1 returns the corrupted data (negative control), the next copy
    the good data, on RAID6 copy 2 is rebuilt from the bad P and copy 3
    from Q is good;
  - a copy number past `queue/max_read_copies` is refused, as is any
    copy on a plain disk, and on a degraded RAID5;
  - the bad member still holds the bad byte: nothing was written.
