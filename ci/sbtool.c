/*
 * sbtool bitmap <dev>...		claim a bitmap 8 sectors after a v1.2
 *					superblock and fix the checksum
 * sbtool file <md> <file>		SET_BITMAP_FILE
 */
#include <endian.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/major.h>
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
