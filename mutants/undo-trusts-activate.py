# undo as it was: REVERT_LSP only when IOC_OPAL_ACTIVATE_LSP returned success
s = open('sed.c').read()
def r(a, b):
    global s
    assert s.count(a) == 1, a
    s = s.replace(a, b)
r('static void sed_undo_one(struct sed_undo *u)\n', 'static bool m_activated;\n\nstatic void sed_undo_one(struct sed_undo *u)\n')
r('		if (status.flags & OPAL_FL_LOCKING_ENABLED) {\n', '		if (m_activated) {\n')
a = '"activate locking SP", devname,\n			      NULL))\n			goto out;\n'
r(a, a + '		m_activated = true;\n')
r('		u->owned = true;\n', '		u->owned = true;\n		m_activated = false;\n')
open('sed.c', 'w').write(s)
