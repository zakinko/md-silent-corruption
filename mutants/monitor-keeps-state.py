# nothing is dropped at the end of one operation of a running monitor
s = open('Manage.c').read()
assert s.count('	sed_end();\n') == 3
open('Manage.c', 'w').write(s.replace('	sed_end();\n', ''))
