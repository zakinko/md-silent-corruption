# only the map lock keeps two mdadm apart
s = open('sed.c').read()
a = 'if (sed_locate(fd, devname, &w) || sed_lock_disk(&w, devname))'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, '(void)sed_lock_disk;\n	if (sed_locate(fd, devname, &w))'))
