# a MSID that was not taken is not recorded
s = open('sed.c').read()
a = '				sed_record_refusal(&mark);'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, '				(void)mark;'))
