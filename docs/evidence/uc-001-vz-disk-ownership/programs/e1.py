import sys; sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from lab import *
env = Env("e1"); ok = False
try:
    log("PREFLIGHT", swapstate())
    log("E0 idle image:", probes(env, "idle, no VM"))
    A = Lab(env, "A", maxsec=90)
    r = A.wait(r"START_OK|START_ERR|CONFIG_ERR|SELF_TIMEOUT", 30); log("E1 start result:", r)
    if r and "START_OK" in r:
        time.sleep(3)
        hs = env.holders(); log("E1 holders of the image while VM A runs:"); [log("   ", h) for h in hs]
        log("E1 footprint (lab MiB, [(helper pid, MiB)]):", footprint(A, env), "|", swapstate())
        probes(env, "VM A running")
        log("E1 stopping A"); stopped = A.stop(20); log("E1 lab exited:", stopped, "rc", A.p.poll())
        dt = wait_free(env, 20); log("E1 lock+helper released after %.2fs" % dt if dt is not None else "E1 NOT released within 20s")
        probes(env, "after shutdown"); log("E1 holders after shutdown:", env.holders())
        ok = True
finally:
    env.cleanup(); log("min swap free during run: %.0fM, max pressure %d" % (min(s[3] for s in env.samples), max(s[1] for s in env.samples)))
