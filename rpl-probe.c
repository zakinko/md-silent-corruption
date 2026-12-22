/*
 * Read-only probe of replace.c's ATA and SCSI paths on real drives:
 * prints what the monitor's reads would see, writes nothing to md.
 * Only CHECK POWER MODE, SMART RETURN STATUS, SMART READ DATA and
 * LOG SENSE are sent.  The disk's identity is not printed.
 */
#include "replace.c"

int main(int argc, char **argv)
{
	int a;

	for (a = 1; a < argc; a++) {
		unsigned char data[RPL_SECTOR];
		char disk[NAME_MAX];
		struct stat st;
		int fd, i;

		if (stat(argv[a], &st) < 0 || !S_ISBLK(st.st_mode)) {
			printf("%s: not a block device\n", argv[a]);
			continue;
		}
		if (!whole_disk_name(st.st_rdev, disk, sizeof(disk))) {
			printf("%s: no whole disk\n", argv[a]);
			continue;
		}
		printf("%s: disk=%s is_ata=%d is_usb=%d not_a_drive=%d\n",
		       argv[a], disk, is_ata(disk), is_usb(disk),
		       not_a_drive(disk));
		fd = open_disk(disk);
		if (fd < 0) {
			printf("  cannot open\n");
			continue;
		}
		/* each read gets the pass's whole budget */
		rpl_pass_start = rpl_now_ms();
		printf("  ata_ask (CHECK POWER MODE, then RETURN STATUS)=%d\n",
		       ata_ask(fd));
		rpl_pass_start = rpl_now_ms();
		printf("  scsi_ie_failing=%d\n", scsi_ie_failing(fd));
		rpl_pass_start = rpl_now_ms();
		memset(data, 0, sizeof(data));
		i = ata_smart_read_data(fd, data);
		printf("  ata_smart_read_data=%d\n", i);
		if (i == 0)
			for (i = 0; i < RPL_NR_ATTRS; i++) {
				unsigned long long v = smart_raw(data, rpl_attr_id[i]);

				if (v == ULLONG_MAX)
					printf("  attr %u: absent\n", rpl_attr_id[i]);
				else
					printf("  attr %u: raw %llu\n", rpl_attr_id[i], v);
			}
		close(fd);
	}
	return 0;
}
