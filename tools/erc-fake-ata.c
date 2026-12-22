/*
 * LD_PRELOAD shim for the mdadm ERC test: makes one scsi_debug disk look
 * like an ATA drive with SCT Error Recovery Control, answering the ATA
 * PASS-THROUGH (16) commands mdadm sends.
 *
 *   ERC_FAKE_DEV  the disk, e.g. sdb
 *   ERC_FAKE      ok | abort | slowabort (abort after 6 seconds) |
 *                 abortnz (abort any limit but 0) | gplabort (abort
 *                 WRITE LOG EXT, take SMART WRITE LOG) | timeout (let the
 *                 command timer run out on a limit of 70) | noread (take
 *                 the limit, answer a read back without the registers)
 *   ERC_FAKE_GPL  1 to report the GPL feature set in IDENTIFY word 84
 *   ERC_FAKE_SMARTOFF  1 to report SMART disabled in IDENTIFY word 85
 *   ERC_FAKE_LOG  file that gets one line per SCT command
 *   ERC_FAKE_HOLD while this file exists, a limit of 70 for reads is taken
 *                 but its answer held back; <file>.at is made then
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
#include <scsi/sg.h>

static int is_dev_fd(int fd)
{
	const char *dev = getenv("ERC_FAKE_DEV");
	char link[64], target[256];
	ssize_t n;

	if (!dev)
		return 0;
	snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
	n = readlink(link, target, sizeof(target) - 1);
	if (n <= 0)
		return 0;
	target[n] = 0;
	return strncmp(target, "/dev/", 5) == 0 && strcmp(target + 5, dev) == 0;
}

static int fake_vendor(const char *path)
{
	const char *dev = getenv("ERC_FAKE_DEV");
	char want[128];
	size_t lp, lw;
	int fd;

	if (!dev || !path)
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
	mode_t mode = 0;						\
	int fd = fake_vendor(path);					\
									\
	if (fd >= 0)							\
		return fd;						\
	if (flags & O_CREAT) {						\
		va_list ap;						\
		va_start(ap, flags);					\
		mode = va_arg(ap, mode_t);				\
		va_end(ap);						\
	}								\
	if (!real)							\
		real = dlsym(RTLD_NEXT, #name);				\
	return real(path, flags, mode);					\
}
WRAP_OPEN(open)
WRAP_OPEN(open64)

static unsigned int stored[3];

static void logit(const char *fmt, ...)
{
	const char *p = getenv("ERC_FAKE_LOG");
	va_list ap;
	FILE *f;

	if (!p || !(f = fopen(p, "a")))
		return;
	va_start(ap, fmt);
	vfprintf(f, fmt, ap);
	va_end(ap);
	fclose(f);
}

static void hold(void)
{
	const char *p = getenv("ERC_FAKE_HOLD");
	char at[256];
	int fd;

	if (!p || access(p, F_OK) != 0)
		return;
	snprintf(at, sizeof(at), "%s.at", p);
	fd = open(at, O_WRONLY | O_CREAT, 0644);
	if (fd >= 0)
		close(fd);
	while (access(p, F_OK) == 0)
		usleep(50000);
}

/* descriptor sense with an ATA Status Return descriptor */
static void sense(sg_io_hdr_t *h, int key, int asc, int ascq, int err,
		  int status, unsigned int count, unsigned int lba)
{
	unsigned char *s = h->sbp;

	memset(s, 0, h->mx_sb_len);
	s[0] = 0x72;
	s[1] = key;
	s[2] = asc;
	s[3] = ascq;
	s[7] = 14;
	s[8] = 0x09;
	s[9] = 0x0c;
	s[8 + 3] = err;
	s[8 + 5] = count & 0xff;
	s[8 + 7] = lba & 0xff;
	s[8 + 13] = status;
	h->sb_len_wr = 22 < h->mx_sb_len ? 22 : h->mx_sb_len;
	h->status = 0x02;
	h->masked_status = 0x01;
	h->driver_status = 0x08;
	h->info |= SG_INFO_CHECK;
}

static int fake(sg_io_hdr_t *h)
{
	unsigned char *c = h->cmdp, *b = h->dxferp;
	const char *mode = getenv("ERC_FAKE");
	unsigned int func, sel, val;

	h->status = h->masked_status = h->host_status = h->driver_status = 0;
	h->info = 0;
	h->sb_len_wr = 0;
	h->resid = 0;
	if (c[0] != 0x85)
		return -2;
	switch (c[14]) {
	case 0xe5:	/* CHECK POWER MODE: active */
		sense(h, 0x01, 0x00, 0x1d, 0, 0x50, 0xff, 0);
		return 0;
	case 0xec:	/* IDENTIFY DEVICE */
		memset(b, 0, h->dxfer_len);
		b[206 * 2] = 0x09;
		b[84 * 2] = getenv("ERC_FAKE_GPL") ? 0x20 : 0;
		b[84 * 2 + 1] = 0x40;
		/* words 85 and 87: SMART enabled, unless asked otherwise */
		b[85 * 2] = getenv("ERC_FAKE_SMARTOFF") ? 0 : 0x01;
		b[87 * 2 + 1] = 0x40;
		return 0;
	case 0xb0:
	case 0x3f:
		func = b[2] | b[3] << 8;
		sel = b[4] | b[5] << 8;
		val = b[6] | b[7] << 8;
		logit("cmd=%02x ext=%d func=%u sel=%u val=%u\n", c[14],
		      c[1] & 1, func, sel, val);
		if (mode && strcmp(mode, "slowabort") == 0)
			sleep(6);
		if (mode && strcmp(mode, "timeout") == 0 && func == 1 &&
		    val == 70) {
			sleep(h->timeout / 1000 + 1);
			sense(h, 0x0b, 0, 0, 0x04, 0x51, 0, 0);
			return 0;
		}
		if (mode && (strcmp(mode, "abort") == 0 ||
			     strcmp(mode, "slowabort") == 0 ||
			     (strcmp(mode, "abortnz") == 0 && func == 1 &&
			      val != 0) ||
			     (strcmp(mode, "gplabort") == 0 && c[14] == 0x3f))) {
			sense(h, 0x0b, 0, 0, 0x04, 0x51, 0, 0);
			return 0;
		}
		if (sel > 2)
			return -2;
		if (func == 1)
			stored[sel] = val;
		if (func == 1 && sel == 1 && val == 70)
			hold();
		if ((c[2] & 0x20) && !(mode && strcmp(mode, "noread") == 0))
			sense(h, 0x01, 0x00, 0x1d, 0, 0x50, stored[sel],
			      stored[sel] >> 8);
		return 0;
	}
	return -2;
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
	if (req == SG_IO && is_dev_fd(fd)) {
		rv = fake(arg);
		if (rv != -2)
			return rv;
	}
	if (!real)
		real = dlsym(RTLD_NEXT, "ioctl");
	return real(fd, req, arg);
}
