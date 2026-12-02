import sys; sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from lab import *
env = Env("e2")
def attempt(label, hold=None, selflock=None):
    log("=== E2", label, "|", swapstate())
    fd = None
    if hold:
        fd = os.open(env.img, os.O_RDWR); fcntl.flock(fd, (fcntl.LOCK_EX if hold == "EX" else fcntl.LOCK_SH) | fcntl.LOCK_NB); log("external", hold, "held on a separate fd", fd)
    L = Lab(env, "T-" + label, maxsec=70, extra={"UC_SELF_LOCK": selflock} if selflock else None)
    r = L.wait(r"START_OK|START_ERR|CONFIG_ERR|SELF_TIMEOUT", 20)
    log("RESULT within 20s:", r if r else "NO COMPLETION (start is blocked)")
    log("helper holders now:", [(h["pid"], h["flock"]) for h in env.our_helpers()])
    if r is None and fd is not None:
        fcntl.flock(fd, fcntl.LOCK_UN); log("released the external lock; waiting up to 15s for the pending start")
        r2 = L.wait(r"START_OK|START_ERR", 15); log("RESULT after release:", r2 if r2 else "still no completion")
    if fd is not None:
        try: fcntl.flock(fd, fcntl.LOCK_UN)
        except OSError: pass
        os.close(fd)
    if L.alive():
        if L.wait(r"START_OK", 0.1): log("stop:", L.stop(15))
        else: L.kill(); L.p.wait(5)
    log("lab exit", L.p.poll(), "| released:", wait_free(env, 15))
try:
    attempt("extEX", hold="EX"); attempt("extSH", hold="SH"); attempt("selfEX", selflock="EX"); attempt("selfSH", selflock="SH")
finally:
    env.cleanup(); log("min swap free %.0fM, max pressure %d" % (min(s[3] for s in env.samples), max(s[1] for s in env.samples)))
