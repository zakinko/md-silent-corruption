// SPDX-License-Identifier: GPL-2.0
/*
 * Test helper: read len bytes of a block device with bi_read_copy set,
 * the way a file system would after a checksum mismatch, count times,
 * and log the outcome.  insmod always fails with -EAGAIN afterwards, so
 * the module never stays loaded.
 *
 *   insmod readcopy.ko dev=/dev/md0 sector=0 copy=2 [len=8192] [count=100]
 *	[copy_b=1]
 *
 * The first line gives the status and bytes 20..24 of the last read, the
 * second byte 22 of every 4 KiB page of it and, over all count reads,
 * how many failed and how many had 0x78 ('x', good) and 0x40 (bad) at
 * byte 22 of the first page.  With copy_b, a second thread reads the same
 * range with that copy number at the same time, count times, and a third
 * line gives its counts the same way.
 */
#include <linux/module.h>
#include <linux/blkdev.h>
#include <linux/bio.h>
#include <linux/fs.h>
#include <linux/kthread.h>
#include <linux/completion.h>

#define MAX_PAGES	64

static char *dev;
static unsigned long long sector;
static uint copy;
static uint len = PAGE_SIZE;
static uint count = 1;
static uint copy_b;
module_param(dev, charp, 0);
module_param(sector, ullong, 0);
module_param(copy, uint, 0);
module_param(len, uint, 0);
module_param(count, uint, 0);
module_param(copy_b, uint, 0);

struct reader {
	struct block_device *bdev;
	unsigned int copy, nr, err, good, bad;
	int ret;
	struct page *pages[MAX_PAGES];
	struct completion done;
};

static struct reader ra, rb;

static int read_once(struct reader *r)
{
	struct bio *bio;
	int i, ret;

	bio = bio_alloc(r->bdev, r->nr, REQ_OP_READ, GFP_KERNEL);
	bio->bi_iter.bi_sector = sector;
	bio->bi_read_copy = r->copy;
	for (i = 0; i < r->nr; i++) {
		memset(page_address(r->pages[i]), 0, PAGE_SIZE);
		__bio_add_page(bio, r->pages[i], PAGE_SIZE, 0);
	}
	ret = submit_bio_wait(bio);
	bio_put(bio);
	return ret;
}

static void read_loop(struct reader *r)
{
	unsigned int i;

	for (i = 0; i < count; i++) {
		u8 c;

		r->ret = read_once(r);
		c = *((u8 *)page_address(r->pages[0]) + 22);
		if (r->ret)
			r->err++;
		else if (c == 0x78)
			r->good++;
		else if (c == 0x40)
			r->bad++;
		cond_resched();
	}
}

static int reader_b(void *unused)
{
	read_loop(&rb);
	complete(&rb.done);
	return 0;
}

static bool alloc_pages_for(struct reader *r)
{
	unsigned int i;

	for (i = 0; i < r->nr; i++) {
		r->pages[i] = alloc_page(GFP_KERNEL);
		if (!r->pages[i])
			return false;
	}
	return true;
}

static void free_pages_of(struct reader *r)
{
	unsigned int i;

	for (i = 0; i < r->nr; i++)
		if (r->pages[i])
			__free_page(r->pages[i]);
}

static int __init readcopy_init(void)
{
	unsigned int nr = len / PAGE_SIZE, i;
	struct task_struct *t = NULL;
	u8 b22[MAX_PAGES];
	struct file *f;

	if (!dev || copy > U8_MAX || copy_b > U8_MAX || !nr ||
	    nr > MAX_PAGES || !count)
		return -EINVAL;
	f = bdev_file_open_by_path(dev, BLK_OPEN_READ, NULL, NULL);
	if (IS_ERR(f))
		return PTR_ERR(f);
	ra = (struct reader){ .bdev = file_bdev(f), .copy = copy, .nr = nr };
	rb = (struct reader){ .bdev = file_bdev(f), .copy = copy_b, .nr = nr };
	init_completion(&rb.done);
	if (!alloc_pages_for(&ra) || (copy_b && !alloc_pages_for(&rb)))
		goto out;
	if (copy_b) {
		t = kthread_run(reader_b, NULL, "readcopy_b");
		if (IS_ERR(t))
			goto out;
	}
	read_loop(&ra);
	if (t)
		wait_for_completion(&rb.done);
	for (i = 0; i < nr; i++)
		b22[i] = *((u8 *)page_address(ra.pages[i]) + 22);
	pr_info("readcopy: %s sector %llu copy %u status %d bytes20 %5phN\n",
		dev, sector, copy, ra.ret, (u8 *)page_address(ra.pages[0]) + 20);
	pr_info("readcopy-n: count %u err %u good %u bad %u pages %*phN\n",
		count, ra.err, ra.good, ra.bad, nr, b22);
	if (t)
		pr_info("readcopy-b: copy %u count %u err %u good %u bad %u\n",
			copy_b, count, rb.err, rb.good, rb.bad);
out:
	free_pages_of(&ra);
	free_pages_of(&rb);
	fput(f);
	return -EAGAIN;
}
module_init(readcopy_init);

MODULE_DESCRIPTION("read one copy of a block, for the md tests");
MODULE_LICENSE("GPL");
