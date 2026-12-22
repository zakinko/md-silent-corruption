# md: raid0 or linear array with a bitmap in its superblock

The patch in `patches/` and the test for it. The workflow boots the kernel in
QEMU with and without the patch; `ci/guest.sh` has the cases.
