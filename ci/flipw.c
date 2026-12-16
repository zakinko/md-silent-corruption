/*
 * Write the same 64 KiB buffer to <dev> with O_DIRECT, <count> times over
 * the first 16 MiB, while a second thread keeps changing its bytes.  The
 * device is given whatever the buffer holds at the moment it is read, so
 * md must not compare what it reads back with the buffer afterwards.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define BS	65536

static volatile unsigned char *buf;
static volatile int stop;

static void *flip(void *arg)
{
	unsigned int i = 0;

	(void)arg;
	while (!stop)
		buf[(i++ * 4099) % BS]++;
	return NULL;
}

int main(int argc, char **argv)
{
	pthread_t t;
	void *p;
	int fd, i, n;

	if (argc != 3)
		return 2;
	n = atoi(argv[2]);
	fd = open(argv[1], O_WRONLY | O_DIRECT);
	if (fd < 0 || posix_memalign(&p, 4096, BS))
		return 1;
	buf = p;
	if (pthread_create(&t, NULL, flip, NULL))
		return 1;
	for (i = 0; i < n; i++)
		if (pwrite(fd, p, BS, (off_t)(i % 256) * BS) != BS) {
			perror("pwrite");
			return 1;
		}
	stop = 1;
	pthread_join(t, NULL);
	return close(fd) ? 1 : 0;
}
