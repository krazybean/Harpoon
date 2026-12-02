import sys; sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from lab import *
env = Env("e35")
try:
    log("##### E3: concurrent writable attachment |", swapstate())
    A = Lab(env, "A", maxsec=120); log("A:", A.wait(r"START_OK|START_ERR", 20)); time.sleep(2)
    hA = env.our_helpers(); log("A helper:", [(h["pid"], h["flock"], h["writable"]) for h in hA]); nA = len(A.lines)
    for label, path in (("B-path", env.img), ("B-hardlink", env.hard), ("B-symlink", env.sym)):
        B = Lab(env, label, image=path, maxsec=30); r = B.wait(r"START_OK|START_ERR|CONFIG_ERR", 20); log("%s result: %s" % (label, r))
        if B.alive(): B.stop(10) if r and "START_OK" in r else B.kill()
        time.sleep(0.5)
    hA2 = env.our_helpers()
    log("A unaffected? alive=%s new-state-lines-since=%s helper-unchanged=%s still-locked=%s" % (A.alive(), [l for _, l in A.lines[nA:]], [h["pid"] for h in hA] == [h["pid"] for h in hA2], probe(env.img, "SH")))
    log("##### E5a: lifetime while A runs (probe every 2s for 10s)")
    for i in range(6): log("  t+%2ds EX:%s SH:%s helper-alive=%s" % (i*2, probe(env.img, "EX"), probe(env.img, "SH"), bool(env.our_helpers()))); time.sleep(2)
    log("##### E5b: abnormal termination: SIGKILL the CLIENT process of A (the 'engine')")
    helper = env.our_helpers()[0]["pid"]; t = time.time(); A.p.kill(); A.p.wait()
    rel = wait_free(env, 30); log("  client killed; helper %d still alive right after: %s ; lock+helper gone after %s s" % (helper, bool(sh("ps -o pid= -p %d" % helper)), "%.2f" % rel if rel is not None else "NOT within 30s"))
    log("  holders after:", env.holders())
    log("##### E5c: abnormal termination: SIGKILL the HELPER of a fresh VM C (verified ours)")
    C = Lab(env, "C", maxsec=60); log("C:", C.wait(r"START_OK|START_ERR", 20)); time.sleep(1)
    hs = env.our_helpers(); assert hs and hs[0]["pid"] not in BASELINE_VZ and hs[0]["pid"] > 1; hp = hs[0]["pid"]
    os.kill(hp, signal.SIGKILL); t = time.time()
    r = C.wait(r"DID_STOP_WITH_ERROR|GUEST_DID_STOP|STATE [23]", 10); log("  lab reaction:", r)
    rel = wait_free(env, 30); log("  lock released after %s s; lab alive=%s" % ("%.2f" % rel if rel is not None else "NOT within 30s", C.alive()))
    C.kill(); time.sleep(0.5)
    log("##### E3b: start races (two labs launched together; exactly one should win)")
    wins = []
    for i in range(6):
        P = Lab(env, "R%da" % i, maxsec=25); Q = Lab(env, "R%db" % i, maxsec=25)
        ra, rb = P.wait(r"START_OK|START_ERR", 15), Q.wait(r"START_OK|START_ERR", 15)
        w = [x for x in (ra, rb) if x and "START_OK" in x]; wins.append(len(w)); log("  race %d: winners=%d  (%s | %s)" % (i, len(w), (ra or "-")[:60], (rb or "-")[:60]))
        for L in (P, Q): L.stop(10) if L.alive() and L.wait(r"START_OK", 0.1) else L.kill()
        wait_free(env, 15)
    log("race winners per iteration:", wins)
finally:
    env.cleanup(); log("min swap free %.0fM, max pressure %d" % (min(s[3] for s in env.samples), max(s[1] for s in env.samples)))
