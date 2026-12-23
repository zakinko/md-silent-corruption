/*
 * readers <dev> <chunk KiB> <rows>
 *
 * Reads 4 KiB blocks of a three disk left-symmetric RAID5 with O_DIRECT,
 * eight threads on the data of disk 0 and eight on that of disk 1, all
 * started together.  Errors are expected and only counted.
 */
#define _GNU_SOURCE
#include <err.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define PER_DISK 8

static int fd, chunk, rows, bad;
static pthread_barrier_t start;

static void *reader(void *arg)
{
	int id = (int)(long)arg, disk = id / PER_DISK, n = id % PER_DISK;
	int r, k, pd, off;
	void *buf;

	if (posix_memalign(&buf, 4096, 4096))
		errx(1, "memory");
	pthread_barrier_wait(&start);
	for (r = n; r < rows; r += PER_DISK) {
		pd = 2 - r % 3;
		if (pd == disk)
			continue;
		k = (disk - pd - 1 + 3) % 3;
		for (off = 0; off < chunk; off += 4096)
			if (pread(fd, buf, 4096, ((off_t)r * 2 + k) * chunk + off) != 4096)
				__atomic_add_fetch(&bad, 1, __ATOMIC_RELAXED);
	}
	return NULL;
}

int main(int argc, char **argv)
{
	pthread_t t[2 * PER_DISK];
	long i;

	if (argc != 4)
		errx(1, "usage");
	fd = open(argv[1], O_RDONLY | O_DIRECT);
	if (fd < 0)
		err(1, "%s", argv[1]);
	chunk = atoi(argv[2]) * 1024;
	rows = atoi(argv[3]);
	pthread_barrier_init(&start, NULL, 2 * PER_DISK);
	for (i = 0; i < 2 * PER_DISK; i++)
		if (pthread_create(&t[i], NULL, reader, (void *)i))
			errx(1, "thread");
	for (i = 0; i < 2 * PER_DISK; i++)
		pthread_join(t[i], NULL);
	printf("%d\n", bad);
	return 0;
}
