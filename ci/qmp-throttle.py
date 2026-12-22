#!/usr/bin/env python3
# Watch the guest log for "QMP-THROTTLE <drive> <write bytes per
# second> [<read bytes per second>]" and set that on the drive through QMP, so that the guest
# can slow one disk down after it has booted on it at full speed.
# Usage: qmp-throttle.py <log> <qmp socket>
import json, socket, sys, time

log, sock = sys.argv[1], sys.argv[2]

def qmp(cmd, args):
    s = socket.socket(socket.AF_UNIX)
    s.connect(sock)
    f = s.makefile('rw')
    f.readline()
    for c in ({'execute': 'qmp_capabilities'}, {'execute': cmd, 'arguments': args}):
        f.write(json.dumps(c) + '\n'); f.flush()
        while True:
            r = json.loads(f.readline())
            if 'return' in r or 'error' in r:
                break
    s.close()
    return r

done = 0
deadline = time.time() + 1800
while time.time() < deadline:
    try:
        # the last piece may be a line still being written
        lines = open(log, errors='replace').read().split('\n')[:-1]
    except FileNotFoundError:
        lines = []
    for l in lines[done:]:
        done += 1
        w = l.strip().split()
        if len(w) in (3, 4) and w[0] == 'QMP-THROTTLE':
            z = dict(bps=0, bps_rd=int(w[3]) if len(w) == 4 else 0, bps_wr=int(w[2]), iops=0, iops_rd=0, iops_wr=0)
            print('qmp-throttle:', w[1], qmp('block_set_io_throttle', dict(id=w[1], **z)), flush=True)
    if any(l.startswith('GUEST-DONE') for l in lines):
        break
    time.sleep(0.5)
