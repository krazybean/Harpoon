import os, sys, re, time, fcntl, subprocess, threading, tempfile, shutil, signal, queue
SP = os.path.dirname(os.path.abspath(__file__))
VZLAB = SP + "/vzlab"
KERNEL_SRC = os.environ.get("UC_KERNEL_SRC", "/Applications/Harpoon.app/Contents/Resources/harpoon/lib/harpoon/Image-virt")   # an arm64 Linux Image; read-only, copied
# Optional: UC_PROD_IDENTITY=dev:ino of a REAL Harpoon disk, so the harness refuses to run if a test image ever has that identity.
_pi = os.environ.get("UC_PROD_IDENTITY", ""); PROD_IDENTITY = tuple(int(x) for x in _pi.split(":")) if _pi else None
SWAP_FLOOR_MIB, PRESSURE_ABORT = 400, 4
T0 = time.time()
def now(): return "%6.2f" % (time.time() - T0)
def log(*a): print(now(), *a, flush=True)

def sh(cmd): return subprocess.run(cmd, shell=True, capture_output=True, text=True).stdout.strip()
def pressure(): return int(sh("sysctl -n kern.memorystatus_vm_pressure_level") or 0)
def swap():
    m = re.search(r"used = ([\d.]+)M\s+free = ([\d.]+)M", sh("sysctl -n vm.swapusage")); return float(m.group(1)), float(m.group(2))
def rss_mib(pid):
    v = sh("ps -o rss= -p %d" % pid); return int(v)/1024 if v else 0
BASELINE_VZ = set(int(l.split()[0]) for l in sh("ps -Ao pid=,comm=").splitlines() if "com.apple.Virtualization.Virtua" in l)
log("baseline VZ helpers (never touched):", sorted(BASELINE_VZ))

class Env:
    def __init__(self, stage):
        self.dir = tempfile.mkdtemp(prefix="uc001-s1-%s-" % stage, dir="/private/tmp")
        self.dir = os.path.realpath(self.dir)
        assert self.dir.startswith("/private/tmp/uc001-s1-")
        shutil.copyfile(KERNEL_SRC, self.dir + "/kernel")
        self.img = self.dir + "/img.raw"
        with open(self.img, "wb") as f: f.truncate(32 << 20)
        os.link(self.img, self.dir + "/img-hard.raw"); os.symlink(self.img, self.dir + "/img-sym.raw")
        self.hard, self.sym = self.dir + "/img-hard.raw", self.dir + "/img-sym.raw"
        st = os.stat(self.img); self.ident = (st.st_dev, st.st_ino)
        assert (PROD_IDENTITY is None or self.ident != PROD_IDENTITY) and os.stat(self.hard).st_ino == st.st_ino
        log("experiment dir", self.dir, "image dev:ino", "%d:%d" % self.ident, "(checked against UC_PROD_IDENTITY if set)", "nlink", st.st_nlink)
        os.environ["UC_KERNEL"] = self.dir + "/kernel"
        self.labs = []; self.abort = False; self.samples = []
        threading.Thread(target=self.monitor, daemon=True).start()
    def monitor(self):
        while True:
            p, (u, f) = pressure(), swap(); self.samples.append((time.time(), p, u, f))
            if (p >= PRESSURE_ABORT or f < SWAP_FLOOR_MIB) and not self.abort:
                self.abort = True; log("!!! RESOURCE ABORT pressure=%d swapfree=%.0fM -> stopping own labs only" % (p, f))
                for l in list(self.labs): l.kill()
            time.sleep(1)
    def cleanup(self):
        for l in list(self.labs): l.kill()
        time.sleep(1)
        for h in self.holders():
            if h["pid"] not in BASELINE_VZ and h["cmd"].startswith("com.apple.Virtualization") and h["pid"] > 1:   # verified: holds OUR image inode, not a baseline helper
                log("cleanup: our orphan helper", h["pid"], "-> SIGTERM"); os.kill(h["pid"], signal.SIGTERM)
        time.sleep(2)
        assert self.dir.startswith("/private/tmp/uc001-s1-"); shutil.rmtree(self.dir, ignore_errors=True)
        log("cleanup: removed", self.dir, "exists=", os.path.exists(self.dir))
    def holders(self):
        out = sh("%s holders %s" % (VZLAB, self.img)); r = []
        for l in out.splitlines():
            m = re.match(r"HOLDER pid=(\d+) cmd=(.*?) fd=(\d+) openflags=0x(\w+) writable=(\w+) flock=(\w+)", l)
            if m: r.append(dict(pid=int(m[1]), cmd=m[2], fd=int(m[3]), flags=m[4], writable=m[5] == "true", flock=m[6] == "true"))
        return r
    def our_helpers(self): return [h for h in self.holders() if h["pid"] not in BASELINE_VZ and h["cmd"].startswith("com.apple.Virtualization")]

class Lab:
    def __init__(self, env, name, image=None, maxsec=60, extra=None):
        self.env, self.name, self.lines, self.q = env, name, [], queue.Queue()
        self.p = subprocess.Popen([VZLAB, "vm", image or env.img, name, str(maxsec)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1, env=dict(os.environ, **(extra or {})))
        env.labs.append(self); threading.Thread(target=self.rd, daemon=True).start(); log("spawned lab", name, "pid", self.p.pid)
    def rd(self):
        for l in self.p.stdout: l = l.rstrip(); self.lines.append((time.time(), l)); self.q.put(l); log("  |", l)
    def wait(self, rx, timeout):
        end = time.time() + timeout
        for _, l in self.lines:
            if re.search(rx, l): return l
        while time.time() < end:
            try: l = self.q.get(timeout=0.2)
            except queue.Empty: continue
            if re.search(rx, l): return l
        return None
    def stop(self, timeout=15):
        try: self.p.stdin.write("stop\n"); self.p.stdin.flush()
        except Exception: pass
        try: self.p.wait(timeout); return True
        except subprocess.TimeoutExpired: return False
    def kill(self):
        if self.p.poll() is None: self.p.kill()
    def alive(self): return self.p.poll() is None

def probe(path, kind):
    fd = os.open(path, os.O_RDONLY)
    try:
        fcntl.flock(fd, (fcntl.LOCK_EX if kind == "EX" else fcntl.LOCK_SH) | fcntl.LOCK_NB); fcntl.flock(fd, fcntl.LOCK_UN); return "acquired"
    except OSError as e: return "refused(errno %d)" % e.errno
    finally: os.close(fd)
def probes(env, label):
    r = {}
    for nm, p in (("path", env.img), ("hardlink", env.hard), ("symlink", env.sym)):
        r[nm] = "EX:%s SH:%s" % (probe(p, "EX"), probe(p, "SH"))
    log("PROBE", label, r); return r
def wait_free(env, timeout=20):
    t = time.time()
    while time.time() - t < timeout:
        if probe(env.img, "EX") == "acquired" and not env.our_helpers(): return time.time() - t
        time.sleep(0.2)
    return None
def footprint(lab, env):
    h = env.our_helpers(); return rss_mib(lab.p.pid), [(x["pid"], rss_mib(x["pid"])) for x in h]
def swapstate(): u, f = swap(); return "swap used %.0fM free %.0fM pressure %d" % (u, f, pressure())
