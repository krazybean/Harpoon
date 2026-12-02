import assert from "node:assert/strict";
import test from "node:test";
import { reconcilePhase, startAvailable, stoppedPanelVisible, isUnreachable, unreachableNotice, runtimeForDeployments, engineMenuState, describeUptime, holdsUnreachable, timeoutPhase } from "./lifecycle.ts";
import { expansionActive, expansionPanel } from "./diskCapacity.ts";

const ctx = { binaryPath: true, statusError: false };
const running = { state: "running", dockerReady: true };
const apply = (phase, status, c = ctx) => reconcilePhase(phase, status, c) ?? phase;
// feeds a series of polled statuses through the reconciler the way the App's effect does
const poll = (phase, statuses) => statuses.reduce((p, s) => apply(p, s), phase);

test("an external stop followed by an external start ends in ready, not stuck on stopped (the reported bug)", () => {
  let phase = "ready";
  phase = apply(phase, { state: "stopped" });
  assert.equal(phase, "stopped");
  assert.equal(stoppedPanelVisible(phase, { state: "stopped" }), true, "stopped really is stopped here");
  phase = poll(phase, [{ state: "starting" }, { state: "booting" }, { state: "running", dockerReady: false }]);
  assert.equal(phase, "docker_starting", "the start is followed while it happens");
  phase = apply(phase, running);
  assert.equal(phase, "ready");
});

test("a runtime that is confirmed running with Docker ready overrides a stale stopped phase at once", () => {
  assert.equal(apply("stopped", running), "ready");
  assert.equal(stoppedPanelVisible("stopped", running), false, "the Start panel is never shown against a running VM, even before the phase catches up");
  assert.equal(startAvailable(running), false);
  for (const s of ["starting", "booting", "stopping"]) assert.equal(startAvailable({ state: s }), false, s);
  assert.equal(startAvailable({ state: "stopped" }), true);
  assert.equal(startAvailable(null), true);
});

test("polling is idempotent and a Refresh with the same status changes nothing", () => {
  assert.equal(reconcilePhase("ready", running, ctx), null);
  assert.equal(poll("stopped", [running, running, running]), "ready");
  assert.equal(poll("ready", [running, running]), "ready");
});

test("explicit failures are kept unless the runtime proves otherwise", () => {
  assert.equal(apply("failed", { state: "stopped" }), "failed", "a failed start stays visible while the runtime is stopped");
  assert.equal(apply("failed", { state: "failed" }), "failed");
  assert.equal(apply("failed", { ...running, failure: { message: "x" } }), "failed", "a reported failure is not hidden");
  assert.equal(reconcilePhase("failed", running, { binaryPath: true, statusError: true }), null, "an unreadable status proves nothing");
  assert.equal(apply("failed", running), "ready", "a slow start that did succeed clears the stale failure");
  assert.equal(apply("ready", { state: "failed" }), "failed");
});

test("in-progress phases are followed to stopped and ready, and no status leaves them untouched", () => {
  assert.equal(apply("starting", { state: "stopped" }), "stopped");
  assert.equal(apply("vm_booting", running), "ready");
  assert.equal(reconcilePhase("starting", null, ctx), null);
  assert.equal(reconcilePhase("stopped", running, { binaryPath: false, statusError: false }), null, "nothing is concluded before the binary is known");
});

test("an expansion done from outside: stages while the record is active, then everything clears and normal controls return", () => {
  let phase = "ready";
  const exp = (p) => ({ state: "stopped", diskExpansion: { active: true, phase: p } });
  phase = apply(phase, exp("stopping")); // stopped with an active record: the panel is the progress list, not the Start panel
  assert.equal(phase, "stopped");
  assert.equal(stoppedPanelVisible(phase, exp("growing")), false);
  assert.equal(startAvailable(exp("growing")), false);
  assert.equal(expansionActive(exp("growing")), true);
  phase = poll(phase, [{ state: "starting", diskExpansion: { active: true, phase: "starting" } }, { state: "running", dockerReady: false, diskExpansion: { active: true, phase: "verifying" } }]);
  assert.equal(phase, "docker_starting");
  const done = { state: "running", dockerReady: true, diskLogicalBytes: 8589934592 }; // record cleared after verified success
  phase = apply(phase, done);
  assert.equal(phase, "ready");
  assert.equal(expansionPanel(done.diskExpansion), "none", "no stale expansion panel");
  assert.equal(expansionActive(done), false);
  assert.equal(startAvailable(done), false, "Start is not offered for a running VM");
  assert.equal(stoppedPanelVisible(phase, done), false);
});

test("a failed expansion leaves Start available with the recovery panel, once nothing is active", () => {
  const interrupted = { state: "stopped", diskExpansion: { active: false, phase: "growing" } };
  assert.equal(startAvailable(interrupted), true);
  assert.equal(stoppedPanelVisible("stopped", interrupted), true);
  assert.equal(expansionPanel(interrupted.diskExpansion), "interrupted");
});

import { MGMT_WARNING_AFTER_MS, degradedManagement, overlayShouldYield, withTimeout } from "./lifecycle.ts";

test("withTimeout gives up on a step that never settles and never rejects", async () => {
  assert.equal(await withTimeout(new Promise(() => {}), 20), undefined, "a hung step resolves empty after the timeout");
  assert.equal(await withTimeout(Promise.resolve(7), 1000), 7);
  assert.equal(await withTimeout(Promise.reject(new Error("x")), 1000), undefined, "a failing step does not throw into the bootstrap");
});

test("the startup overlay yields once the runtime says running with Docker ready, whatever the startup steps are doing", () => {
  for (const phase of ["launching", "discovering", "starting", "vm_booting", "docker_starting"]) {
    assert.equal(overlayShouldYield(phase, running, false), true, phase);
  }
  assert.equal(overlayShouldYield("discovering", { state: "running", dockerReady: true, mgmtReady: false }, false), true, "management being down does not hold the overlay");
  assert.equal(overlayShouldYield("discovering", { state: "running", dockerReady: false }, false), false, "Docker not ready yet: keep waiting");
  assert.equal(overlayShouldYield("discovering", { state: "stopped" }, false), false);
  assert.equal(overlayShouldYield("ready", running, false), false, "nothing to yield from");
  assert.equal(overlayShouldYield("failed", running, false), false, "a failure is not hidden by the overlay rule");
  assert.equal(overlayShouldYield("starting", running, true), false, "a restart this window is performing is not cut short");
  assert.equal(overlayShouldYield("discovering", null, false), false);
});

test("a degraded-management warning appears only for a sustained outage with Docker ready", () => {
  const down = { state: "running", dockerReady: true, mgmtReady: false };
  assert.equal(degradedManagement(down, 1000, 1000 + MGMT_WARNING_AFTER_MS - 1), false, "a booting guest is not an outage");
  assert.equal(degradedManagement(down, 1000, 1000 + MGMT_WARNING_AFTER_MS), true);
  assert.equal(degradedManagement({ ...down, mgmtReady: true }, 1000, 1e9), false);
  assert.equal(degradedManagement({ state: "running", dockerReady: true }, 1000, 1e9), false, "an older runtime that does not report it says nothing");
  assert.equal(degradedManagement({ ...down, dockerReady: false }, 1000, 1e9), false, "Docker not ready is a different problem");
  assert.equal(degradedManagement({ ...down, state: "stopped" }, 1000, 1e9), false);
  assert.equal(degradedManagement(down, null, 1e9), false, "no outage start recorded");
});

// ---- UC-002: an engine that is alive but unreachable ---------------------------------------------------------------------------------
// The status the desktop actually received in the original incident: PID alive 17 days, every endpoint pathname gone, lock gone.
const incident = {
  state: "degraded", live: true, pid: 98475, processAgeSeconds: 17 * 86_400 + 3600, dockerReady: false, mgmtReady: false,
  missingEndpoints: ["docker", "management", "control"],
  reasons: ["lock-not-held", "engine-not-ready-after-startup", "docker-socket-missing", "management-socket-missing", "control-socket-missing"],
};

test("the UC-001 incident is unreachable: not starting, not stopped, and not something to start again", () => {
  assert.equal(isUnreachable(incident), true);
  assert.equal(apply("launching", incident), "unreachable", "bootstrap does not wait out its startup timeout for it");
  assert.equal(apply("starting", incident), "unreachable", "an engine that was 'starting' and turns out to have lost its endpoints stops being 'starting'");
  assert.equal(apply("ready", incident), "unreachable", "a ready window notices when a running engine loses its endpoints");
  assert.equal(apply("failed", incident), "unreachable");
  assert.equal(startAvailable(incident), false, "Start is never offered against a live engine");
  assert.equal(stoppedPanelVisible("stopped", incident), false, "the 'Harpoon is stopped' panel is never shown for it");
});

test("an unreachable phase is left alone, and a polled status that stays unreachable does not flap", () => {
  assert.equal(reconcilePhase("unreachable", incident, ctx), null);
  assert.equal(poll("starting", [incident, incident, incident]), "unreachable");
});

test("recovery: unreachable becomes ready the moment Docker answers, and follows a restart through its stages", () => {
  assert.equal(apply("unreachable", running), "ready");
  assert.equal(poll("ready", [incident, { state: "degraded", live: true, dockerReady: false }, running]), "ready");
  assert.equal(apply("unreachable", { state: "running", dockerReady: false }), "docker_starting");
  assert.equal(apply("unreachable", { state: "starting" }), "starting");
  assert.equal(apply("unreachable", { state: "booting" }), "vm_booting");
  assert.equal(apply("unreachable", { state: "stopped" }), "stopped", "once the engine is genuinely gone it is stopped, and Start is offered");
  assert.equal(startAvailable({ state: "stopped" }), true);
});

test("a degraded runtime with no engine behind it (a leftover socket) is not unreachable, and may be started", () => {
  const orphan = { state: "degraded", live: false, reasons: ["socket-without-runtime"] };
  assert.equal(isUnreachable(orphan), false);
  assert.equal(reconcilePhase("stopped", orphan, ctx), null);
  assert.equal(startAvailable(orphan), true);
});

test("a runtime that does not say whether an engine is alive is not started a second time", () => {
  const unknown = { state: "degraded" };
  assert.equal(isUnreachable(unknown), true);
  assert.equal(startAvailable(unknown), false);
});

test("the Deployments views are told 'not ready', never 'stopped', for a live engine that cannot be reached", () => {
  assert.equal(runtimeForDeployments(incident), "docker-not-ready");
  assert.equal(runtimeForDeployments({ state: "running", dockerReady: true }), "connected");
  assert.equal(runtimeForDeployments({ state: "running", dockerReady: false }), "docker-not-ready");
  assert.equal(runtimeForDeployments({ state: "starting" }), "docker-not-ready");
  assert.equal(runtimeForDeployments({ state: "stopping" }), "docker-not-ready");
  assert.equal(runtimeForDeployments({ state: "stopped" }), "stopped");
  assert.equal(runtimeForDeployments({ state: "degraded", live: false }), "stopped", "a leftover socket with no engine is not a runtime");
  assert.equal(runtimeForDeployments(null), "stopped");
});

test("the engine menu treats an unreachable engine as present: Start disabled, Stop and Restart left to the person", () => {
  assert.deepEqual(engineMenuState(incident, "x"), { label: "unreachable", present: true });
  assert.deepEqual(engineMenuState({ state: "running" }, "x"), { label: "running", present: true });
  assert.deepEqual(engineMenuState({ state: "stopped" }, "x"), { label: "stopped", present: false });
  assert.deepEqual(engineMenuState(null, "launching"), { label: "launching", present: false });
});

test("the notice says what the evidence supports and offers nothing that acts", () => {
  const n = unreachableNotice(incident);
  assert.match(n.summary, /alive \(PID 98475, running for 17d 1h\) but cannot be reached/);
  for (const name of ["the Docker socket", "the management socket", "the control socket"]) assert.ok(n.summary.includes(name), name);
  const text = [n.title, n.summary, ...n.guidance].join(" ");
  assert.match(text, /may still be running and serving/, "does not imply the applications stopped");
  assert.match(text, /did not start, stop or repair anything/);
  assert.doesNotMatch(text, /(?:is|are|has|have) stopped|not running|crashed/i, "claims no more than is known");
  assert.deepEqual(n.endpoints, ["docker", "management", "control"]);
  const found = unreachableNotice({ state: "degraded", live: true, pid: 12, reasons: ["engine-found-without-metadata"] });
  assert.match(found.summary, /runtime files say nothing is running, but an engine process is alive/);
  assert.match(unreachableNotice({ state: "degraded", live: true }).summary, /cannot be reached\.$/, "no endpoint list when none is known");
});

test("uptime reads as a person would say it", () => {
  assert.equal(describeUptime(5), "5s"); assert.equal(describeUptime(200), "3m 20s"); assert.equal(describeUptime(7380), "2h 3m"); assert.equal(describeUptime(17 * 86_400 + 3600), "17d 1h");
});

// --- a verified scan finds an engine the runtime files do not mention; a plain poll must not undo it ---------------------------------

const found = { state: "degraded", live: true, reasons: ["engine-found-without-metadata"], missingEndpoints: ["docker", "management", "control"] };
const polledStopped = { state: "stopped", live: false, reasons: [] };   // what the cheap poll says: the files are gone

test("a plain poll cannot clear an unreachable phase that a process scan established, nor re-enable Start", () => {
  assert.equal(holdsUnreachable(found), true);
  for (const s of [polledStopped, { state: "stale", live: false }, { state: "starting", live: true }, { state: "booting", live: true }]) {
    assert.equal(reconcilePhase("unreachable", s, { ...ctx, holdUnreachable: holdsUnreachable(found) }), null, s.state);
  }
  // every surface that offers Start, or says "stopped", is told otherwise while the phase is held
  assert.equal(startAvailable(polledStopped, "unreachable"), false);
  assert.equal(stoppedPanelVisible("unreachable", polledStopped), false);
  assert.equal(runtimeForDeployments(polledStopped, "unreachable"), "docker-not-ready");
  assert.deepEqual(engineMenuState(polledStopped, "unreachable"), { label: "unreachable", present: true });
  // the same plain status with no held evidence behaves as before (an engine that really went away is stopped, and may be started)
  assert.equal(reconcilePhase("unreachable", polledStopped, ctx), "stopped");
  assert.equal(startAvailable(polledStopped), true);
});

test("a held unreachable phase ends only when Docker answers, or the runtime reports a failure", () => {
  const hold = { ...ctx, holdUnreachable: true };
  assert.equal(reconcilePhase("unreachable", { state: "running", dockerReady: true }, hold), "ready");
  assert.equal(reconcilePhase("unreachable", { state: "running", dockerReady: false }, hold), "docker_starting");
  assert.equal(reconcilePhase("unreachable", { state: "failed" }, hold), "failed");
});

test("a bootstrap that runs out of time against a live engine is unreachable (age unknown never reads as a normal startup)", () => {
  const ageUnknown = { state: "starting", live: true, reasons: ["process-age-unknown", "startup-in-progress"], missingEndpoints: ["docker", "management", "control"] };
  assert.equal(timeoutPhase(ageUnknown), "unreachable");
  assert.equal(holdsUnreachable(ageUnknown), true, "and the phase it ends in is not undone by the next poll, which still says starting");
  assert.equal(reconcilePhase("unreachable", ageUnknown, { ...ctx, holdUnreachable: true }), null);
  assert.equal(timeoutPhase({ state: "starting", live: false }), "failed");
  assert.equal(timeoutPhase({ state: "starting" }), "failed");
  assert.equal(timeoutPhase(null), "failed");
  assert.equal(startAvailable(ageUnknown, "unreachable"), false);
});
