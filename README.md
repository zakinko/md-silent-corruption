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

## This branch: unraid-layout

A RAID5/RAID6 layout (40, `parity-last-disk` in mdadm) in which each data
device is one whole column of the array, with parity on the last devices,
so that each data device can carry a filesystem of its own, as Unraid
arrays do.  Data devices may be smaller than the rest; the tail of a short
column is zero.  `md/columns` lists the columns; the test maps each one
with dm-linear.  `mdadm-patches/` holds the mdadm side, against the
commit in `ci/MDADM_BASE`.

## Test cases

For RAID5 (vda, short vdb, parity vdc) and RAID6 (Q on vdd):

- create with a short data member; md/columns gives both columns.
- an ext2 filesystem on each column; column 1 also mounts straight off
  vdb without md.
- reading column 1 reads vdb and no other device (`/sys/block/*/stat`).
- past the short column: zeros on read, error on write.
- check finds no mismatch; reshape, layout change and resize are refused.
- fail vda, read and write column 0 from parity, rebuild onto a spare,
  check again, read through the rebuilt member.
- a short column keeps its recorded length while its device is away
  (lose vdb, restart degraded); a smaller disk is refused, a disk of
  vdb's size is taken and rebuilt, and check passes.  The
  `without-column-sizes` job runs this with only the first patch and
  expects it to fail.
- control: changing column 1 under md makes check count a mismatch;
  `parity-last` stripes a read over both data devices and is cut to the
  short member.
