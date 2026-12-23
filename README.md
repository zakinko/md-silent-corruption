# md/raid5: two members failed for read errors at the same time

The patch in `patches/` and the test for it. The guest makes a three disk
RAID5 of null_blk disks that complete from a timer interrupt, makes the data
area of two of them unreadable, and reads from both at once on four CPUs.
`ci/error-delay.patch` is for the test only: it lets the test hold
raid5_error() for some milliseconds.
