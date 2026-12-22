/*
 * LD_PRELOAD shim for the mdadm CACHE test: changes what one scsi_debug
 * disk answers to the commands mdadm sends it.
 *
 *   CACHE_FAKE_DEV  the disk, e.g. sdb
 *   CACHE_FAKE      ata     vendor "ATA"; IDENTIFY DEVICE through ATA
 *                           PASS-THROUGH(16) answered with word 85 from
 *                           CACHE_FAKE_W85 (hex) and word 87 = 4000h;
 *                           CHECK POWER MODE answers Active (FFh)
 *                   standby as ata, but CHECK POWER MODE answers
 *                           Standby (00h)
 *                   nopage  MODE SENSE rejected with ILLEGAL REQUEST
 *                   ua      the first MODE SENSE gets UNIT ATTENTION
 *                   recovered  MODE SENSE is answered by the disk, but
 *                           with CHECK CONDITION and RECOVERED ERROR
 *                   wfail   writes to the disk's cache_type fail (EIO)
 *   CACHE_FAKE_CLOCK  file holding seconds added to CLOCK_BOOTTIME and
 *                     CLOCK_MONOTONIC, read on every call
 *   CACHE_FAKE_LOG  file that gets one line per command seen, and "w"
 *                   per write to the disk's cache_type
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <scsi/sg.h>
#include <errno.h>
#include <time.h>

static const char *mode(void)
{
	const char *m = getenv("CACHE_FAKE");

	return m ? m : "";
}

static int is_dev_fd(int fd)
{
	const char *dev = getenv("CACHE_FAKE_DEV");
	char path[128], buf[32];
	unsigned int ma, mi;
	struct stat st;
	FILE *f;
	int ok;

	if (!dev || fstat(fd, &st) != 0 || !S_ISBLK(st.st_mode))
		return 0;
	snprintf(path, sizeof(path), "/sys/block/%s/dev", dev);
	f = fopen(path, "r");
	if (!f)
		return 0;
	ok = fgets(buf, sizeof(buf), f) && sscanf(buf, "%u:%u", &ma, &mi) == 2;
	fclose(f);
	return ok && st.st_rdev == makedev(ma, mi);
}

static int fake_vendor(const char *path)
{
	const char *dev = getenv("CACHE_FAKE_DEV");
	char want[128];
	size_t lp, lw;
	int fd;

	if (!dev || !path || (strcmp(mode(), "ata") != 0 &&
			      strcmp(mode(), "standby") != 0))
		return -1;
	snprintf(want, sizeof(want), "/%s/device/vendor", dev);
	lp = strlen(path);
	lw = strlen(want);
	if (lp < lw || strcmp(path + lp - lw, want) != 0)
		return -1;
	fd = memfd_create("vendor", 0);
	if (fd < 0)
		return -1;
	if (write(fd, "ATA     \n", 9) != 9) {
		close(fd);
		return -1;
	}
	lseek(fd, 0, SEEK_SET);
	return fd;
}

#define WRAP_OPEN(name)							\
int name(const char *path, int flags, ...)				\
{									\
	static int (*real)(const char *, int, ...);			\
	mode_t m = 0;							\
	int fd = fake_vendor(path);					\
									\
	if (fd >= 0)							\
		return fd;						\
	if (flags & O_CREAT) {						\
		va_list ap;						\
		va_start(ap, flags);					\
		m = va_arg(ap, mode_t);					\
		va_end(ap);						\
	}								\
	if (!real)							\
		real = dlsym(RTLD_NEXT, #name);				\
	return real(path, flags, m);					\
}
WRAP_OPEN(open)
WRAP_OPEN(open64)

static void logit(const char *fmt, ...)
{
	const char *p = getenv("CACHE_FAKE_LOG");
	va_list ap;
	FILE *f;

	if (!p || !(f = fopen(p, "a")))
		return;
	va_start(ap, fmt);
	vfprintf(f, fmt, ap);
	va_end(ap);
	fclose(f);
}

/* fixed format sense data */
static void sense(sg_io_hdr_t *h, int key, int asc)
{
	unsigned char *s = h->sbp;

	memset(s, 0, h->mx_sb_len);
	s[0] = 0x70;
	s[2] = key;
	s[7] = 10;
	s[12] = asc;
	h->sb_len_wr = 18 < h->mx_sb_len ? 18 : h->mx_sb_len;
	h->status = 0x02;
	h->masked_status = 0x01;
	h->driver_status = 0x08;
}

/* ATA status return descriptor (SAT), as libata gives it for CK_COND */
static void ata_return(sg_io_hdr_t *h, int count)
{
	unsigned char *s = h->sbp;

	memset(s, 0, h->mx_sb_len);
	s[0] = 0x72;
	s[1] = 0x01;		/* RECOVERED ERROR */
	s[3] = 0x1d;		/* ATA PASS THROUGH INFORMATION AVAILABLE */
	s[7] = 14;
	s[8] = 0x09;
	s[9] = 12;
	s[13] = count;
	s[21] = 0x50;		/* status: DRDY */
	h->sb_len_wr = 22 < h->mx_sb_len ? 22 : h->mx_sb_len;
	h->status = 0x02;
	h->masked_status = 0x01;
	h->driver_status = 0x08;
}

static int ua_sent;

/* Return 0 when answered here, -2 to pass the command to the disk. */
static int fake(sg_io_hdr_t *h)
{
	unsigned char *c = h->cmdp, *b = h->dxferp;

	logit("%02x %02x\n", c[0], h->cmd_len == 16 ? c[14] : c[2]);
	h->status = h->masked_status = h->host_status = h->driver_status = 0;
	h->sb_len_wr = 0;
	h->resid = 0;
	if ((strcmp(mode(), "ata") == 0 || strcmp(mode(), "standby") == 0) &&
	    c[0] == 0x85 && c[14] == 0xe5) {
		ata_return(h, strcmp(mode(), "standby") == 0 ? 0x00 : 0xff);
		return 0;
	}
	if ((strcmp(mode(), "ata") == 0 || strcmp(mode(), "standby") == 0) &&
	    c[0] == 0x85 && c[14] == 0xec) {
		unsigned int w85 = strtoul(getenv("CACHE_FAKE_W85") ?: "0", 0, 16);

		memset(b, 0, h->dxfer_len);
		b[85 * 2] = w85 & 0xff;
		b[85 * 2 + 1] = w85 >> 8;
		b[87 * 2 + 1] = 0x40;
		return 0;
	}
	if (c[0] != 0x1a && c[0] != 0x5a)
		return -2;
	if (strcmp(mode(), "nopage") == 0) {
		sense(h, 0x05, 0x24);	/* INVALID FIELD IN CDB */
		return 0;
	}
	if (strcmp(mode(), "ua") == 0 && !ua_sent) {
		ua_sent = 1;
		sense(h, 0x06, 0x29);	/* POWER ON OR RESET OCCURRED */
		return 0;
	}
	return -2;
}

int clock_gettime(clockid_t id, struct timespec *ts)
{
	static int (*real)(clockid_t, struct timespec *);
	const char *p = getenv("CACHE_FAKE_CLOCK");
	long add = 0;
	FILE *f;
	int rv;

	if (!real)
		real = dlsym(RTLD_NEXT, "clock_gettime");
	rv = real(id, ts);
	if (rv == 0 && p && (id == CLOCK_BOOTTIME || id == CLOCK_MONOTONIC) &&
	    (f = fopen(p, "r"))) {
		if (fscanf(f, "%ld", &add) == 1)
			ts->tv_sec += add;
		fclose(f);
	}
	return rv;
}

static int is_dev_cache_type(int fd)
{
	const char *dev = getenv("CACHE_FAKE_DEV");
	char link[64], path[512], want[512], devdir[128];
	ssize_t n;

	if (!dev)
		return 0;
	snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
	n = readlink(link, path, sizeof(path) - 1);
	if (n <= 0)
		return 0;
	path[n] = 0;
	snprintf(devdir, sizeof(devdir), "/sys/block/%s/device", dev);
	if (!realpath(devdir, want) || strlen(want) + 12 >= sizeof(want))
		return 0;
	strcat(want, "/scsi_disk/");
	return strncmp(path, want, strlen(want)) == 0 &&
		strstr(path, "/cache_type") != NULL;
}

ssize_t write(int fd, const void *buf, size_t len)
{
	static ssize_t (*real)(int, const void *, size_t);

	if (!real)
		real = dlsym(RTLD_NEXT, "write");
	if (is_dev_cache_type(fd)) {
		logit("w\n");
		if (strcmp(mode(), "wfail") == 0) {
			errno = EIO;
			return -1;
		}
	}
	return real(fd, buf, len);
}

int ioctl(int fd, unsigned long req, ...)
{
	static int (*real)(int, unsigned long, ...);
	va_list ap;
	void *arg;
	int rv;

	va_start(ap, req);
	arg = va_arg(ap, void *);
	va_end(ap);
	if (!real)
		real = dlsym(RTLD_NEXT, "ioctl");
	if (req == SG_IO && is_dev_fd(fd)) {
		sg_io_hdr_t *h = arg;

		rv = fake(arg);
		if (rv != -2)
			return rv;
		rv = real(fd, req, arg);
		if (rv == 0 && strcmp(mode(), "recovered") == 0 &&
		    (h->cmdp[0] == 0x1a || h->cmdp[0] == 0x5a) && !h->status) {
			int resid = h->resid;

			sense(h, 0x01, 0x00);	/* RECOVERED ERROR */
			h->resid = resid;
		}
		return rv;
	}
	return real(fd, req, arg);
}
