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

## RAID5 skewed parity (branch syno-f1)

`patches/0003` adds RAID5 layouts 32 to 35 (`left-symmetric-skew1` to
`-skew4` in mdadm, `mdadm-patches/0001`): left-symmetric with 1 to 4
extra stripes in each rotation that keep parity on the first device, so
SSD members do not all wear out together.  The guest test creates such
an array, writes, checks, fails and rebuilds a member, checks that
reshape and takeover are refused, and reads every member chunk to count
where parity landed, for the new layouts and, as a control, for the six
existing ones.
