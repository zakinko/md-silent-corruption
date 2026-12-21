/*
 * Read what an ATA disk says about SCT Error Recovery Control: IDENTIFY
 * DEVICE word 206 and the current read and write timers (ACS-3 r5 8.3.3,
 * function code 0002h), the same way smartctl -l scterc does.  For checking
 * the mdadm ERC line on real disks; not part of the patch.
 */
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <scsi/sg.h>

static int pt16(int fd, int out, int ck, unsigned char cmd, unsigned char feat,
		unsigned char *buf, unsigned char *sense)
{
	unsigned char cdb[16] = {0};
	sg_io_hdr_t sg = {0};

	cdb[0] = 0x85;
	cdb[1] = (out ? 5 : 4) << 1;
	cdb[2] = (ck ? 0x20 : 0) | (out ? 0x06 : 0x0e);
	cdb[4] = feat;
	cdb[6] = 1;
	if (cmd == 0xb0) {
		cdb[8] = 0xe0;
		cdb[10] = 0x4f;
		cdb[12] = 0xc2;
	}
	cdb[14] = cmd;
	sg.interface_id = 'S';
	sg.cmd_len = 16;
	sg.cmdp = cdb;
	sg.mx_sb_len = 32;
	sg.sbp = sense;
	sg.dxfer_direction = out ? SG_DXFER_TO_DEV : SG_DXFER_FROM_DEV;
	sg.dxfer_len = 512;
	sg.dxferp = buf;
	sg.timeout = 30000;
	return ioctl(fd, SG_IO, &sg);
}

static int get_timer(int fd, int sel)
{
	unsigned char buf[512] = {0}, sense[32] = {0};
	unsigned char *d;

	buf[0] = 3;		/* action: Error Recovery Control */
	buf[2] = 2;		/* function: get */
	buf[4] = (unsigned char)sel;
	if (pt16(fd, 1, 1, 0xb0, 0xd6, buf, sense) < 0)
		return -1;
	/* descriptor sense, ATA Status Return descriptor */
	if ((sense[0] & 0x7f) != 0x72 || sense[8] != 0x09)
		return -2;
	d = sense + 8;
	return d[5] | d[7] << 8;	/* COUNT(7:0), LBA(7:0) */
}

int main(int argc, char **argv)
{
	int i;

	for (i = 1; i < argc; i++) {
		unsigned char id[512] = {0}, sense[32];
		int fd = open(argv[i], O_RDONLY | O_NONBLOCK);
		unsigned int w;

		if (fd < 0) {
			perror(argv[i]);
			continue;
		}
		if (pt16(fd, 0, 0, 0xec, 0, id, sense) < 0) {
			printf("%s: IDENTIFY failed\n", argv[i]);
			close(fd);
			continue;
		}
		w = id[412] | id[413] << 8;
		printf("%s: word206=0x%04x sct=%u erc=%u read=%d write=%d\n",
		       argv[i], w, w & 1, (w >> 3) & 1,
		       get_timer(fd, 1), get_timer(fd, 2));
		close(fd);
	}
	return 0;
}
