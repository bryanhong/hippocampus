"""Runs a hippocampus module for the Mac app, and exits when the app does.

    python3 -I -B launch.py hippocampus             the server
    python3 -I -B launch.py hippocampus.collector   the collector

macOS has no way to have a child die with its parent, so a thread checks
once a second whether the app that started this process is still its
parent, and exits if not. That way a crash or a force quit of the app
never leaves a server holding the port or a collector still sending. The
app passes its PID in HIPPOCAMPUS_APP_PID, because Python takes a moment
to start and the app may already be gone by then.
"""
import os
import runpy
import sys
import threading
import time

parent = int(os.environ.get("HIPPOCAMPUS_APP_PID") or os.getppid())


def watch() -> None:
    while True:
        time.sleep(1)
        if os.getppid() != parent:
            os._exit(0)


if os.getppid() != parent:
    sys.exit(0)
threading.Thread(target=watch, daemon=True, name="watch-parent").start()
module = sys.argv[1]
sys.argv = [module] + sys.argv[2:]
runpy.run_module(module, run_name="__main__", alter_sys=True)
