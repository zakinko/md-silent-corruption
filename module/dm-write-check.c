// SPDX-License-Identifier: GPL-2.0-only
/*
 * Copyright (C) 2026 Showta Ishizaki
 *
 * This device-mapper target sits directly on a disk that has redundancy
 * above it (md, DRBD) and finds blocks the disk acknowledged but did not
 * store.  The CRC-32C of every 4 KiB block written is kept in memory only.
 * Reads of a remembered block are compared with it, and blocks nobody reads
 * are read back when the device is idle.  A block that does not hold what
 * was written is failed with BLK_STS_PROTECTION, which makes the layer above
 * fetch it from elsewhere and write it again.
 *
 * Nothing is added to the disk and no write waits for a check.  The price is
 * that nothing is known about a block written before the target was loaded,
 * or whose checksum was evicted.
 *
 * The rule for everything below: a checksum is only kept when there is
 * exactly one possible content for the block.  In doubt it is forgotten; a
 * missed corruption is no worse than running without the target, while a
 * false one makes a good disk look bad.
 */

#include <linux/bio.h>
#include <linux/blkdev.h>
#include <linux/crc32c.h>
#include <linux/device-mapper.h>
#include <linux/hash.h>
#include <linux/interval_tree_generic.h>
#include <linux/ioprio.h>
#include <linux/jiffies.h>
#include <linux/kobject.h>
#include <linux/log2.h>
#include <linux/mempool.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/percpu.h>
#include <linux/ratelimit.h>
#include <linux/sched/mm.h>
#include <linux/slab.h>
#include <linux/workqueue.h>

#define DM_MSG_PREFIX "write-check"

#define WC_BLOCK_SHIFT		12
#define WC_BLOCK_SIZE		BIT_U32(WC_BLOCK_SHIFT)
#define WC_BLOCK_SECTORS	(WC_BLOCK_SIZE >> SECTOR_SHIFT)
#define WC_SECTOR_SHIFT		(WC_BLOCK_SHIFT - SECTOR_SHIFT)

/*
 * Bios are split at region boundaries, so that a bio only ever concerns one
 * shard.
 */
#define WC_REGION_BLOCKS_SHIFT	8
#define WC_REGION_BLOCKS	BIT_U32(WC_REGION_BLOCKS_SHIFT)

#define WC_MAX_SHARDS		64
#define WC_MIN_SHARD_BLOCKS	1024
#define WC_MIN_BLOCKS		WC_MIN_SHARD_BLOCKS
#define WC_MAX_BLOCKS		BIT_U32(28)
#define WC_DEFAULT_BLOCKS	BIT_U32(20)	/* 4 GiB of writes, 28 MiB */
#define WC_DEFAULT_DELAY_MS	30000
#define WC_DEFAULT_IDLE_MS	100

/* neighbouring blocks share a cache line of buckets */
#define WC_BUCKET_RUN_SHIFT	4

/* slots looked at to find one worth evicting */
#define WC_EVICT_SCAN		16

/* checksums that fit in the per-bio data; more are allocated */
#define WC_INLINE_CRCS		8

/* reads up to this many blocks are checked in the completion itself */
#define WC_INLINE_CHECK		4

/* blocks looked up under one hold of a shard lock */
#define WC_CHUNK		16

/* slots scanned by the background check under one hold of a shard lock */
#define WC_SCAN_CHUNK		512

/* discards in flight that a write is compared with */
#define WC_WILD_SCAN		16

/* blocks read back at a time */
#define WC_BATCH		256

/* reads of a block that must all disagree before the disk is blamed */
#define WC_RECHECKS		3

enum wc_state {
	WC_FREE,	/* slot holds no block */
	WC_STALE,	/* being, or been, overwritten; checksum is void */
	WC_MENDING,	/* was bad, and is being overwritten */
	WC_DIRTY,	/* not compared with the disk yet */
	WC_CLEAN,	/* the disk returned what was written */
	WC_BAD,		/* the disk does not return what was written */
};

struct wc_entry {
	u64 key;	/* block << 3 | enum wc_state */
	u32 crc;
	u32 next;	/* next slot in the bucket, plus one; 0 ends it */
	u32 seq;	/* shard->seq when the write completed */
	u32 written;	/* low bits of jiffies then */
};

struct wc_shard {
	spinlock_t lock;	/* protects everything here */
	u32 seq;
	u32 hand;	/* next slot to be considered for eviction */
	u32 nr_used;
	u32 nr_dirty;
	u32 nr_bad;	/* including those being mended */
	u32 lap_oldest;	/* oldest young block seen in this lap of the scan */
	bool lap_young;
	bool rest;	/* nothing to check before rest_until */
	u32 rest_until;
	u64 nr_tracked;
	u64 nr_untracked;
	u64 nr_verified;
	u64 nr_dropped;
	struct wc_entry *slots;
	u32 *buckets;
	struct rb_root_cached inflight;	/* struct wc_io, writes */
} ____cacheline_aligned_in_smp;

struct wc_item {
	u64 block;
	u32 seq;
	u32 crc;
	blk_status_t status;
};

struct write_check {
	struct dm_target *ti;
	struct dm_dev *dev;
	sector_t start;

	unsigned int max_blocks;
	unsigned int delay_ms;
	unsigned int idle_ms;
	u32 delay;		/* in jiffies */

	unsigned int nr_shards;
	unsigned int shard_bits;
	u32 slot_mask;		/* slots in a shard - 1 */
	unsigned int bucket_bits;
	struct wc_shard *shards;

	/* discards and the like, which may span every shard */
	spinlock_t wild_lock;
	struct list_head wild;
	atomic_t nr_wild;

	unsigned long __percpu *last_io;
	struct workqueue_struct *wq;
	mempool_t page_pool;

	/* background check */
	struct delayed_work work;
	bool running;
	struct mutex batch_lock;	/* protects the rest of this block */
	unsigned int scan_shard;
	u32 scan_slot;
	struct bio_set bs;
	struct wc_item *items;
	struct page **pages;
	atomic_t batch_pending;
	struct completion batch_done;

	struct ratelimit_state event_rs;
	atomic64_t nr_transient;
	atomic64_t nr_unsure;
	atomic64_t nr_mismatch;
	atomic64_t nr_rewritten;
	atomic64_t nr_raced;
	atomic64_t nr_read_errors;
};

enum wc_io_kind {
	WC_IO_PASS,
	WC_IO_READ,
	WC_IO_WRITE,
	WC_IO_WILD,
};

struct wc_io {
	struct write_check *wc;
	enum wc_io_kind kind;

	/* blocks touched, even if only in part */
	u64 start;
	u64 last;
	/* blocks covered completely */
	u64 first;
	unsigned int nr;

	union {
		struct {
			struct rb_node node;
			u64 subtree_last;
			bool unknown;
			u32 *crcs;
			u32 inline_crcs[WC_INLINE_CRCS];
			struct bio_vec *orig_vec;
			struct bio_vec *copy_vec;
			unsigned int nr_copy_vecs;
			struct bio_vec inline_vec;
		};
		struct {
			struct work_struct work;
			struct bvec_iter iter;
			bio_end_io_t *orig_end_io;
			u32 seq;
		};
		struct list_head wild;
	};
};

struct wc_batch_bio {
	struct write_check *wc;
	unsigned int first;
	unsigned int nr;
	struct bio bio;		/* must be last */
};

#define WC_IO_START(io)	((io)->start)
#define WC_IO_LAST(io)	((io)->last)
INTERVAL_TREE_DEFINE(struct wc_io, node, u64, subtree_last,
		     WC_IO_START, WC_IO_LAST, static, wc_inflight)

/*
 *----------------------------------------------------------------
 * The table of checksums.  Everything here runs under shard->lock.
 *----------------------------------------------------------------
 */

static struct wc_shard *wc_shard_of(struct write_check *wc, u64 block)
{
	if (!wc->shard_bits)
		return wc->shards;
	return &wc->shards[hash_64(block >> WC_REGION_BLOCKS_SHIFT,
				   wc->shard_bits)];
}

static u32 *wc_bucket(struct write_check *wc, struct wc_shard *s, u64 block)
{
	u32 run = hash_64(block >> WC_BUCKET_RUN_SHIFT,
			  wc->bucket_bits - WC_BUCKET_RUN_SHIFT);

	return &s->buckets[(run << WC_BUCKET_RUN_SHIFT) |
			   (block & ((1U << WC_BUCKET_RUN_SHIFT) - 1))];
}

static enum wc_state wc_state(const struct wc_entry *e)
{
	return e->key & 7;
}

static u64 wc_entry_block(const struct wc_entry *e)
{
	return e->key >> 3;
}

static bool wc_state_is_bad(enum wc_state state)
{
	return state == WC_BAD || state == WC_MENDING;
}

static void wc_set_state(struct wc_shard *s, struct wc_entry *e,
			 enum wc_state state)
{
	enum wc_state old = wc_state(e);

	/* the counts are also read without the lock */
	if (old == WC_DIRTY)
		WRITE_ONCE(s->nr_dirty, s->nr_dirty - 1);
	else if (wc_state_is_bad(old))
		WRITE_ONCE(s->nr_bad, s->nr_bad - 1);
	if (state == WC_DIRTY)
		WRITE_ONCE(s->nr_dirty, s->nr_dirty + 1);
	else if (wc_state_is_bad(state))
		WRITE_ONCE(s->nr_bad, s->nr_bad + 1);
	e->key = (e->key & ~7ULL) | state;
}

static struct wc_entry *wc_find(struct write_check *wc, struct wc_shard *s,
				u64 block)
{
	u32 i = *wc_bucket(wc, s, block);

	while (i) {
		struct wc_entry *e = &s->slots[i - 1];

		if (wc_entry_block(e) == block)
			return e;
		i = e->next;
	}
	return NULL;
}

static void wc_unlink(struct write_check *wc, struct wc_shard *s,
		      struct wc_entry *e)
{
	u32 *p = wc_bucket(wc, s, wc_entry_block(e));
	u32 self = e - s->slots + 1;

	while (*p != self)
		p = &s->slots[*p - 1].next;
	*p = e->next;
	wc_set_state(s, e, WC_FREE);
	WRITE_ONCE(s->nr_used, s->nr_used - 1);
}

/*
 * Find a slot for a new block.  Blocks that have been compared go first, then
 * the one written longest ago.  A block known to be bad is never evicted: the
 * next read of it would return the bad data.
 */
static struct wc_entry *wc_get_slot(struct write_check *wc, struct wc_shard *s)
{
	struct wc_entry *victim = NULL;
	unsigned int i;

	for (i = 0; i < WC_EVICT_SCAN; i++) {
		struct wc_entry *e = &s->slots[s->hand];

		s->hand = (s->hand + 1) & wc->slot_mask;
		switch (wc_state(e)) {
		case WC_FREE:
			return e;
		case WC_STALE:
		case WC_CLEAN:
			wc_unlink(wc, s, e);
			return e;
		case WC_DIRTY:
			if (!victim || (s32)(e->written - victim->written) < 0)
				victim = e;
			break;
		case WC_BAD:
		case WC_MENDING:
			break;
		}
	}
	if (victim) {
		wc_unlink(wc, s, victim);
		s->nr_dropped++;
	}
	return victim;
}

static bool wc_remember(struct write_check *wc, struct wc_shard *s, u64 block,
			u32 crc)
{
	struct wc_entry *e = wc_find(wc, s, block);

	if (!e) {
		u32 *bucket;

		e = wc_get_slot(wc, s);
		if (!e)
			return false;
		bucket = wc_bucket(wc, s, block);
		e->key = block << 3 | WC_FREE;
		e->next = *bucket;
		*bucket = e - s->slots + 1;
		WRITE_ONCE(s->nr_used, s->nr_used + 1);
	}
	e->crc = crc;
	e->seq = s->seq;
	e->written = (u32)jiffies;
	wc_set_state(s, e, WC_DIRTY);
	return true;
}

static bool wc_holds_crc(const struct wc_entry *e)
{
	return wc_state(e) >= WC_DIRTY;
}

/*
 *----------------------------------------------------------------
 * Reporting
 *----------------------------------------------------------------
 */

static void wc_report(struct write_check *wc, u64 block, u32 want, u32 got)
{
	struct mapped_device *md = dm_table_get_md(wc->ti->table);
	sector_t sector = wc->start + (block << WC_SECTOR_SHIFT);
	char dev[48], where[48];
	char *envp[] = { "DM_WRITE_CHECK=mismatch", dev, where, NULL };
	unsigned int noio;

	DMERR_LIMIT("%s: %pg does not hold what was written at sector %llu (crc %08x, wrote %08x)",
		    dm_device_name(md), wc->dev->bdev,
		    (unsigned long long)sector, got, want);

	/* this can be on the way of a write that frees memory */
	noio = memalloc_noio_save();
	if (__ratelimit(&wc->event_rs)) {
		snprintf(dev, sizeof(dev), "DM_WRITE_CHECK_DEV=%s",
			 wc->dev->name);
		snprintf(where, sizeof(where), "DM_WRITE_CHECK_SECTOR=%llu",
			 (unsigned long long)sector);
		kobject_uevent_env(&disk_to_dev(dm_disk(md))->kobj,
				   KOBJ_CHANGE, envp);
	}
	dm_table_event(wc->ti->table);
	memalloc_noio_restore(noio);
}

/*
 *----------------------------------------------------------------
 * Comparing
 *----------------------------------------------------------------
 */

enum wc_verdict {
	WC_GOOD,	/* the disk does hold it; the first read was wrong */
	WC_MISMATCH,	/* every read disagreed with what was written */
	WC_RACED,	/* overwritten meanwhile, nothing can be said */
	WC_IOERR,
};

/*
 * A block did not match.  The buffer it was read into may belong to someone
 * who changed it meanwhile, and the data may have been damaged on the way up
 * rather than on the medium, so read it again into a page of our own before
 * blaming the disk.  The last data read is left in @page.
 */
static enum wc_verdict wc_recheck(struct write_check *wc, u64 block, u32 seq,
				  bool buffer_may_change, void *page,
				  blk_status_t *status)
{
	struct wc_shard *s = wc_shard_of(wc, block);
	struct wc_entry *e;
	unsigned int i;
	u32 crc = 0, want = 0;
	bool new_bad = false;
	int r;

	for (i = 0; i < WC_RECHECKS; i++) {
		r = bdev_rw_virt(wc->dev->bdev,
				 wc->start + (block << WC_SECTOR_SHIFT),
				 page, WC_BLOCK_SIZE, REQ_OP_READ);
		if (r) {
			*status = errno_to_blk_status(r);
			atomic64_inc(&wc->nr_read_errors);
			return WC_IOERR;
		}
		crc = crc32c(~0, page, WC_BLOCK_SIZE);

		spin_lock_irq(&s->lock);
		e = wc_find(wc, s, block);
		/*
		 * A write takes the checksum away before it is sent, so if it
		 * is still here none was sent before this read came back.
		 */
		if (!e || !wc_holds_crc(e) || e->seq != seq) {
			spin_unlock_irq(&s->lock);
			atomic64_inc(&wc->nr_raced);
			return WC_RACED;
		}
		want = e->crc;
		if (crc == want) {
			/* look at it again later, it may be the disk after all */
			e->written = (u32)jiffies;
			wc_set_state(s, e, WC_DIRTY);
			s->rest = false;
			spin_unlock_irq(&s->lock);
			if (buffer_may_change) {
				atomic64_inc(&wc->nr_unsure);
				return WC_GOOD;
			}
			atomic64_inc(&wc->nr_transient);
			DMWARN_LIMIT("%pg: block at sector %llu read wrong once, then right",
				     wc->dev->bdev,
				     (unsigned long long)(wc->start +
					(block << WC_SECTOR_SHIFT)));
			return WC_GOOD;
		}
		if (i == WC_RECHECKS - 1 && wc_state(e) != WC_BAD) {
			wc_set_state(s, e, WC_BAD);
			new_bad = true;
		}
		spin_unlock_irq(&s->lock);
	}

	if (new_bad) {
		atomic64_inc(&wc->nr_mismatch);
		wc_report(wc, block, want, crc);
	}
	*status = BLK_STS_PROTECTION;
	return WC_MISMATCH;
}

/* The checksum of the next block of a bio; advances @iter over it. */
static u32 wc_bio_crc(struct bio *bio, struct bvec_iter *iter)
{
	unsigned int left = WC_BLOCK_SIZE;
	u32 crc = ~0;

	while (left) {
		struct bio_vec bv = bio_iter_iovec(bio, *iter);
		unsigned int len = min(bv.bv_len, left);
		void *p = bvec_kmap_local(&bv);

		crc = crc32c(crc, p, len);
		kunmap_local(p);
		bio_advance_iter_single(bio, iter, len);
		left -= len;
	}
	return crc;
}

static void wc_copy_to_bio(struct bio *bio, struct bvec_iter iter,
			   const char *from)
{
	unsigned int left = WC_BLOCK_SIZE;

	while (left) {
		struct bio_vec bv = bio_iter_iovec(bio, iter);

		bv.bv_len = min(bv.bv_len, left);
		memcpy_to_bvec(&bv, from);
		bio_advance_iter_single(bio, &iter, bv.bv_len);
		from += bv.bv_len;
		left -= bv.bv_len;
	}
}

/*
 *----------------------------------------------------------------
 * Reads
 *----------------------------------------------------------------
 */

/*
 * Can someone else have changed the page a read went into?  Used only to tell
 * what a mismatch that went away is worth, see wc_copy_bio() for why it is not
 * used for more.
 */
static bool wc_page_may_change(struct page *page)
{
	struct folio *folio = page_folio(page);

	if (folio_test_slab(folio))
		return false;
	if (folio_maybe_dma_pinned(folio) || folio_test_anon(folio))
		return true;
	/* page cache nobody can see before it is up to date */
	return folio->mapping && folio_test_uptodate(folio);
}

static struct bio *wc_io_bio(struct wc_io *io)
{
	return dm_bio_from_per_bio_data(io, sizeof(struct wc_io));
}

struct wc_want {
	u32 crc;
	u32 seq;
	enum wc_state state;	/* WC_FREE: nothing known */
};

/*
 * What is known of the blocks of a read that has completed.  A checksum counts
 * only if its write had completed before the read was sent, since otherwise the
 * read may rightly have returned what was there before.  A write sent since
 * then has taken the checksum away already.  A block known to be bad is looked
 * at in any case, so that no wrap of the counter ever lets it through.
 */
static bool wc_lookup(struct wc_io *io, u64 block, unsigned int nr,
		      struct wc_want *want)
{
	struct write_check *wc = io->wc;
	struct wc_shard *s = wc_shard_of(wc, block);
	unsigned long flags;
	bool any = false;
	unsigned int i;

	spin_lock_irqsave(&s->lock, flags);
	for (i = 0; i < nr; i++) {
		struct wc_entry *e = wc_find(wc, s, block + i);

		if (want)
			want[i].state = WC_FREE;
		if (!e || !wc_holds_crc(e))
			continue;
		if (wc_state(e) != WC_BAD && (s32)(e->seq - io->seq) > 0)
			continue;
		any = true;
		if (!want)
			break;
		want[i].crc = e->crc;
		want[i].seq = e->seq;
		want[i].state = wc_state(e);
	}
	spin_unlock_irqrestore(&s->lock, flags);
	return any;
}

/*
 * The blocks matched.  Do not take that as the final word soon after the
 * write, when the disk may just be answering from its cache.
 */
static void wc_settle(struct write_check *wc, u64 block, unsigned int nr,
		      const struct wc_want *want)
{
	struct wc_shard *s = wc_shard_of(wc, block);
	unsigned long flags;
	unsigned int i;

	spin_lock_irqsave(&s->lock, flags);
	for (i = 0; i < nr; i++) {
		struct wc_entry *e;

		if (want[i].state != WC_DIRTY && want[i].state != WC_BAD)
			continue;
		e = wc_find(wc, s, block + i);
		if (!e || e->seq != want[i].seq)
			continue;
		if (wc_state(e) == WC_DIRTY &&
		    (u32)jiffies - e->written >= wc->delay) {
			wc_set_state(s, e, WC_CLEAN);
			s->nr_verified++;
		} else if (wc_state(e) == WC_BAD) {
			/* came right without a write; keep an eye on it */
			e->written = (u32)jiffies;
			wc_set_state(s, e, WC_DIRTY);
			s->rest = false;
		}
	}
	spin_unlock_irqrestore(&s->lock, flags);
}

/* Returns false if something has to be read again, for which it must sleep. */
static bool wc_check_read(struct wc_io *io, struct bio *bio, bool can_sleep)
{
	struct write_check *wc = io->wc;
	struct bvec_iter iter = io->iter;
	struct wc_want want[WC_CHUNK];
	unsigned int done, i, nr;
	struct page *page = NULL;
	bool ok = true;

	bio_advance_iter(bio, &iter,
			 ((io->first << WC_SECTOR_SHIFT) - iter.bi_sector) <<
			 SECTOR_SHIFT);

	for (done = 0; done < io->nr && !bio->bi_status; done += nr) {
		u64 block = io->first + done;
		bool settle = false;

		nr = min(io->nr - done, WC_CHUNK);
		if (!wc_lookup(io, block, nr, want)) {
			bio_advance_iter(bio, &iter, nr << WC_BLOCK_SHIFT);
			continue;
		}
		for (i = 0; i < nr; i++) {
			struct bvec_iter here = iter;
			blk_status_t status = BLK_STS_OK;

			if (want[i].state == WC_FREE) {
				bio_advance_iter(bio, &iter, WC_BLOCK_SIZE);
				continue;
			}
			if (wc_bio_crc(bio, &iter) == want[i].crc) {
				settle |= want[i].state != WC_CLEAN;
				continue;
			}
			if (want[i].state == WC_BAD) {
				bio->bi_status = BLK_STS_PROTECTION;
				want[i].state = WC_FREE;
				break;
			}
			want[i].state = WC_FREE;
			if (!can_sleep) {
				ok = false;
				break;
			}
			if (!page)
				page = mempool_alloc(&wc->page_pool, GFP_NOIO);
			switch (wc_recheck(wc, block + i, want[i].seq,
					   wc_page_may_change(bio_iter_page(bio, here)),
					   page_address(page), &status)) {
			case WC_GOOD:
			case WC_RACED:
				/* the newest there is; as good as any read */
				wc_copy_to_bio(bio, here, page_address(page));
				break;
			case WC_MISMATCH:
			case WC_IOERR:
				bio->bi_status = status;
				break;
			}
			if (bio->bi_status)
				break;
		}
		/* the blocks not reached have not matched */
		if (settle)
			wc_settle(wc, block, i, want);
		if (!ok)
			break;
	}
	if (page)
		mempool_free(page, &wc->page_pool);
	return ok;
}

static void wc_finish_read(struct wc_io *io, struct bio *bio)
{
	bio->bi_end_io = io->orig_end_io;
	bio_endio(bio);
}

static void wc_read_work(struct work_struct *work)
{
	struct wc_io *io = container_of(work, struct wc_io, work);
	struct bio *bio = wc_io_bio(io);

	wc_check_read(io, bio, true);
	wc_finish_read(io, bio);
}

static void wc_read_end_io(struct bio *bio)
{
	struct wc_io *io = dm_per_bio_data(bio, sizeof(struct wc_io));
	bool done;

	if (bio->bi_status)
		done = true;
	else if (io->nr <= WC_INLINE_CHECK)
		done = wc_check_read(io, bio, false);
	else
		done = !wc_lookup(io, io->first, io->nr, NULL);
	if (done) {
		wc_finish_read(io, bio);
		return;
	}
	INIT_WORK(&io->work, wc_read_work);
	queue_work(io->wc->wq, &io->work);
}

static void wc_map_read(struct write_check *wc, struct wc_io *io,
			struct bio *bio)
{
	struct wc_shard *s = wc_shard_of(wc, io->start);

	if (!io->nr)
		return;
	/*
	 * Sampled before the read is sent.  With nothing in the shard now,
	 * all there can be when the read completes is newer than it.
	 */
	io->seq = READ_ONCE(s->seq);
	if (!READ_ONCE(s->nr_used))
		return;
	io->kind = WC_IO_READ;
	io->iter = bio->bi_iter;
	io->orig_end_io = bio->bi_end_io;
	bio->bi_end_io = wc_read_end_io;
}

/*
 *----------------------------------------------------------------
 * Writes
 *----------------------------------------------------------------
 */

static void wc_free_copy(struct wc_io *io)
{
	unsigned int i;

	for (i = 0; i < io->nr_copy_vecs; i++)
		__free_pages(io->copy_vec[i].bv_page,
			     get_order(io->copy_vec[i].bv_len));
	if (io->copy_vec != &io->inline_vec)
		kfree(io->copy_vec);
	io->copy_vec = NULL;
	io->nr_copy_vecs = 0;
}

/*
 * Write a copy, so that the checksum and the disk see the same data whatever
 * happens to the pages of the submitter.
 *
 * There is no telling which pages would not need it.  User memory can change
 * at any time.  Page cache is only stable if whoever owns it looked at the
 * queue limits after this target was in place, and not even then for the
 * metadata of some file systems.  The kernel's own pages change as well: md
 * sets bits in a page of its bitmap while that page is being written.
 *
 * Comparing the checksum again when the write completes would not do.  A page
 * that changed and changed back looks the same.
 */
static bool wc_copy_bio(struct wc_io *io, struct bio *bio, gfp_t gfp)
{
	unsigned int left = bio->bi_iter.bi_size;
	unsigned int max_vecs = DIV_ROUND_UP(left, PAGE_SIZE);
	unsigned int order = PAGE_ALLOC_COSTLY_ORDER;
	struct bvec_iter iter = bio->bi_iter;

	io->nr_copy_vecs = 0;
	io->copy_vec = &io->inline_vec;
	if (max_vecs > 1) {
		io->copy_vec = kmalloc_array(max_vecs, sizeof(struct bio_vec),
					     gfp);
		if (!io->copy_vec)
			return false;
	}

	while (left) {
		unsigned int len, done;
		struct page *page;

		order = min_t(unsigned int, order,
			      ilog2(DIV_ROUND_UP(left, PAGE_SIZE)));
		page = alloc_pages(gfp | __GFP_COMP, order);
		if (!page) {
			if (order--)
				continue;
			wc_free_copy(io);
			return false;
		}
		len = min_t(unsigned int, left, PAGE_SIZE << order);
		for (done = 0; done < len; ) {
			struct bio_vec bv = bio_iter_iovec(bio, iter);

			bv.bv_len = min(bv.bv_len, len - done);
			memcpy_from_bvec(page_address(page) + done, &bv);
			bio_advance_iter_single(bio, &iter, bv.bv_len);
			done += bv.bv_len;
		}
		bvec_set_page(&io->copy_vec[io->nr_copy_vecs++], page, len, 0);
		left -= len;
	}

	/* the bio is a clone and does not own its bi_io_vec */
	io->orig_vec = bio->bi_io_vec;
	bio->bi_io_vec = io->copy_vec;
	bio->bi_iter.bi_idx = 0;
	bio->bi_iter.bi_offset = 0;
	return true;
}

/* Returns false if the checksums cannot be had. */
static bool wc_sum_write(struct wc_io *io, struct bio *bio)
{
	/* no write waits for memory; it goes unchecked instead */
	const gfp_t gfp = GFP_NOWAIT | __GFP_NOWARN | __GFP_NOMEMALLOC;
	struct bvec_iter iter;
	unsigned int i;

	io->crcs = io->inline_crcs;
	if (io->nr > WC_INLINE_CRCS) {
		io->crcs = kmalloc_array(io->nr, sizeof(u32), gfp);
		if (!io->crcs)
			return false;
	}
	if (!wc_copy_bio(io, bio, gfp))
		return false;

	iter = bio->bi_iter;
	bio_advance_iter(bio, &iter,
			 ((io->first << WC_SECTOR_SHIFT) - iter.bi_sector) <<
			 SECTOR_SHIFT);
	for (i = 0; i < io->nr; i++)
		io->crcs[i] = wc_bio_crc(bio, &iter);
	return true;
}

static bool wc_wild_overlaps(struct write_check *wc, const struct wc_io *io)
{
	const struct wc_io *w;
	bool ret = false;

	/* too many to look through on the way of a write */
	if (atomic_read(&wc->nr_wild) > WC_WILD_SCAN)
		return true;

	spin_lock(&wc->wild_lock);
	list_for_each_entry(w, &wc->wild, wild)
		if (w->start <= io->last && io->start <= w->last) {
			ret = true;
			break;
		}
	spin_unlock(&wc->wild_lock);
	return ret;
}

static void wc_map_write(struct write_check *wc, struct wc_io *io,
			 struct bio *bio)
{
	struct wc_shard *s = wc_shard_of(wc, io->start);
	struct wc_io *other;
	unsigned long flags;
	u64 block;

	io->kind = WC_IO_WRITE;
	io->crcs = NULL;
	io->copy_vec = NULL;
	io->nr_copy_vecs = 0;
	io->orig_vec = NULL;
	io->unknown = !io->nr || !wc_sum_write(io, bio);

	spin_lock_irqsave(&s->lock, flags);
	/*
	 * Of two writes to a block in flight at once either may be the last
	 * one.  This holds until both are done: a third one that overlaps
	 * with what is left of them is caught here as well.
	 */
	for (other = wc_inflight_iter_first(&s->inflight, io->start, io->last);
	     other;
	     other = wc_inflight_iter_next(other, io->start, io->last)) {
		other->unknown = true;
		io->unknown = true;
	}
	wc_inflight_insert(io, &s->inflight);
	for (block = io->start; block <= io->last; block++) {
		struct wc_entry *e = wc_find(wc, s, block);

		if (e && wc_holds_crc(e))
			wc_set_state(s, e, wc_state(e) == WC_BAD ? WC_MENDING :
								   WC_STALE);
	}
	/* pairs with wc_map_wild(), which takes our lock after joining */
	if (atomic_read(&wc->nr_wild) && wc_wild_overlaps(wc, io))
		io->unknown = true;
	spin_unlock_irqrestore(&s->lock, flags);
}

/*
 * A block known to be bad stays so unless all of it was written, and without
 * an error.  While another write to it is in flight that one decides.  Returns
 * the number of blocks that are not bad any more.
 */
static unsigned int wc_end_mending(struct write_check *wc, struct wc_shard *s,
				   const struct wc_io *io, blk_status_t error)
{
	unsigned int rewritten = 0;
	u64 block;

	for (block = io->start; block <= io->last; block++) {
		struct wc_entry *e = wc_find(wc, s, block);

		if (!e || wc_state(e) != WC_MENDING)
			continue;
		if (!error && block >= io->first &&
		    block < io->first + io->nr) {
			wc_set_state(s, e, WC_STALE);
			rewritten++;
		} else if (!wc_inflight_iter_first(&s->inflight, block,
						   block)) {
			/* whoever looked before the write must look again */
			WRITE_ONCE(s->seq, s->seq + 1);
			e->seq = s->seq;
			wc_set_state(s, e, WC_BAD);
		}
	}
	return rewritten;
}

static void wc_end_write(struct write_check *wc, struct wc_io *io,
			 struct bio *bio, blk_status_t error)
{
	struct wc_shard *s = wc_shard_of(wc, io->start);
	unsigned int rewritten = 0, i;
	unsigned long flags;

	spin_lock_irqsave(&s->lock, flags);
	wc_inflight_remove(io, &s->inflight);
	if (s->nr_bad)
		rewritten = wc_end_mending(wc, s, io, error);
	if (error || io->unknown) {
		s->nr_untracked += io->last - io->start + 1;
	} else {
		WRITE_ONCE(s->seq, s->seq + 1);
		for (i = 0; i < io->nr; i++) {
			if (wc_remember(wc, s, io->first + i, io->crcs[i]))
				s->nr_tracked++;
			else
				s->nr_untracked++;
		}
		s->nr_untracked += io->last - io->start + 1 - io->nr;
	}
	spin_unlock_irqrestore(&s->lock, flags);

	if (rewritten)
		atomic64_add(rewritten, &wc->nr_rewritten);
	if (io->orig_vec)
		bio->bi_io_vec = io->orig_vec;
	if (io->copy_vec)
		wc_free_copy(io);
	if (io->crcs != io->inline_crcs)
		kfree(io->crcs);
}

/*
 *----------------------------------------------------------------
 * Discard, write zeroes, secure erase, and "forget"
 *----------------------------------------------------------------
 */

static void wc_forget_shard(struct write_check *wc, struct wc_shard *s,
			    u64 start, u64 last)
{
	struct wc_io *io;
	u32 slot;

	spin_lock_irq(&s->lock);
	for (io = wc_inflight_iter_first(&s->inflight, start, last); io;
	     io = wc_inflight_iter_next(io, start, last))
		io->unknown = true;
	spin_unlock_irq(&s->lock);

	if (!READ_ONCE(s->nr_used))
		return;
	for (slot = 0; slot <= wc->slot_mask; ) {
		u32 end = min(slot + WC_SCAN_CHUNK, wc->slot_mask + 1);

		spin_lock_irq(&s->lock);
		for (; slot < end; slot++) {
			struct wc_entry *e = &s->slots[slot];

			if (wc_state(e) != WC_FREE &&
			    wc_entry_block(e) >= start &&
			    wc_entry_block(e) <= last)
				wc_set_state(s, e, WC_STALE);
		}
		spin_unlock_irq(&s->lock);
		cond_resched();
	}
}

static void wc_forget(struct write_check *wc, u64 start, u64 last)
{
	u64 block, end;
	unsigned int i;

	/* more blocks than there are slots: walk the slots instead */
	if (last - start >= wc->max_blocks) {
		for (i = 0; i < wc->nr_shards; i++)
			wc_forget_shard(wc, &wc->shards[i], start, last);
		return;
	}
	for (block = start; block <= last; block = end + 1) {
		struct wc_shard *s = wc_shard_of(wc, block);
		struct wc_io *io;

		end = min(last, block | (WC_REGION_BLOCKS - 1));
		spin_lock_irq(&s->lock);
		for (io = wc_inflight_iter_first(&s->inflight, block, end); io;
		     io = wc_inflight_iter_next(io, block, end))
			io->unknown = true;
		if (s->nr_used) {
			for (; block <= end; block++) {
				struct wc_entry *e = wc_find(wc, s, block);

				if (e)
					wc_set_state(s, e, WC_STALE);
			}
		}
		spin_unlock_irq(&s->lock);
		cond_resched();
	}
}

static void wc_map_wild(struct write_check *wc, struct wc_io *io)
{
	io->kind = WC_IO_WILD;
	/*
	 * Join the list first.  A write that takes its shard lock after
	 * wc_forget() is done with the shard then sees us on it, and one that
	 * took it before is seen by wc_forget().
	 */
	spin_lock_irq(&wc->wild_lock);
	list_add(&io->wild, &wc->wild);
	atomic_inc(&wc->nr_wild);
	spin_unlock_irq(&wc->wild_lock);
	wc_forget(wc, io->start, io->last);
}

static void wc_end_wild(struct write_check *wc, struct wc_io *io)
{
	unsigned long flags;

	spin_lock_irqsave(&wc->wild_lock, flags);
	list_del(&io->wild);
	atomic_dec(&wc->nr_wild);
	spin_unlock_irqrestore(&wc->wild_lock, flags);
}

/*
 *----------------------------------------------------------------
 * Background check
 *----------------------------------------------------------------
 */

static u32 wc_nr_dirty(struct write_check *wc)
{
	unsigned int i;
	u32 n = 0;

	for (i = 0; i < wc->nr_shards; i++)
		n += READ_ONCE(wc->shards[i].nr_dirty);
	return n;
}

static bool wc_is_idle(struct write_check *wc)
{
	unsigned long idle = msecs_to_jiffies(wc->idle_ms);
	int cpu;

	if (!idle)
		return true;
	for_each_possible_cpu(cpu)
		if (time_before(jiffies,
				READ_ONCE(*per_cpu_ptr(wc->last_io, cpu)) +
				idle))
			return false;
	return true;
}

/*
 * Collect blocks to be read back from one shard, from *slot on.  Returns true
 * at the end of the shard.
 */
static bool wc_collect(struct write_check *wc, struct wc_shard *s, u32 *slot,
		       bool any_age, unsigned int *nr)
{
	if (*slot == 0) {
		s->lap_young = false;
		if (!READ_ONCE(s->nr_dirty))
			return true;
		if (!any_age && READ_ONCE(s->rest) &&
		    (s32)((u32)jiffies - s->rest_until) < 0)
			return true;
		WRITE_ONCE(s->rest, false);
	}

	while (*slot <= wc->slot_mask) {
		u32 end = min(*slot + WC_SCAN_CHUNK, wc->slot_mask + 1);

		spin_lock_irq(&s->lock);
		for (; *slot < end; (*slot)++) {
			struct wc_entry *e = &s->slots[*slot];
			struct wc_item *item;

			if (wc_state(e) != WC_DIRTY)
				continue;
			if (!any_age && (u32)jiffies - e->written < wc->delay) {
				if (!s->lap_young ||
				    (s32)(e->written - s->lap_oldest) < 0)
					s->lap_oldest = e->written;
				s->lap_young = true;
				continue;
			}
			if (*nr == WC_BATCH) {
				spin_unlock_irq(&s->lock);
				return false;
			}
			item = &wc->items[(*nr)++];
			item->block = wc_entry_block(e);
			item->seq = e->seq;
			item->crc = e->crc;
			item->status = BLK_STS_OK;
		}
		spin_unlock_irq(&s->lock);
		cond_resched();
	}

	if (s->lap_young && !any_age) {
		/* anything written since is younger still */
		s->rest_until = s->lap_oldest + wc->delay;
		WRITE_ONCE(s->rest, true);
	}
	return true;
}

static void wc_batch_put(struct write_check *wc)
{
	if (atomic_dec_and_test(&wc->batch_pending))
		complete(&wc->batch_done);
}

static void wc_batch_end_io(struct bio *bio)
{
	struct wc_batch_bio *b = container_of(bio, struct wc_batch_bio, bio);
	struct write_check *wc = b->wc;
	unsigned int i;

	for (i = 0; i < b->nr; i++)
		wc->items[b->first + i].status = bio->bi_status;
	bio_put(bio);
	wc_batch_put(wc);
}

static void wc_read_batch(struct write_check *wc, unsigned int nr)
{
	struct blk_plug plug;
	unsigned int i, n;

	reinit_completion(&wc->batch_done);
	atomic_set(&wc->batch_pending, 1);
	blk_start_plug(&plug);
	for (i = 0; i < nr; i += n) {
		struct wc_batch_bio *b;
		struct bio *bio;

		for (n = 1; i + n < nr; n++)
			if (wc->items[i + n].block != wc->items[i].block + n)
				break;
		bio = bio_alloc_bioset(wc->dev->bdev, n, REQ_OP_READ, GFP_NOIO,
				       &wc->bs);
		b = container_of(bio, struct wc_batch_bio, bio);
		b->wc = wc;
		b->first = i;
		bio->bi_iter.bi_sector = wc->start +
			(wc->items[i].block << WC_SECTOR_SHIFT);
		bio->bi_end_io = wc_batch_end_io;
		bio->bi_ioprio = IOPRIO_PRIO_VALUE(IOPRIO_CLASS_IDLE, 0);
		for (b->nr = 0; b->nr < n; b->nr++)
			__bio_add_page(bio, wc->pages[i + b->nr], WC_BLOCK_SIZE,
				       0);
		atomic_inc(&wc->batch_pending);
		submit_bio(bio);
	}
	blk_finish_plug(&plug);
	wc_batch_put(wc);
	wait_for_completion_io(&wc->batch_done);
}

static void wc_check_item(struct write_check *wc, struct wc_item *item,
			  void *data)
{
	struct wc_shard *s = wc_shard_of(wc, item->block);
	bool good = false, recheck = false;
	blk_status_t status;
	struct wc_entry *e;

	if (!item->status)
		good = crc32c(~0, data, WC_BLOCK_SIZE) == item->crc;
	else
		atomic64_inc(&wc->nr_read_errors);

	spin_lock_irq(&s->lock);
	e = wc_find(wc, s, item->block);
	if (e && e->seq == item->seq && wc_state(e) == WC_DIRTY) {
		if (good) {
			wc_set_state(s, e, WC_CLEAN);
			s->nr_verified++;
		} else if (item->status) {
			/*
			 * The disk says so itself, and will say it again to
			 * whoever reads the block.  Not our business.
			 */
			wc_set_state(s, e, WC_CLEAN);
		} else {
			recheck = true;
		}
	}
	spin_unlock_irq(&s->lock);
	if (recheck)
		wc_recheck(wc, item->block, item->seq, false, data, &status);
}

/* Returns the number of blocks read back. */
static unsigned int wc_check_batch(struct write_check *wc, bool any_age,
				   unsigned int *shard, u32 *slot, bool wrap)
{
	unsigned int nr = 0, i, seen;

	lockdep_assert_held(&wc->batch_lock);

	for (seen = 0; seen <= wc->nr_shards; seen++) {
		if (*shard == wc->nr_shards) {
			if (!wrap)
				break;
			*shard = 0;
		}
		if (!wc_collect(wc, &wc->shards[*shard], slot, any_age, &nr))
			break;
		(*shard)++;
		*slot = 0;
	}
	if (!nr)
		return 0;

	wc_read_batch(wc, nr);
	for (i = 0; i < nr; i++) {
		wc_check_item(wc, &wc->items[i], page_address(wc->pages[i]));
		cond_resched();
	}
	return nr;
}

static void wc_background(struct work_struct *work)
{
	struct write_check *wc = container_of(to_delayed_work(work),
					      struct write_check, work);
	u32 capacity = (wc->slot_mask + 1) << wc->shard_bits;
	bool pressure = wc_nr_dirty(wc) > capacity - capacity / 4;
	bool go = pressure || wc_is_idle(wc);
	unsigned long begin = jiffies, next;
	unsigned int nr = 0;

	if (go) {
		mutex_lock(&wc->batch_lock);
		nr = wc_check_batch(wc, pressure, &wc->scan_shard,
				    &wc->scan_slot, true);
		mutex_unlock(&wc->batch_lock);
	}

	if (!go && wc_nr_dirty(wc))
		/* catch the next pause */
		next = msecs_to_jiffies(wc->idle_ms);
	else if (!nr)
		/* nothing old enough */
		next = clamp_t(unsigned long, wc->delay / 4, HZ / 50 + 1, HZ);
	else if (pressure)
		/* leave half of the time to those who are waiting */
		next = jiffies - begin;
	else
		next = 0;
	if (READ_ONCE(wc->running))
		queue_delayed_work(wc->wq, &wc->work, next);
}

/* Compare everything not compared yet, whatever its age. */
static int wc_verify_now(struct write_check *wc)
{
	unsigned int shard = 0;
	u32 slot = 0;
	int r = 0;

	mutex_lock(&wc->batch_lock);
	while (wc_check_batch(wc, true, &shard, &slot, false)) {
		if (signal_pending(current)) {
			r = -EINTR;
			break;
		}
	}
	mutex_unlock(&wc->batch_lock);
	return r;
}

/*
 *----------------------------------------------------------------
 * Target methods
 *----------------------------------------------------------------
 */

static int write_check_map(struct dm_target *ti, struct bio *bio)
{
	struct write_check *wc = ti->private;
	struct wc_io *io = dm_per_bio_data(bio, sizeof(struct wc_io));
	sector_t sector = dm_target_offset(ti, bio->bi_iter.bi_sector);
	sector_t end = sector + bio_sectors(bio);
	u64 end_block;

	bio_set_dev(bio, wc->dev->bdev);
	io->wc = wc;
	io->kind = WC_IO_PASS;
	if (!bio_sectors(bio))
		return DM_MAPIO_REMAPPED;

	this_cpu_write(*wc->last_io, jiffies);

	io->start = sector >> WC_SECTOR_SHIFT;
	io->last = (end - 1) >> WC_SECTOR_SHIFT;
	io->first = (sector + WC_BLOCK_SECTORS - 1) >> WC_SECTOR_SHIFT;
	end_block = end >> WC_SECTOR_SHIFT;
	io->nr = end_block > io->first ? end_block - io->first : 0;

	/* the block numbers are those of the target until this is done */
	bio->bi_iter.bi_sector = sector;
	switch (bio_op(bio)) {
	case REQ_OP_READ:
		wc_map_read(wc, io, bio);
		break;
	case REQ_OP_WRITE:
		wc_map_write(wc, io, bio);
		break;
	default:
		wc_map_wild(wc, io);
		break;
	}
	bio->bi_iter.bi_sector = wc->start + sector;
	return DM_MAPIO_REMAPPED;
}

static int write_check_end_io(struct dm_target *ti, struct bio *bio,
			      blk_status_t *error)
{
	struct write_check *wc = ti->private;
	struct wc_io *io = dm_per_bio_data(bio, sizeof(struct wc_io));

	switch (io->kind) {
	case WC_IO_WRITE:
		wc_end_write(wc, io, bio, *error);
		break;
	case WC_IO_WILD:
		wc_end_wild(wc, io);
		break;
	case WC_IO_READ:
		break;
	case WC_IO_PASS:
		return DM_ENDIO_DONE;
	}
	this_cpu_write(*wc->last_io, jiffies);
	return DM_ENDIO_DONE;
}

static void wc_free(struct write_check *wc)
{
	unsigned int i;

	if (wc->wq)
		destroy_workqueue(wc->wq);
	if (wc->shards)
		for (i = 0; i < wc->nr_shards; i++) {
			kvfree(wc->shards[i].slots);
			kvfree(wc->shards[i].buckets);
		}
	kvfree(wc->shards);
	if (wc->pages)
		for (i = 0; i < WC_BATCH; i++)
			if (wc->pages[i])
				__free_page(wc->pages[i]);
	kfree(wc->pages);
	kfree(wc->items);
	bioset_exit(&wc->bs);
	mempool_exit(&wc->page_pool);
	free_percpu(wc->last_io);
	mutex_destroy(&wc->batch_lock);
	kfree(wc);
}

static int wc_alloc(struct write_check *wc)
{
	unsigned int i, slots;
	int cpu;

	wc->nr_shards = clamp(wc->max_blocks / WC_MIN_SHARD_BLOCKS, 1U,
			      (unsigned int)WC_MAX_SHARDS);
	wc->shard_bits = ilog2(wc->nr_shards);
	slots = wc->max_blocks >> wc->shard_bits;
	wc->slot_mask = slots - 1;
	wc->bucket_bits = ilog2(slots);

	wc->last_io = alloc_percpu(unsigned long);
	wc->shards = kvzalloc_objs(*wc->shards, wc->nr_shards);
	wc->items = kzalloc_objs(*wc->items, WC_BATCH);
	wc->pages = kzalloc_objs(*wc->pages, WC_BATCH);
	if (!wc->last_io || !wc->shards || !wc->items || !wc->pages)
		return -ENOMEM;

	for_each_possible_cpu(cpu)
		*per_cpu_ptr(wc->last_io, cpu) = jiffies;

	for (i = 0; i < wc->nr_shards; i++) {
		struct wc_shard *s = &wc->shards[i];

		spin_lock_init(&s->lock);
		s->inflight = RB_ROOT_CACHED;
		s->slots = kvzalloc_objs(*s->slots, slots);
		s->buckets = kvzalloc_objs(*s->buckets, slots);
		if (!s->slots || !s->buckets)
			return -ENOMEM;
	}
	for (i = 0; i < WC_BATCH; i++) {
		wc->pages[i] = alloc_page(GFP_KERNEL);
		if (!wc->pages[i])
			return -ENOMEM;
	}
	if (mempool_init_page_pool(&wc->page_pool, 1, 0) ||
	    bioset_init(&wc->bs, BIO_POOL_SIZE,
			offsetof(struct wc_batch_bio, bio), BIOSET_NEED_BVECS))
		return -ENOMEM;

	/* a recheck waits for a read, during which others can run */
	wc->wq = alloc_workqueue("kwritecheckd", WQ_MEM_RECLAIM | WQ_UNBOUND, 0);
	return wc->wq ? 0 : -ENOMEM;
}

static int wc_parse_options(struct write_check *wc, struct dm_arg_set *as,
			    char **error)
{
	static const struct dm_arg _args[] = {
		{0, 6, "Invalid number of optional arguments"},
		{WC_MIN_BLOCKS, WC_MAX_BLOCKS, "Invalid max_blocks"},
		{0, 86400000, "Invalid verify_delay_ms"},
		{0, 60000, "Invalid idle_ms"},
	};
	unsigned int argc;
	int r;

	if (!as->argc)
		return 0;
	r = dm_read_arg_group(_args, as, &argc, error);
	if (r)
		return r;

	while (argc) {
		const char *name = dm_shift_arg(as);

		if (argc < 2) {
			*error = "Missing value of an optional argument";
			return -EINVAL;
		}
		if (!strcasecmp(name, "max_blocks")) {
			r = dm_read_arg(_args + 1, as, &wc->max_blocks, error);
		} else if (!strcasecmp(name, "verify_delay_ms")) {
			r = dm_read_arg(_args + 2, as, &wc->delay_ms, error);
		} else if (!strcasecmp(name, "idle_ms")) {
			r = dm_read_arg(_args + 3, as, &wc->idle_ms, error);
		} else {
			*error = "Unrecognised optional argument";
			r = -EINVAL;
		}
		if (r)
			return r;
		argc -= 2;
	}
	return 0;
}

/*
 * Construct a write-check mapping:
 *   <dev_path> <offset> [<#opt args> [max_blocks <n>] [verify_delay_ms <n>]
 *			  [idle_ms <n>]]
 */
static int write_check_ctr(struct dm_target *ti, unsigned int argc, char **argv)
{
	struct write_check *wc;
	unsigned long long start;
	struct dm_arg_set as;
	char dummy;
	int r;

	if (argc < 2) {
		ti->error = "Invalid argument count";
		return -EINVAL;
	}

	wc = kzalloc_obj(*wc);
	if (!wc) {
		ti->error = "Cannot allocate context";
		return -ENOMEM;
	}
	wc->ti = ti;
	wc->max_blocks = WC_DEFAULT_BLOCKS;
	wc->delay_ms = WC_DEFAULT_DELAY_MS;
	wc->idle_ms = WC_DEFAULT_IDLE_MS;
	spin_lock_init(&wc->wild_lock);
	INIT_LIST_HEAD(&wc->wild);
	mutex_init(&wc->batch_lock);
	init_completion(&wc->batch_done);
	INIT_DELAYED_WORK(&wc->work, wc_background);
	ratelimit_state_init(&wc->event_rs, DEFAULT_RATELIMIT_INTERVAL,
			     DEFAULT_RATELIMIT_BURST);

	as.argc = argc - 2;
	as.argv = argv + 2;
	r = wc_parse_options(wc, &as, &ti->error);
	if (r)
		goto bad;
	wc->max_blocks = rounddown_pow_of_two(wc->max_blocks);
	wc->delay = msecs_to_jiffies(wc->delay_ms);

	r = -EINVAL;
	if (sscanf(argv[1], "%llu%c", &start, &dummy) != 1 ||
	    start != (sector_t)start) {
		ti->error = "Invalid device sector";
		goto bad;
	}
	wc->start = start;

	r = wc_alloc(wc);
	if (r) {
		ti->error = "Cannot allocate memory";
		goto bad;
	}

	r = dm_get_device(ti, argv[0], dm_table_get_mode(ti->table), &wc->dev);
	if (r) {
		ti->error = "Device lookup failed";
		goto bad;
	}
	r = -EINVAL;
	if (bdev_logical_block_size(wc->dev->bdev) > WC_BLOCK_SIZE) {
		ti->error = "Logical blocks of the device are too large";
		goto bad_dev;
	}
	if (wc->start & (bdev_logical_block_size(wc->dev->bdev) / SECTOR_SIZE - 1)) {
		ti->error = "Device sector is not aligned to a logical block";
		goto bad_dev;
	}
	r = dm_set_target_max_io_len(ti, (sector_t)WC_REGION_BLOCKS <<
				     WC_SECTOR_SHIFT);
	if (r)
		goto bad_dev;

	ti->num_flush_bios = 1;
	ti->num_discard_bios = 1;
	ti->num_secure_erase_bios = 1;
	ti->num_write_zeroes_bios = 1;
	ti->per_io_data_size = sizeof(struct wc_io);
	ti->private = wc;
	return 0;

bad_dev:
	dm_put_device(ti, wc->dev);
bad:
	wc_free(wc);
	return r;
}

static void write_check_postsuspend(struct dm_target *ti)
{
	struct write_check *wc = ti->private;

	WRITE_ONCE(wc->running, false);
	cancel_delayed_work_sync(&wc->work);
}

static void write_check_resume(struct dm_target *ti)
{
	struct write_check *wc = ti->private;

	WRITE_ONCE(wc->running, true);
	queue_delayed_work(wc->wq, &wc->work, 1);
}

static void write_check_dtr(struct dm_target *ti)
{
	struct write_check *wc = ti->private;

	write_check_postsuspend(ti);
	dm_put_device(ti, wc->dev);
	wc_free(wc);
}

static void write_check_status(struct dm_target *ti, status_type_t type,
			       unsigned int status_flags, char *result,
			       unsigned int maxlen)
{
	struct write_check *wc = ti->private;
	u64 tracked = 0, untracked = 0, verified = 0, dropped = 0;
	u32 used = 0, dirty = 0, bad = 0;
	unsigned int sz = 0, i;

	switch (type) {
	case STATUSTYPE_INFO:
		for (i = 0; i < wc->nr_shards; i++) {
			struct wc_shard *s = &wc->shards[i];

			spin_lock_irq(&s->lock);
			tracked += s->nr_tracked;
			untracked += s->nr_untracked;
			verified += s->nr_verified;
			dropped += s->nr_dropped;
			used += s->nr_used;
			dirty += s->nr_dirty;
			bad += s->nr_bad;
			spin_unlock_irq(&s->lock);
		}
		DMEMIT("%u/%u unverified %u tracked %llu untracked %llu verified %llu dropped %llu",
		       used, wc->max_blocks, dirty, tracked, untracked,
		       verified, dropped);
		DMEMIT(" transient %lld unsure %lld mismatch %lld bad %u rewritten %lld",
		       (long long)atomic64_read(&wc->nr_transient),
		       (long long)atomic64_read(&wc->nr_unsure),
		       (long long)atomic64_read(&wc->nr_mismatch), bad,
		       (long long)atomic64_read(&wc->nr_rewritten));
		DMEMIT(" raced %lld read_errors %lld",
		       (long long)atomic64_read(&wc->nr_raced),
		       (long long)atomic64_read(&wc->nr_read_errors));
		break;

	case STATUSTYPE_TABLE:
		DMEMIT("%s %llu 6 max_blocks %u verify_delay_ms %u idle_ms %u",
		       wc->dev->name, (unsigned long long)wc->start,
		       wc->max_blocks, wc->delay_ms, wc->idle_ms);
		break;

	case STATUSTYPE_IMA:
		*result = '\0';
		break;
	}
}

/*
 * Messages:
 *   verify			compare everything not compared yet
 *   forget [<sector> <count>]	the disk was written to behind our back
 */
static int write_check_message(struct dm_target *ti, unsigned int argc,
			       char **argv, char *result, unsigned int maxlen)
{
	struct write_check *wc = ti->private;
	unsigned long long start = 0, len = ti->len;
	char dummy;

	if (argc == 1 && !strcasecmp(argv[0], "verify"))
		return wc_verify_now(wc);

	if ((argc == 1 || argc == 3) && !strcasecmp(argv[0], "forget")) {
		if (argc == 3 &&
		    (sscanf(argv[1], "%llu%c", &start, &dummy) != 1 ||
		     sscanf(argv[2], "%llu%c", &len, &dummy) != 1))
			return -EINVAL;
		if (!len || start >= ti->len || len > ti->len - start)
			return -EINVAL;
		wc_forget(wc, start >> WC_SECTOR_SHIFT,
			  (start + len - 1) >> WC_SECTOR_SHIFT);
		return 0;
	}

	DMWARN("unrecognised message received.");
	return -EINVAL;
}

static int write_check_iterate_devices(struct dm_target *ti,
				       iterate_devices_callout_fn fn,
				       void *data)
{
	struct write_check *wc = ti->private;

	return fn(ti, wc->dev, wc->start, ti->len, data);
}

/*
 * Not offered: DM_TARGET_PASSES_INTEGRITY and DM_TARGET_PASSES_CRYPTO, as the
 * copy made for a write would not match what came with it; DM_TARGET_ZONED_HM,
 * as zone append does not say where it writes; and DAX, which goes past us.
 */
static struct target_type write_check_target = {
	.name = "write-check",
	.version = {0, 1, 0},
	.features = DM_TARGET_NOWAIT,
	.module = THIS_MODULE,
	.ctr = write_check_ctr,
	.dtr = write_check_dtr,
	.map = write_check_map,
	.end_io = write_check_end_io,
	.postsuspend = write_check_postsuspend,
	.resume = write_check_resume,
	.status = write_check_status,
	.message = write_check_message,
	.iterate_devices = write_check_iterate_devices,
};
module_dm(write_check);

MODULE_DESCRIPTION(DM_NAME " target that checks that writes reached the disk");
MODULE_AUTHOR("Showta Ishizaki <zakinko@snowrabbit.org>");
MODULE_LICENSE("GPL");
