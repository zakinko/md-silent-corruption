// SPDX-License-Identifier: GPL-2.0
/*
 * Test helper: read one 4 KiB block of a block device with bi_read_copy
 * set, the way a file system would after a checksum mismatch, and log
 * the status and bytes 20..24 of what came back.  insmod always fails
 * with -EAGAIN afterwards, so the module never stays loaded.
 *
 *   insmod readcopy.ko dev=/dev/md0 sector=0 copy=2
 */
#include <linux/module.h>
#include <linux/blkdev.h>
#include <linux/bio.h>
#include <linux/fs.h>

static char *dev;
static unsigned long long sector;
static uint copy;
module_param(dev, charp, 0);
module_param(sector, ullong, 0);
module_param(copy, uint, 0);

static int __init readcopy_init(void)
{
	struct file *f;
	struct page *page;
	struct bio *bio;
	u8 *p;
	int ret;

	if (!dev || copy > U8_MAX)
		return -EINVAL;
	f = bdev_file_open_by_path(dev, BLK_OPEN_READ, NULL, NULL);
	if (IS_ERR(f))
		return PTR_ERR(f);
	page = alloc_page(GFP_KERNEL | __GFP_ZERO);
	if (!page) {
		fput(f);
		return -ENOMEM;
	}
	bio = bio_alloc(file_bdev(f), 1, REQ_OP_READ, GFP_KERNEL);
	bio->bi_iter.bi_sector = sector;
	bio->bi_read_copy = copy;
	__bio_add_page(bio, page, PAGE_SIZE, 0);
	ret = submit_bio_wait(bio);
	bio_put(bio);
	p = page_address(page);
	pr_info("readcopy: %s sector %llu copy %u status %d bytes20 %5phN\n",
		dev, sector, copy, ret, p + 20);
	__free_page(page);
	fput(f);
	return -EAGAIN;
}
module_init(readcopy_init);

MODULE_DESCRIPTION("read one copy of a block, for the md tests");
MODULE_LICENSE("GPL");
