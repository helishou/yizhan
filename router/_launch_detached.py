"""Start model-router.py fully detached (its own console), stdout+stderr appended to router.out.log."""
import os, subprocess, sys
HERE = os.path.dirname(os.path.abspath(__file__))
LOG = os.path.join(HERE, "router.out.log")
flags = 0x00000008 | 0x08000000          # DETACHED_PROCESS | CREATE_NO_WINDOW
with open(LOG, "ab") as log:
    p = subprocess.Popen([sys.executable, os.path.join(HERE, "model-router.py")],
                         cwd=HERE, stdout=log, stderr=log,
                         stdin=subprocess.DEVNULL, creationflags=flags, close_fds=True)
print("router pid", p.pid)
