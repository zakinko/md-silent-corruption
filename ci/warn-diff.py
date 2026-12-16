#!/usr/bin/env python3
"""Count warnings before and after, and print the ones the patches add."""
import collections, os, re, sys

pat = re.compile(r'^(?:\.\./)*(\S+?):\d+(?::\d+)?: (warning|error|style|note)?:? ?(.*)$')
log = sys.argv[1]
pairs = sorted({f.rsplit('-', 1)[0] for f in os.listdir(log)
                if f.endswith(('-before.txt', '-after.txt'))})

def keys(path):
    c = collections.Counter()
    try:
        lines = open(path, errors='replace').read().splitlines()
    except FileNotFoundError:
        return c
    for l in lines:
        m = pat.match(l)
        if m and (m.group(2) in ('warning', 'error') or 'warn' in l or 'error' in l):
            c[(m.group(1), m.group(2) or '', m.group(3))] += 1
    return c

for p in pairs:
    b = keys(os.path.join(log, p + '-before.txt'))
    a = keys(os.path.join(log, p + '-after.txt'))
    new = a - b
    gone = b - a
    print(f'## {p}: before {sum(b.values())}, after {sum(a.values())}, '
          f'new {sum(new.values())}, gone {sum(gone.values())}')
    for k, v in sorted(new.items())[:200]:
        print(f'  NEW x{v} {k[0]}: {k[1]}: {k[2]}')
    for k, v in sorted(gone.items())[:50]:
        print(f'  GONE x{v} {k[0]}: {k[1]}: {k[2]}')
