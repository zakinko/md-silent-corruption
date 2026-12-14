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
- raid5, two members with bad blocks over the same stripe, and a rebuild
  that reaches a stripe it cannot reconstruct: with `lost_stripe_readonly`
  set, `stripe_lost` is set, writes are refused and recovery is frozen;
  with it clear, nothing changes.
- raid5 under `mdadm --monitor` with `POLICY badblocks=replace`: a member
  that gains bad blocks is reported, replaced from a spare or failed; two
  members with bad blocks and no spare stop writes; a member that gains
  bad blocks during a rebuild is failed onto the spare left after it.
  Without the policy, only the event.  The `without-mdadm-badblocks` job
  shows these cases fail with mdadm lacking the patch.
