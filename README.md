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
- multi-zone RAID0 with an explicit layout: a superblock rewrite by the
  kernel keeps MD_FEATURE_RAID0_LAYOUT, and the array assembles again.
- two RAID1 arrays on partitions of the same disks: the check queued
  behind the other reads `check=DELAYED` in /proc/mdstat.
- RAID10 near and far: serialize_policy is off by default, can be
  switched on, and overlapping writes from several writers finish with
  the copies equal.
