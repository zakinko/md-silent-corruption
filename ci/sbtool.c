/*
 * sbtool bitmap <dev>...		claim a bitmap 8 sectors after a v1.2
 *					superblock and fix the checksum
 * sbtool bitmap90 <dev>...		the same for a v0.90 superblock, which only
 *					has a flag
 * sbtool raid0_90 <dev>...		make a v0.90 superblock one of a raid0
 * sbtool file <md> <file>		SET_BITMAP_FILE
 */
#include <endian.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/fs.h>
#include <linux/major.h>
#include <linux/raid/md_p.h>
#include <linux/raid/md_u.h>

static uint32_t get(unsigned char *p)
{
	uint32_t v;

	memcpy(&v, p, 4);
	return le32toh(v);
}

static void put(unsigned char *p, uint32_t v)
{
	v = htole32(v);
	memcpy(p, &v, 4);
}

/* calc_sb_1_csum() */
static uint32_t csum(unsigned char *b)
{
	uint32_t size = 256 + get(b + 220) * 2, i;
	uint64_t s = 0;

	for (i = 0; i + 4 <= size; i += 4)
		if (i != 216)
			s += get(b + i);
	if (size & 2)
		s += b[i] | b[i + 1] << 8;
	return (s & 0xffffffff) + (s >> 32);
}

/* calc_sb_csum() */
static uint32_t csum90(unsigned char *b)
{
	uint64_t s = 0;
	int i;

	for (i = 0; i < 4096; i += 4)
		if (i != 152)
			s += get(b + i);
	return (s & 0xffffffff) + (s >> 32);
}

static int edit90(const char *dev, int raid0)
{
	unsigned char b[4096];
	uint64_t size;
	int fd = open(dev, O_RDWR);
	off_t o;

	if (fd < 0 || ioctl(fd, BLKGETSIZE64, &size))
		return 1;
	o = (size & ~65535ULL) - 65536;
	if (pread(fd, b, 4096, o) != 4096 || get(b) != 0xa92b4efc ||
	    csum90(b) != get(b + 152))
		return 1;
	if (raid0) {
		put(b + 28, 0);		/* level */
		put(b + 256, 0);	/* layout */
		put(b + 260, 65536);	/* chunk_size */
	} else {
		put(b + 132, get(b + 132) | 1 << MD_SB_BITMAP_PRESENT);
	}
	put(b + 152, csum90(b));
	if (pwrite(fd, b, 4096, o) != 4096 || fsync(fd))
		return 1;
	printf("%s: superblock at %lld, state %#x\n", dev, (long long)o,
	       get(b + 132));
	return close(fd);
}

int main(int argc, char **argv)
{
	unsigned char b[4096];
	int fd, i;

	if (argc == 4 && !strcmp(argv[1], "file")) {
		int md = open(argv[2], O_RDONLY);

		fd = open(argv[3], O_RDWR);
		if (md < 0 || fd < 0 || ioctl(md, SET_BITMAP_FILE, fd)) {
			perror("SET_BITMAP_FILE");
			return 1;
		}
		return 0;
	}
	for (i = 2; i < argc; i++) {
		int raid0 = !strcmp(argv[1], "raid0_90");

		if (raid0 || !strcmp(argv[1], "bitmap90")) {
			if (edit90(argv[i], raid0)) {
				fprintf(stderr, "%s: failed\n", argv[i]);
				return 1;
			}
			continue;
		}
		fd = open(argv[i], O_RDWR);
		if (fd < 0 || pread(fd, b, 4096, 4096) != 4096) {
			perror(argv[i]);
			return 1;
		}
		if (get(b) != 0xa92b4efc || get(b + 220) > 1920 ||
		    csum(b) != get(b + 216)) {
			fprintf(stderr, "%s: no valid superblock\n", argv[i]);
			return 1;
		}
		put(b + 8, get(b + 8) | 1);
		put(b + 96, 8);
		put(b + 216, csum(b));
		if (pwrite(fd, b, 4096, 4096) != 4096 || fsync(fd)) {
			perror(argv[i]);
			return 1;
		}
		printf("%s: feature_map %u bitmap_offset %d\n", argv[i],
		       get(b + 8), (int)get(b + 96));
		close(fd);
	}
	return 0;
}
