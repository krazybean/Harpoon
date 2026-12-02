import Foundation

// Behavioural tests for RuntimeClassifier (UC-002): pure evidence in, state and machine-readable reasons out. No runtime, no process.
setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func require(_ ok: Bool, _ what: String) { if ok { print("  ok   \(what)") } else { print("  FAIL \(what)"); failures += 1 } }
func section(_ s: String) { print("== \(s)") }
let grace = RuntimeClassifier.startupGraceSeconds
let day: Double = 86_400

/// A healthy engine, serving, 17 days old: the baseline every other case changes one thing about.
func healthy() -> RuntimeEvidence {
    var e = RuntimeEvidence()
    e.pidRecorded = true; e.processAlive = true; e.processIsHarpoon = true; e.lockHeld = true; e.ageSeconds = 17 * day
    e.dockerSocketExists = true; e.managementSocketExists = true; e.controlSocketExists = true; e.dockerReady = true
    return e
}
func c(_ e: RuntimeEvidence) -> RuntimeClassification { RuntimeClassifier.classify(e) }

section("the states a healthy or intentionally idle runtime reports")
do {
    let r = c(healthy())
    require(r.state == "running" && r.reasons.isEmpty && r.missingEndpoints.isEmpty && r.live, "healthy: running, nothing to report")
    let s = c(RuntimeEvidence())
    require(s.state == "stopped" && s.reasons.isEmpty && !s.live, "nothing alive, nothing recorded: stopped (an intentional stop is not an alarm)")
    var stale = RuntimeEvidence(); stale.pidRecorded = true
    require(c(stale).state == "stale" && c(stale).reasons == ["pid-file-stale"] && !c(stale).live, "a pid file naming nothing alive: stale")
    var notHarpoon = RuntimeEvidence(); notHarpoon.pidRecorded = true; notHarpoon.processAlive = true; notHarpoon.processIsHarpoon = false
    require(c(notHarpoon).state == "stale" && !c(notHarpoon).live, "a pid file naming a live process that is not Harpoon (pid reuse): stale, and nothing is live")
    var failed = RuntimeEvidence(); failed.failureRecorded = true
    require(c(failed).state == "failed", "nothing alive and a recorded failure: failed")
    var orphan = RuntimeEvidence(); orphan.dockerSocketExists = true
    require(c(orphan).state == "degraded" && c(orphan).reasons == ["socket-without-runtime"] && !c(orphan).live, "a socket with no engine behind it: degraded, and not live")
}

section("starting is distinguishable from an engine that lost its endpoints")
do {
    var young = RuntimeEvidence(); young.pidRecorded = true; young.processAlive = true; young.processIsHarpoon = true; young.lockHeld = true; young.ageSeconds = 20
    let r = c(young)
    require(r.state == "starting" && r.reasons == ["startup-in-progress"] && r.live, "an engine seconds old with no endpoints yet: genuinely starting")
    young.ageSeconds = grace - 1
    require(c(young).state == "starting", "…until the startup grace is up")
    young.ageSeconds = grace
    let late = c(young)
    require(late.state == "degraded" && late.reasons.contains("engine-not-ready-after-startup") && late.live, "an engine past the grace that is still not ready is no longer 'starting': degraded")
    var unknown = young; unknown.ageSeconds = nil
    require(c(unknown).state == "starting" && c(unknown).reasons.contains("process-age-unknown"), "an engine whose age cannot be established is not accused: starting, with the reason")
    var unverified = young; unverified.ageSeconds = 17 * day; unverified.dockerSocketExists = true; unverified.dockerUnverified = true
    require(c(unverified).state == "starting" && c(unverified).reasons.contains("docker-readiness-unverified"), "readiness that cannot be probed is never called ready and never called degraded")
}

section("the exact UC-001 incident")
do {
    // PID alive 17 days, helper alive, apps serving, Docker/management/control socket pathnames gone, lock pathname gone.
    var e = RuntimeEvidence()
    e.pidRecorded = true; e.processAlive = true; e.processIsHarpoon = true; e.lockHeld = false; e.ageSeconds = 17 * day
    let r = c(e)
    require(r.state == "degraded", "state is degraded, not 'starting' indefinitely")
    require(r.live, "…and live: it must not be started, stopped or repaired as if it were absent")
    require(r.missingEndpoints == ["docker", "management", "control"], "all three endpoints are named as missing")
    require(Set(r.reasons) == ["lock-not-held", "engine-not-ready-after-startup", "docker-socket-missing", "management-socket-missing", "control-socket-missing"],
            "machine-readable reasons are exactly: \(r.reasons)")
}

section("partial loss of endpoints")
do {
    var noDocker = healthy(); noDocker.dockerSocketExists = false; noDocker.dockerReady = false
    let a = c(noDocker)
    require(a.state == "degraded" && a.reasons.contains("docker-socket-missing") && a.missingEndpoints == ["docker"], "live engine, Docker socket missing: degraded, docker named")
    var silent = healthy(); silent.dockerReady = false
    let b = c(silent)
    require(b.state == "degraded" && b.reasons.contains("docker-not-answering") && !b.reasons.contains("docker-socket-missing"), "socket present but the daemon does not answer: degraded, and a different reason")
    var noMgmt = healthy(); noMgmt.managementSocketExists = false
    let m = c(noMgmt)
    require(m.state == "running" && m.reasons == ["management-socket-missing"] && m.missingEndpoints == ["management"], "live engine, management socket missing, Docker serving: still running, with the reason (consumers that wait for running keep working)")
    var noControl = healthy(); noControl.controlSocketExists = false
    require(c(noControl).state == "running" && c(noControl).reasons == ["control-socket-missing"], "control socket missing alone: running with the reason")
    var noLock = healthy(); noLock.lockHeld = false
    require(c(noLock).state == "running" && c(noLock).reasons == ["lock-not-held"], "lock pathname missing with a live owner: running, with the reason; the lock is not the ownership authority")
    var allGone = healthy(); allGone.dockerSocketExists = false; allGone.dockerReady = false; allGone.managementSocketExists = false; allGone.controlSocketExists = false
    require(c(allGone).state == "degraded" && c(allGone).missingEndpoints.count == 3, "all endpoint pathnames removed from a healthy engine: degraded")
    var missingYoung = RuntimeEvidence(); missingYoung.pidRecorded = true; missingYoung.processAlive = true; missingYoung.processIsHarpoon = true; missingYoung.lockHeld = true; missingYoung.ageSeconds = 5
    require(c(missingYoung).state == "starting", "a missing socket alone never makes a young engine anything but starting")
}

section("a missing socket does not mean stopped")
do {
    var e = healthy(); e.dockerSocketExists = false; e.dockerReady = false
    require(c(e).live && c(e).state != "stopped" && c(e).state != "stale", "a live engine without its socket is never classified as stopped or stale")
    var foreground = RuntimeEvidence(); foreground.lockHeld = true; foreground.ageSeconds = 4000
    let f = c(foreground)
    require(f.state == "degraded" && f.live && f.reasons.contains("pid-file-missing"), "a lock holder with no pid file that never became ready: degraded (a foreground `run` engine), live, metadata missing")
    var fresh = foreground; fresh.ageSeconds = 3
    require(c(fresh).state == "starting", "…but a foreground engine that is seconds old is still starting")
    var staleButLocked = healthy(); staleButLocked.processAlive = false; staleButLocked.processIsHarpoon = false
    let s = c(staleButLocked)
    require(s.state == "running" && s.reasons.contains("pid-file-stale"), "ready engine whose pid file is stale: running, with the metadata inconsistency reported")
}

section("stopping")
do {
    var e = healthy(); e.stopRequested = true
    let r = c(e)
    require(r.state == "stopping" && r.reasons.contains("stop-requested") && r.live, "a live engine with a stop requested: stopping")
    var gone = RuntimeEvidence(); gone.stopRequested = true
    require(c(gone).state == "stopped", "a stop file with nothing alive is not 'stopping'")
}

section("recovery after connectivity returns")
do {
    var e = healthy(); e.dockerSocketExists = false; e.dockerReady = false; e.managementSocketExists = false; e.controlSocketExists = false
    let before = c(e)
    e.dockerSocketExists = true; e.dockerReady = true
    let mid = c(e)
    e.managementSocketExists = true; e.controlSocketExists = true; e.lockHeld = true
    let after = c(e)
    require(before.state == "degraded" && mid.state == "running" && after.state == "running" && after.reasons.isEmpty, "degraded -> running once Docker answers -> clean once everything is back (the state is derived, never latched)")
}

section("what a process scan can and cannot change")
do {
    let none = c(RuntimeEvidence())
    var found = OwnershipVerification(); found.ran = true; found.socketOwnerPids = [98475]; found.diskWriterPids = [98477]
    let r = RuntimeClassifier.reconcile(none, recordedPid: nil, with: found)
    require(r.state == "degraded" && r.live && r.reasons == ["engine-found-without-metadata"], "metadata says stopped, a process owns the endpoints: degraded and live, the inconsistency named")
    var staleC = RuntimeEvidence(); staleC.pidRecorded = true
    let rs = RuntimeClassifier.reconcile(c(staleC), recordedPid: 4242, with: found)
    require(rs.state == "degraded" && rs.reasons.contains("engine-found-without-metadata") && rs.reasons.contains("pid-file-stale"), "a stale pid file with a real engine elsewhere: both facts reported")
    var onlyHelper = OwnershipVerification(); onlyHelper.ran = true; onlyHelper.diskWriterPids = [98477]
    require(RuntimeClassifier.reconcile(none, recordedPid: nil, with: onlyHelper).state == "degraded", "a disk writer alone (the virtualization helper) is enough to know something is alive")
    var incomplete = OwnershipVerification(); incomplete.ran = true; incomplete.complete = false
    let ri = RuntimeClassifier.reconcile(none, recordedPid: nil, with: incomplete)
    require(ri.state == "stopped" && ri.reasons == ["ownership-unverifiable"] && !ri.live, "an incomplete scan finding nothing: still stopped, but flagged as unverified: it never claims more than it knows")
    let rl = RuntimeClassifier.reconcile(c(healthy()), recordedPid: 98475, with: incomplete)
    require(rl.state == "running" && rl.reasons == ["ownership-unverifiable"], "an incomplete scan never downgrades a healthy engine")
    var other = OwnershipVerification(); other.ran = true; other.socketOwnerPids = [555]
    let rm = RuntimeClassifier.reconcile(c(healthy()), recordedPid: 98475, with: other)
    require(rm.state == "running" && rm.reasons == ["ownership-mismatch"], "the recorded pid is not the process that owns the endpoints: reported as a mismatch")
    var notRun = OwnershipVerification(); notRun.ran = false
    require(RuntimeClassifier.reconcile(none, recordedPid: nil, with: notRun) == none, "a scan that did not run changes nothing")
    var clean = OwnershipVerification(); clean.ran = true
    require(RuntimeClassifier.reconcile(none, recordedPid: nil, with: clean) == none, "a complete scan that finds nothing leaves 'stopped' as it was")
}

print(failures == 0 ? "RESULT: all runtime classification tests passed" : "RESULT: \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
