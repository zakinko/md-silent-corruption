# the same for a partition that is added by hand
s = open('Manage.c').read()
a = 'ranged = sed_was_named(dv->devname);'
assert s.count(a) == 1
open('Manage.c', 'w').write(s.replace(a, 'ranged = false;'))
