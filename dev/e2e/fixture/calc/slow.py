import os
import time


def wait():
    secs = float(os.environ.get("TIA_SLOW", "0") or 0)
    time.sleep(secs)
    return secs
