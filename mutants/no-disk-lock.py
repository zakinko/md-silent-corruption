# only the map lock keeps two mdadm apart
s = open('sed.c').read()
a = 'if (sed_locate(fd, devname, &w) || sed_lock_disk(&w, devname, true) < 0)'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, 'if (sed_locate(fd, devname, &w))'))
