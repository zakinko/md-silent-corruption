/* Unit checks of replace.c's decoders on hand-made buffers. */
#include "replace.c"

static int fails;

static void expect(const char *what, int got, int want)
{
	printf("%-40s %2d %s\n", what, got, got == want ? "ok" : "FAIL");
	if (got != want)
		fails++;
}

static int ie(unsigned char asc, unsigned char ascq)
{
	unsigned char b[LOG_BUF_LEN] = { LOG_PAGE_IE, 0, 0, 8, 0, 0, 3, 4, asc, ascq };

	return ie_page_failing(b);
}

static int desc(unsigned char mid, unsigned char high)
{
	unsigned char s[RPL_SENSE_LEN] = { 0x72 };

	s[7] = 14; s[8] = 0x09; s[9] = 12; s[8 + 13] = 0x50;
	s[8 + 9] = mid; s[8 + 11] = high;
	return ata_status_from_sense(s, 22);
}

static int fixed(unsigned char mid, unsigned char high, unsigned char ascq)
{
	unsigned char s[RPL_SENSE_LEN] = { 0x70 };

	s[4] = 0x50; s[12] = 0; s[13] = ascq;
	s[10] = mid; s[11] = high;
	return ata_status_from_sense(s, 18);
}

int main(void)
{
	expect("IE 00/00 none", ie(0x00, 0x00), 0);
	expect("IE 0B/01 temperature warning", ie(0x0b, 0x01), 0);
	expect("IE 5D/FF failure prediction (test)", ie(0x5d, 0xff), 1);
	expect("IE 5D/10 failure prediction", ie(0x5d, 0x10), 1);
	expect("desc 4F/C2 good", desc(0x4f, 0xc2), 0);
	expect("desc F4/2C failing", desc(0xf4, 0x2c), 1);
	expect("desc other", desc(0x00, 0x00), -1);
	expect("fixed 4F/C2 good", fixed(0x4f, 0xc2, 0x1d), 0);
	expect("fixed F4/2C failing", fixed(0xf4, 0x2c, 0x1d), 1);
	expect("fixed without 00/1D", fixed(0xf4, 0x2c, 0x00), -1);
	{
		unsigned char d[RPL_SENSE_LEN] = { 0x72 };
		unsigned char f[RPL_SENSE_LEN] = { 0x70 };
		unsigned char c = 0xaa, m, h;

		d[7] = 14; d[8] = 0x09; d[9] = 12; d[8 + 5] = 0x00; d[8 + 13] = 0x50;
		expect("desc count standby", ata_regs_from_sense(d, 22, &c, &m, &h) && c == 0, 1);
		expect("desc cut short by sb_len_wr", ata_regs_from_sense(d, 20, &c, &m, &h), 0);
		d[8 + 13] = 0;
		expect("desc without status", ata_regs_from_sense(d, 22, &c, &m, &h), 0);
		d[8 + 13] = 0x50; d[9] = 10;
		expect("desc wrong length", ata_regs_from_sense(d, 22, &c, &m, &h), 0);
		f[4] = 0x50; f[6] = 0xff; f[13] = 0x1d;
		expect("fixed count active", ata_regs_from_sense(f, 18, &c, &m, &h) && c == 0xff, 1);
		expect("fixed cut short", ata_regs_from_sense(f, 12, &c, &m, &h), 0);
		f[4] = 0;
		expect("fixed without status", ata_regs_from_sense(f, 18, &c, &m, &h), 0);
	}
	{
		/* an information descriptor (00h, 0Ah) before the ATA one */
		unsigned char d[RPL_SENSE_LEN] = { 0x72 };
		unsigned char c, m, h;

		d[7] = 26; d[8] = 0x00; d[9] = 0x0a;
		d[20] = 0x09; d[21] = 12; d[20 + 9] = 0xf4; d[20 + 11] = 0x2c;
		d[20 + 13] = 0x50;
		expect("desc ATA second", ata_regs_from_sense(d, 34, &c, &m, &h) &&
		       m == 0xf4 && h == 0x2c, 1);
	}
	{
		unsigned char d[RPL_SECTOR] = {0};

		expect("smart checksum all zero", smart_checksum_ok(d), 1);
		d[0] = 1;
		expect("smart checksum off by one", smart_checksum_ok(d), 0);
		d[RPL_SECTOR - 1] = 0xff;
		expect("smart checksum fixed by last byte", smart_checksum_ok(d), 1);
		d[SMART_ATTR_OFFSET] = SMART_ID_REALLOCATED;
		d[SMART_ATTR_OFFSET + SMART_ATTR_RAW] = 37;
		expect("smart_raw attr 5", (int)smart_raw(d, SMART_ID_REALLOCATED), 37);
		expect("smart_raw absent 197", smart_raw(d, SMART_ID_PENDING) == ULLONG_MAX, 1);
	}
	{
		unsigned char f[RPL_SENSE_LEN] = { 0x70, 0, 0x06 };
		unsigned char d[RPL_SENSE_LEN] = { 0x72, 0x06 };
		unsigned char n[RPL_SENSE_LEN] = { 0 };

		expect("sense key fixed unit attention", sense_key(f), 6);
		expect("sense key desc unit attention", sense_key(d), 6);
		expect("sense key without sense", sense_key(n), 0);
	}
	{
		unsigned char d[RPL_SENSE_LEN] = { 0x72 };
		unsigned char f[RPL_SENSE_LEN] = { 0x70 };
		unsigned char c, m, h;

		d[7] = 14; d[8] = 0x09; d[9] = 12; d[8 + 13] = 0x51;
		expect("desc status ERR", ata_regs_from_sense(d, 22, &c, &m, &h), 0);
		f[4] = 0x51; f[13] = 0x1d;
		expect("fixed status ERR", ata_regs_from_sense(f, 18, &c, &m, &h), 0);
	}
	{
		unsigned char b[LOG_BUF_LEN] = { LOG_PAGE_IE, 0, 0, 8, 0, 0, 3, 1, 0x5d, 0 };

		expect("IE parameter too short", ie_page_failing(b), -1);
		b[7] = 4; b[3] = 4;
		expect("IE page too short", ie_page_failing(b), -1);
	}
	{
		unsigned char f[RPL_SENSE_LEN] = { 0x70, 0, 0x02 };
		unsigned char d[RPL_SENSE_LEN] = { 0x72, 0x02, 0x04 };

		f[12] = 0x04;
		expect("sense fixed not ready", sense_key(f) == 2 && sense_asc(f) == 4, 1);
		expect("sense desc not ready", sense_key(d) == 2 && sense_asc(d) == 4, 1);
		d[0] = 0x73;
		expect("sense desc deferred", sense_key(d), 2);
	}
	{
		unsigned char f[RPL_SENSE_LEN] = { 0x70, 0, 0x02 };
		unsigned char d[RPL_SENSE_LEN] = { 0x72, 0x02, 0x04, 0x02 };

		f[12] = 0x04; f[13] = 0x02;
		expect("spun down fixed 04/02", sense_spun_down(f), 1);
		expect("spun down desc 04/02", sense_spun_down(d), 1);
		f[13] = 0x11;
		expect("spun down 04/11", sense_spun_down(f), 1);
		f[13] = 0x1c;
		expect("spun down 04/1C", sense_spun_down(f), 1);
		f[13] = 0x0b;
		expect("ALUA standby 04/0B not spun down", sense_spun_down(f), 0);
		f[13] = 0x01;
		expect("becoming ready 04/01 not spun down", sense_spun_down(f), 0);
		d[1] = 0x06;
		expect("unit attention not spun down", sense_spun_down(d), 0);
	}
	expect("ident same kind differs", ident_differs("wwid:a", "wwid:b"), 1);
	expect("ident other kind", ident_differs("wwid:a", "serial:61"), 0);
	expect("ident same", ident_differs("serial:61", "serial:61"), 0);
	expect("ident empty", ident_differs("", "serial:61"), 0);
	return fails != 0;
}
