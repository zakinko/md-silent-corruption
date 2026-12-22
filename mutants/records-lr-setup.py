# Not Authorized from LR_SETUP taken for a refusal of the PIN
s = open('sed.c').read()
a = '"set up locking range", devname, NULL)'
assert s.count(a) == 1
open('sed.c', 'w').write(s.replace(a, '"set up locking range", devname, key)'))
