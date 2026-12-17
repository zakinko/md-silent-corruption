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

## This branch: readynas-features

A behaviour found in NETGEAR ReadyNAS OS's md, written again from its
description in the form upstream would take it.

A member failed after a request timed out (`BLK_STS_TIMEOUT`) reads
`faulty,timeout` in its sysfs `state`, on raid1, raid10 and raid5.
Nothing goes to the superblock.

## Test cases

- null_blk members, one failed with an I/O error (badblocks) and one with
  a timeout (`timeout_inject`), on raid1, raid10 and raid5: only the
  timeout reads `timeout`, and the other members stay clean.
- CI also runs with the patch left out, and expects its cases to fail.
