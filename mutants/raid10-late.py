# RAID10 refused only once set_new_data_offset() is reached
s = open('Grow.c').read()
a = 'component_size included */\n	if ('
assert s.count(a) == 1
open('Grow.c', 'w').write(s.replace(a, 'component_size included */\n	if (0 && '))
