/*
 * Writers and readers that do what a checker of writes must not be fooled by.
 *
 *   wct flipw <dev> <count>	write a buffer that another thread changes
 *   wct flipr <dev> <count>	read into a buffer that another thread changes
 *   wct overlap <dev> <secs>	threads writing, reading, zeroing and
 *				discarding the same 64 blocks at once, in
 *				pieces that are not aligned to 4 KiB
 *   wct uevent <secs>		print the uevents of dm-write-check
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <linux/netlink.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define BUFSZ	65536
#define AREA	(16 << 20)
#define HOT	(64 * 4096)

static const char *dev;
static volatile int stop;
static int zeroes_ok, discards_ok, short_ok;

static void *flipper(void *arg)
{
	volatile unsigned char *buf = arg;
	unsigned int i = 0;

	/*
	 * A few bytes of every page, back and forth: a page that changed may
	 * be back to what it was when it is looked at again.
	 */
	while (!stop) {
		buf[(i * 4099) % BUFSZ] ^= 0xff;
		buf[(i * 4096 + 100) % BUFSZ] ^= 1;
		i++;
	}
	return NULL;
}

static int flip_io(int write, int count)
{
	static const int sizes[] = { 4096, 8192, 32768, 65536 };
	unsigned int seed = 1;
	pthread_t t;
	void *p;
	int fd, i;

	fd = open(dev, (write ? O_WRONLY : O_RDONLY) | O_DIRECT);
	if (fd < 0 || posix_memalign(&p, 4096, BUFSZ))
		return 1;
	memset(p, 0x11, BUFSZ);
	if (pthread_create(&t, NULL, flipper, p))
		return 1;
	for (i = 0; i < count; i++) {
		int len = sizes[rand_r(&seed) % 4];
		off_t off = (off_t)(rand_r(&seed) % (AREA / BUFSZ)) * BUFSZ;
		ssize_t r = write ? pwrite(fd, p, len, off) :
				    pread(fd, p, len, off);

		if (r != len) {
			perror(write ? "pwrite" : "pread");
			return 1;
		}
	}
	stop = 1;
	pthread_join(t, NULL);
	return close(fd) ? 1 : 0;
}

static void *overlapper(void *arg)
{
	unsigned int seed = (uintptr_t)arg, id = seed;
	void *p;
	int fd = open(dev, O_RDWR | O_DIRECT);

	if (fd < 0 || posix_memalign(&p, 4096, BUFSZ))
		return (void *)1;
	while (!stop) {
		int unit = short_ok && rand_r(&seed) % 4 == 0 ? 512 : 4096;
		int len = unit * (1 + rand_r(&seed) % 8);
		off_t off = (off_t)unit * (rand_r(&seed) % ((HOT - len) / unit));
		unsigned int what = rand_r(&seed) % 100;
		uint64_t range[2] = { off, len };
		int bad = 0;

		if (what < 55) {
			memset(p, id * 16 + what, len);
			bad = pwrite(fd, p, len, off) != len;
		} else if (what < 96) {
			bad = pread(fd, p, len, off) != len;
		} else if (what < 98) {
			bad = zeroes_ok && ioctl(fd, BLKZEROOUT, range);
		} else {
			bad = discards_ok && ioctl(fd, BLKDISCARD, range);
		}
		if (bad) {
			fprintf(stderr, "overlap: op %u at %lld+%d: %s\n", what,
				(long long)off, len, strerror(errno));
			return (void *)1;
		}
	}
	return NULL;
}

static int overlap(int secs)
{
	uint64_t range[2] = { 0, 4096 };
	pthread_t t[8];
	void *r;
	int i, fd, lbs = 0, rc = 0;

	fd = open(dev, O_RDWR | O_DIRECT);
	if (fd < 0 || ioctl(fd, BLKSSZGET, &lbs))
		return 1;
	short_ok = lbs == 512;
	zeroes_ok = !ioctl(fd, BLKZEROOUT, range);
	discards_ok = !ioctl(fd, BLKDISCARD, range);
	printf("overlap: short %d zeroes %d discards %d\n", short_ok,
	       zeroes_ok, discards_ok);
	fflush(stdout);
	close(fd);
	for (i = 0; i < 8; i++)
		if (pthread_create(&t[i], NULL, overlapper,
				   (void *)(uintptr_t)(i + 1)))
			return 1;
	sleep(secs);
	stop = 1;
	for (i = 0; i < 8; i++) {
		pthread_join(t[i], &r);
		if (r)
			rc = 1;
	}
	return rc;
}

static int uevent(int secs)
{
	struct sockaddr_nl a = { .nl_family = AF_NETLINK, .nl_groups = 1 };
	time_t end = time(NULL) + secs;
	char buf[8192];
	int s = socket(AF_NETLINK, SOCK_DGRAM, NETLINK_KOBJECT_UEVENT);

	if (s < 0 || bind(s, (void *)&a, sizeof(a)))
		return 1;
	while (time(NULL) < end) {
		struct pollfd p = { .fd = s, .events = POLLIN };
		int hit = 0;
		ssize_t n, i;

		if (poll(&p, 1, 500) <= 0)
			continue;
		n = recv(s, buf, sizeof(buf) - 1, 0);
		if (n <= 0)
			continue;
		buf[n] = 0;
		for (i = 0; i < n; i += strlen(buf + i) + 1)
			hit |= !strncmp(buf + i, "DM_WRITE_CHECK=", 15);
		if (!hit)
			continue;
		for (i = 0; i < n; i++)
			if (!buf[i])
				buf[i] = ' ';
		printf("uevent: %s\n", buf);
		fflush(stdout);
	}
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 3 && !strcmp(argv[1], "uevent"))
		return uevent(atoi(argv[2]));
	if (argc != 4)
		return 2;
	dev = argv[2];
	if (!strcmp(argv[1], "flipw"))
		return flip_io(1, atoi(argv[3]));
	if (!strcmp(argv[1], "flipr"))
		return flip_io(0, atoi(argv[3]));
	if (!strcmp(argv[1], "overlap"))
		return overlap(atoi(argv[3]));
	return 2;
}
