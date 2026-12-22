# RAID10 refused only after its component_size was reduced
s = open('Grow.c').read()
i = s.index('	/* before anything is changed, component_size included */\n')
j = s.index('	min = reshape->min_offset_change;\n', i)
check = s[i:j]
s = s[:i] + s[j:]
a = '	err = set_new_data_offset(sra, st, devname, info->delta_disks,\n'
assert s.count(a) == 1
open('Grow.c', 'w').write(s.replace(a, check + a))
