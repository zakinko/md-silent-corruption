# a refusal by a drive whose state is unknown is not recorded
s = open('sed.c').read()
a = 'rv = sed_unlock(fd, &key, devname, true, &status);'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, 'rv = sed_unlock(fd, &key, devname, state == SED_ST_ON, &status);'))
