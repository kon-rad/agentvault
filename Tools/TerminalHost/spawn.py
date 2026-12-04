"""Acquire the slave as controlling terminal in the child's fresh session."""
import fcntl
import os
import sys
import termios

fcntl.ioctl(0, termios.TIOCSCTTY, 0)
os.tcsetpgrp(0, os.getpgrp())
try:
    os.execvpe(sys.argv[1], sys.argv[2:], os.environ)
except OSError as exc:
    print(f"Terminal launch failed: {exc}", file=sys.stderr, flush=True)
    sys.exit(126)
