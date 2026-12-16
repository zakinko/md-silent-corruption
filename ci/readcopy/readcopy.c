// SPDX-License-Identifier: GPL-2.0
/*
 * Test helper: read len bytes of a block device with bi_read_copy set,
 * the way a file system would after a checksum mismatch, count times,
 * and log the outcome.  insmod always fails with -EAGAIN afterwards, so
 * the module never stays loaded.
 *
 *   insmod readcopy.ko dev=/dev/md0 sector=0 copy=2 [len=8192] [count=100]
 *
 * The first line gives the status and bytes 20..24 of the last read, the
 * second byte 22 of every 4 KiB page of it and, over all count reads,
 * how many failed and how many had 0x78 ('x', good) and 0x40 (bad) at
 * byte 22 of the first page.
 */
#include <linux/module.h>
#include <linux/blkdev.h>
#include <linux/bio.h>
#include <linux/fs.h>

#define MAX_PAGES	64

static char *dev;
static unsigned long long sector;
static uint copy;
static uint len = PAGE_SIZE;
static uint count = 1;
module_param(dev, charp, 0);
module_param(sector, ullong, 0);
module_param(copy, uint, 0);
module_param(len, uint, 0);
module_param(count, uint, 0);

static struct page *pages[MAX_PAGES];

static int read_once(struct block_device *bdev, int nr)
{
	struct bio *bio;
	int i, ret;

	bio = bio_alloc(bdev, nr, REQ_OP_READ, GFP_KERNEL);
	bio->bi_iter.bi_sector = sector;
	bio->bi_read_copy = copy;
	for (i = 0; i < nr; i++) {
		memset(page_address(pages[i]), 0, PAGE_SIZE);
		__bio_add_page(bio, pages[i], PAGE_SIZE, 0);
	}
	ret = submit_bio_wait(bio);
	bio_put(bio);
	return ret;
}

static int __init readcopy_init(void)
{
	unsigned int nr = len / PAGE_SIZE, i, err = 0, good = 0, bad = 0;
	u8 b22[MAX_PAGES];
	struct file *f;
	int ret = 0;

	if (!dev || copy > U8_MAX || !nr || nr > MAX_PAGES || !count)
		return -EINVAL;
	f = bdev_file_open_by_path(dev, BLK_OPEN_READ, NULL, NULL);
	if (IS_ERR(f))
		return PTR_ERR(f);
	for (i = 0; i < nr; i++) {
		pages[i] = alloc_page(GFP_KERNEL);
		if (!pages[i])
			goto out;
	}
	for (i = 0; i < count; i++) {
		u8 c;

		ret = read_once(file_bdev(f), nr);
		c = *((u8 *)page_address(pages[0]) + 22);
		if (ret)
			err++;
		else if (c == 0x78)
			good++;
		else if (c == 0x40)
			bad++;
		cond_resched();
	}
	for (i = 0; i < nr; i++)
		b22[i] = *((u8 *)page_address(pages[i]) + 22);
	pr_info("readcopy: %s sector %llu copy %u status %d bytes20 %5phN\n",
		dev, sector, copy, ret, (u8 *)page_address(pages[0]) + 20);
	pr_info("readcopy-n: count %u err %u good %u bad %u pages %*phN\n",
		count, err, good, bad, nr, b22);
out:
	for (i = 0; i < nr; i++)
		if (pages[i])
			__free_page(pages[i]);
	fput(f);
	return -EAGAIN;
}
module_init(readcopy_init);

MODULE_DESCRIPTION("read one copy of a block, for the md tests");
MODULE_LICENSE("GPL");
