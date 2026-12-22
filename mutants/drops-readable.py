# a member of an array this host does not know left out though it reads
s = open('sed.c').read()
a = 'rv = sed_data_readable(info, devname) ? 0 : -1;'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, 'rv = -1;'))
