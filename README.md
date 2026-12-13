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
- events (patches 0003-0005), each checked by waiting on the sysfs file
  with `ci/sysfs-wait.c`, since busybox cannot poll for sysfs events:
  - a read error on a RAID1 member (dm-dust) that md corrects raises an
    event on `dev-*/errors`, and the block trace names the device and
    sector; a clean read raises none.
  - a write error on a member with 1.2 metadata records a bad block and
    raises an event on `dev-*/bad_blocks`; a good write raises none.
  - `last_sync_result` reads `completed` after a check, `interrupted`
    after a check frozen half way, `completed,replacement` after
    `want_replacement`, and `completed` after a rebuild onto a spare.

The `without-repair-fix` and `without-events` jobs leave patches out and
require the corresponding checks to fail.
