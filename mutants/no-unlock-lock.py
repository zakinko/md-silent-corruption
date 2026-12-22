# the disk is not locked from looking for a refusal to recording one
s = open('sed.c').read()
a = 'locked = sed_lock_disk(&w, devname, false) > 0;'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, 'locked = false;'))
