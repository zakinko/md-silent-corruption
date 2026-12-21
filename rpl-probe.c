/*
 * Read-only probe of replace.c's ATA and SCSI paths on real drives:
 * prints what predict_failure() would see, writes nothing to md.
 */
#include "replace.c"

int main(int argc, char **argv)
{
	int a;

	for (a = 1; a < argc; a++) {
		unsigned char data[RPL_SECTOR];
		char disk[NAME_MAX];
		struct stat st;
		int fd, i, ata;

		if (stat(argv[a], &st) < 0 || !S_ISBLK(st.st_mode)) {
			printf("%s: not a block device\n", argv[a]);
			continue;
		}
		fd = open_whole_disk(st.st_rdev, disk, sizeof(disk));
		if (fd < 0) {
			printf("%s: cannot open whole disk\n", argv[a]);
			continue;
		}
		printf("%s: disk=%s is_ata=%d\n", argv[a], disk, is_ata(disk));
		ata = ata_smart_failing(fd);
		printf("  ata_smart_failing=%d\n", ata);
		printf("  scsi_ie_failing=%d\n", scsi_ie_failing(fd));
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
