# dm-write-check

A device-mapper target that remembers the CRC-32C of what is written, in
memory only, and compares it with what the disk returns.  A prototype.

- `module/` the target, built out of tree against the commit in `ci/BASE`
- `ci/` a QEMU guest that corrupts disks below RAID5, RAID1 and DRBD, looks
  for false alarms, and compares the speed with dm-integrity

Nothing runs on push; start the `test` workflow by hand with `jobs` set to
`compile`, `check`, `speed` or `all`.
