/*
 * Wait for a sysfs_notify() event on one sysfs attribute.
 * Usage: sysfs-wait <file> <timeout-seconds>
 *
 * Prints "ARMED" once the file has been read and the wait has begun, then
 * "EVENT <contents>" and exits 0 when the event arrives, or "TIMEOUT" and
 * exits 1.  busybox has no way to poll a sysfs file for POLLPRI.
 */
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	char buf[4096];
	struct pollfd p;
	ssize_t n;
	int fd;

	if (argc != 3) {
		fprintf(stderr, "usage: sysfs-wait file timeout-seconds\n");
		return 2;
	}
	fd = open(argv[1], O_RDONLY);
	if (fd < 0) {
		perror(argv[1]);
		return 2;
	}
	/* a sysfs file has to be read before poll() waits for the next event */
	if (read(fd, buf, sizeof(buf)) < 0) {
		perror("read");
		return 2;
	}
	printf("ARMED\n");
	fflush(stdout);
	p.fd = fd;
	p.events = POLLPRI | POLLERR;
	p.revents = 0;
	if (poll(&p, 1, atoi(argv[2]) * 1000) <= 0) {
		printf("TIMEOUT\n");
		return 1;
	}
	lseek(fd, 0, SEEK_SET);
	n = read(fd, buf, sizeof(buf) - 1);
	if (n < 0)
		n = 0;
	buf[n] = 0;
	buf[strcspn(buf, "\n")] = 0;
	printf("EVENT %s\n", buf);
	return 0;
}
