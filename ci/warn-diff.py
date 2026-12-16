#!/usr/bin/env python3
"""Count warnings before and after the patches.

For each tool, the warnings in the files the patches touch are counted
on both trees, and every warning on a line the patches add is printed:
those are the patches' own.  Paths are reduced to the tree's own.
"""
import collections, os, re, sys

log = sys.argv[1]
pat = re.compile(r'^(?:.*?/(?:linux|mdadm)/|(?:\.\./)+)?'
                 r'([\w./+-]+\.[ch]):(\d+)(?::\d+:| \S+) ?'
                 r'(warning|warn|error): (.*)$')


def added(diff):
    lines = collections.defaultdict(set)
    f = None
    for l in open(diff, errors='replace'):
        if l.startswith('+++ '):
            f = l[6:].strip() if l.startswith('+++ b/') else None
        m = re.match(r'@@ -\S+ \+(\d+)(?:,(\d+))? @@', l)
        if m and f:
            s, n = int(m.group(1)), int(m.group(2) or 1)
            lines[f].update(range(s, s + n))
    return lines


def warnings(path):
    out = []
    try:
        for l in open(path, errors='replace'):
            m = pat.match(l.rstrip('\n'))
            if m:
                out.append((m.group(1), int(m.group(2)), m.group(3),
                            m.group(4)))
    except FileNotFoundError:
        pass
    return out


for diffname, prefix in (('kernel.diff', ('gcc-', 'clang-', 'smatch-')),
                         ('mdadm.diff', ('mdadm-',))):
    add = added(os.path.join(log, diffname))
    touched = sorted(add)
    tools = sorted({f.rsplit('-', 1)[0] for f in os.listdir(log)
                    if f.startswith(prefix) and
                    f.endswith(('-before.txt', '-after.txt'))})
    for t in tools:
        b = warnings(os.path.join(log, t + '-before.txt'))
        a = warnings(os.path.join(log, t + '-after.txt'))
        cb = collections.Counter(w[0] for w in b if w[0] in add)
        ca = collections.Counter(w[0] for w in a if w[0] in add)
        own = sorted({w for w in a if w[1] in add.get(w[0], ())})
        print(f'## {t}: all files {len(b)} -> {len(a)}; touched files '
              + ', '.join(f'{f} {cb[f]} -> {ca[f]}' for f in touched)
              + f'; on added lines {len(own)}')
        for w in own:
            print(f'  OWN {w[0]}:{w[1]}: {w[2]}: {w[3]}')
        # in the touched files, by message alone: what a count change is
        kb = collections.Counter((w[0], w[3]) for w in b if w[0] in add)
        ka = collections.Counter((w[0], w[3]) for w in a if w[0] in add)
        for k, v in sorted((ka - kb).items()):
            print(f'  MORE x{v} {k[0]}: {k[1]}')
        for k, v in sorted((kb - ka).items()):
            print(f'  FEWER x{v} {k[0]}: {k[1]}')
