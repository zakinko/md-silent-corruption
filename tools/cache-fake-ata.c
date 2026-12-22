/*
 * LD_PRELOAD shim for the mdadm CACHE test: changes what one scsi_debug
 * disk answers to the commands mdadm sends it, and moves mdadm's clock.
 *
 *   CACHE_FAKE_DEV   the disk, e.g. sdb
 *   CACHE_FAKE       what it plays, or CACHE_FAKE_FILE, a file holding
 *                    that word, read on every command:
 *     ata            vendor "ATA"; CHECK POWER MODE through ATA
 *                    PASS-THROUGH(16) answers Active (FFh) in descriptor
 *                    sense; IDENTIFY DEVICE answers with word 85 from
 *                    CACHE_FAKE_W85 and word 87 from CACHE_FAKE_W87 (hex,
 *                    default 4000)
 *     standby        as ata, CHECK POWER MODE answers 00h
 *     standby_y      as ata, CHECK POWER MODE answers 01h (Standby_y)
 *     standbyfixed   as ata, 00h in fixed format sense data
 *     short          as ata, IDENTIFY returns 256 bytes of 512
 *     nopage         MODE SENSE rejected with ILLEGAL REQUEST
 *     ua             the first MODE SENSE gets UNIT ATTENTION
 *     ua3            every MODE SENSE gets UNIT ATTENTION
 *     recovered      MODE SENSE answered by the disk, with RECOVERED ERROR
 *     wfail          writes to the disk's cache_type fail (EIO)
 *     wnoop          writes to the disk's cache_type are dropped
 *     wmute          once its cache_type was written, the disk answers no
 *                    command (DID_NO_CONNECT)
 *     atamute        as ata, but once its cache_type was written the disk
 *                    times out, which libata reports as ABORTED COMMAND
 *     notready       TEST UNIT READY gets NOT READY
 *     eh             the SCSI hosts say they are in error handling
 *     rfail          reading the disk's data fails (EIO)
 *   CACHE_FAKE_LOG   file that gets "<opcode> <command>" per command sent
 *                    to the disk, and "w <H:C:T:L> <seconds>" per write
 *                    to any disk's cache_type ("t" for a "temporary"
 *                    one, which sends the disk nothing), and "r" per read() of the
 *                    disk's data
 *   CACHE_FAKE_CLOCK file holding seconds added to CLOCK_BOOTTIME and
 *                    CLOCK_MONOTONIC
 *   CACHE_FAKE_SLEEP file holding seconds added to CLOCK_BOOTTIME only,
 *                    as a suspend would
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <scsi/sg.h>

static char mode_buf[32];

static const char *mode(void)
{
	const char *p = getenv("CACHE_FAKE_FILE");
	const char *m = getenv("CACHE_FAKE");
	FILE *f;

	if (p && (f = fopen(p, "r"))) {
		if (!fgets(mode_buf, sizeof(mode_buf), f))
			mode_buf[0] = 0;
		fclose(f);
		mode_buf[strcspn(mode_buf, "\n")] = 0;
		return mode_buf;
	}
	return m ? m : "";
}

static int is(const char *m)
{
	return strcmp(mode(), m) == 0;
}

static int ata_like(void)
{
	return is("ata") || is("atamute") || is("standby") || is("standby_y") ||
		is("standbyfixed") || is("short");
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

/* A file holding @text. */
static int text_fd(const char *text)
{
	int fd = memfd_create("fake", 0);

	if (fd < 0)
		return -1;
	if (write(fd, text, strlen(text)) != (ssize_t)strlen(text)) {
		close(fd);
		return -1;
	}
	lseek(fd, 0, SEEK_SET);
	return fd;
}

static int fake_file(const char *path)
{
	const char *dev = getenv("CACHE_FAKE_DEV");
	char want[128];
	size_t lp, lw;

	if (!dev || !path)
		return -1;
	if (strncmp(path, "/sys/class/scsi_host/", 21) == 0 &&
	    strstr(path, "/state") && is("eh"))
		return text_fd("recovery\n");
	if (!ata_like())
		return -1;
	snprintf(want, sizeof(want), "/%s/device/vendor", dev);
	lp = strlen(path);
	lw = strlen(want);
	if (lp < lw || strcmp(path + lp - lw, want) != 0)
		return -1;
	return text_fd("ATA     \n");
}

#define WRAP_OPEN(name)							\
int name(const char *path, int flags, ...)				\
{									\
	static int (*real)(const char *, int, ...);			\
	mode_t m = 0;							\
	int fd = fake_file(path);					\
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

/* ATA status return (SAT), as libata gives it for CK_COND */
static void ata_return(sg_io_hdr_t *h, int count, int fixed)
{
	unsigned char *s = h->sbp;

	memset(s, 0, h->mx_sb_len);
	if (fixed) {
		s[0] = 0x70;
		s[2] = 0x01;		/* RECOVERED ERROR */
		s[6] = count;		/* INFORMATION: count */
		s[7] = 10;
		s[9] = 0;		/* LBA low */
		s[12] = 0x00;
		s[13] = 0x1d;		/* ATA PASS THROUGH INFORMATION AVAILABLE */
		h->sb_len_wr = 18 < h->mx_sb_len ? 18 : h->mx_sb_len;
	} else {
		s[0] = 0x72;
		s[1] = 0x01;
		s[3] = 0x1d;
		s[7] = 14;
		s[8] = 0x09;
		s[9] = 12;
		s[13] = count;
		s[21] = 0x50;		/* status: DRDY */
		h->sb_len_wr = 22 < h->mx_sb_len ? 22 : h->mx_sb_len;
	}
	h->status = 0x02;
	h->masked_status = 0x01;
	h->driver_status = 0x08;
}

static int ua_sent;
static int muted;

/* Return 0 when answered here, -2 to pass the command to the disk. */
static int fake(sg_io_hdr_t *h)
{
	unsigned char *c = h->cmdp, *b = h->dxferp;

	logit("%02x %02x\n", c[0], h->cmd_len == 16 ? c[14] : c[2]);
	h->status = h->masked_status = h->host_status = h->driver_status = 0;
	h->sb_len_wr = 0;
	h->resid = 0;
	if (muted && is("wmute")) {
		h->host_status = 0x01;	/* DID_NO_CONNECT */
		return 0;
	}
	if (muted && is("atamute")) {
		sense(h, 0x0b, 0x00);	/* ABORTED COMMAND */
		return 0;
	}
	if (is("notready") && c[0] == 0x00) {
		sense(h, 0x02, 0x04);	/* LOGICAL UNIT NOT READY */
		return 0;
	}
	if (ata_like() && c[0] == 0x85 && c[14] == 0xe5) {
		ata_return(h, is("standby") || is("standbyfixed") ? 0x00 :
			   is("standby_y") ? 0x01 : 0xff, is("standbyfixed"));
		return 0;
	}
	if (ata_like() && c[0] == 0x85 && c[14] == 0xec) {
		unsigned int w85 = strtoul(getenv("CACHE_FAKE_W85") ?: "0", 0, 16);
		unsigned int w87 = strtoul(getenv("CACHE_FAKE_W87") ?: "4000", 0, 16);

		memset(b, 0, h->dxfer_len);
		b[85 * 2] = w85 & 0xff;
		b[85 * 2 + 1] = w85 >> 8;
		b[87 * 2] = w87 & 0xff;
		b[87 * 2 + 1] = w87 >> 8;
		if (is("short"))
			h->resid = h->dxfer_len / 2;
		return 0;
	}
	if (c[0] != 0x1a && c[0] != 0x5a)
		return -2;
	if (is("nopage")) {
		sense(h, 0x05, 0x24);	/* INVALID FIELD IN CDB */
		return 0;
	}
	if ((is("ua") && !ua_sent) || is("ua3")) {
		ua_sent = 1;
		sense(h, 0x06, 0x29);	/* POWER ON OR RESET OCCURRED */
		return 0;
	}
	return -2;
}

static long file_secs(const char *env)
{
	const char *p = getenv(env);
	long add = 0;
	FILE *f;

	if (p && (f = fopen(p, "r"))) {
		if (fscanf(f, "%ld", &add) != 1)
			add = 0;
		fclose(f);
	}
	return add;
}

int clock_gettime(clockid_t id, struct timespec *ts)
{
	static int (*real)(clockid_t, struct timespec *);
	int rv;

	if (!real)
		real = dlsym(RTLD_NEXT, "clock_gettime");
	rv = real(id, ts);
	if (rv == 0 && (id == CLOCK_BOOTTIME || id == CLOCK_MONOTONIC))
		ts->tv_sec += file_secs("CACHE_FAKE_CLOCK");
	if (rv == 0 && id == CLOCK_BOOTTIME)
		ts->tv_sec += file_secs("CACHE_FAKE_SLEEP");
	return rv;
}

/*
 * The H:C:T:L of the disk whose cache_type @fd is open on, "" if it is
 * not one; *@dev set when it is CACHE_FAKE_DEV's.
 */
static void cache_type_of(int fd, char *hctl, size_t size, int *dev)
{
	const char *name = getenv("CACHE_FAKE_DEV");
	char link[64], path[512], want[PATH_MAX], devdir[128];
	const char *p, *q;
	ssize_t n;

	hctl[0] = 0;
	*dev = 0;
	snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
	n = readlink(link, path, sizeof(path) - 1);
	if (n <= 0)
		return;
	path[n] = 0;
	p = strstr(path, "/scsi_disk/");
	if (!p || !strstr(p, "/cache_type"))
		return;
	p += strlen("/scsi_disk/");
	q = strchr(p, '/');
	snprintf(hctl, size, "%.*s", (int)(q ? q - p : 0), p);
	if (!name)
		return;
	snprintf(devdir, sizeof(devdir), "/sys/block/%s/device", name);
	if (realpath(devdir, want) && strncmp(path, want, strlen(want)) == 0)
		*dev = 1;
}

ssize_t write(int fd, const void *buf, size_t len)
{
	static ssize_t (*real)(int, const void *, size_t);
	struct timespec ts;
	char hctl[64];
	int dev;

	if (!real)
		real = dlsym(RTLD_NEXT, "write");
	cache_type_of(fd, hctl, sizeof(hctl), &dev);
	if (hctl[0]) {
		clock_gettime(CLOCK_REALTIME, &ts);
		logit("%c %s %ld.%03ld\n",
		      len > 10 && !memcmp(buf, "temporary ", 10) ? 't' : 'w', hctl, (long)ts.tv_sec,
		      ts.tv_nsec / 1000000);
		if (dev && is("wfail")) {
			errno = EIO;
			return -1;
		}
		if (dev && is("wnoop"))
			return len;
		if (dev && (is("wmute") || is("atamute")))
			muted = 1;
	}
	return real(fd, buf, len);
}

ssize_t read(int fd, void *buf, size_t len)
{
	static ssize_t (*real)(int, void *, size_t);

	if (!real)
		real = dlsym(RTLD_NEXT, "read");
	if (is_dev_fd(fd)) {
		logit("r\n");
		if (is("rfail")) {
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
		if (rv == 0 && is("recovered") &&
		    (h->cmdp[0] == 0x1a || h->cmdp[0] == 0x5a) && !h->status) {
			int resid = h->resid;

			sense(h, 0x01, 0x00);	/* RECOVERED ERROR */
			h->resid = resid;
		}
		return rv;
	}
	return real(fd, req, arg);
}
