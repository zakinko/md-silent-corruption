# a spare is taken out of its array first and refused by the other after
s = open('Manage.c').read()
a = '	if (sed_configured())\n		sed = '
assert s.count(a) == 1
open('Manage.c', 'w').write(s.replace(a, '	if (0)\n		sed = '))
