# RAID1 per-device mismatch patches for Linux 5.10 / QNAP QTS 5.2.3

`patches-5.10/` holds the two patches from `../patches/` (written against
torvalds master 09a36f3815fa) rebased onto Linux v5.10.60, the base of
the QNAP QTS 5.2.3 kernel (5.10.60-qnap). Behaviour is the same as the
mainline patches.

## Differences from the mainline patches

- md.c: mainline resets the mismatch counters in `md_sync_max_sectors()`.
  5.10 has no such function; the array-wide counter is reset in
  `md_do_sync()` under `MD_RECOVERY_SYNC` (resync, check and repair).
  The per-device reset is placed next to it, using the `rdev` already
  declared in `md_do_sync()`.
- raid1.c: the code applies unchanged (line offsets only). 5.10's
  `process_checks()` resets each read bio with `bio_reset()` and
  `md_bio_reset_resync_pages()` before the comparison, as mainline does,
  so the page comparison helpers see the same bvec layout.
- Patch 2 applies unchanged on top of the 5.10 patch 1.

## QNAP tree

Both patches apply to QNAP's `src/linux-5.10` with `patch -F0` (no fuzz,
line offsets only). No QNAP-specific context was needed: QNAP's
`process_checks()` is identical to v5.10.60's, and the md.c and md.h
hunks land in parts QNAP did not change.

## Applying

On a v5.10.60 git checkout:

    git am .../qnap/patches-5.10/*.patch

On QNAP's source tree:

    cd src/linux-5.10
    for p in .../qnap/patches-5.10/*.patch; do patch -f -p1 < "$p" </dev/null; done

## CI

`.github/workflows/v5.10.yml` (manual dispatch) builds v5.10.60 with the
patches using Debian bullseye's gcc 10, runs `ci/guest-test.sh` in QEMU
with both patches and with patch 1 alone (where the repair case must
fail), and compiles `drivers/md/md.o` and `raid1.o` in QNAP's tree with
QNAP's kernel configuration.

It also runs when the 5.10 patches or the workflow change on `main`.
Changes under `ci/` do not start it; dispatch it by hand after changing
the guest test.

dm-flakey before Linux 6.5 corrupts write data in the caller's pages,
which raid1 shares between mirrors, so every copy gets the same wrong
byte. On such kernels `ci/guest-test.sh` writes that byte onto the bad
member underneath md instead.
