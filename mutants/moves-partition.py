# a partition of an array with a SED line taken for one that may have no range
s = open('sed.c').read()
a = '} else if (enabled && (sed_find(st, from) || '
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, '} else if (enabled && ('))
