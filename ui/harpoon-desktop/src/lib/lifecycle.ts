// How the desktop's bootstrap phase (footer, Overview "stopped" panel, overlay) follows the runtime's own status. The runtime is
// authoritative: a status that says Harpoon is running with Docker ready always wins over an earlier "stopped" or timed-out
// startup, so a stop/start (or an expansion) done from a terminal or another window reconciles by itself. Explicit in-progress phases
// started from this window and genuine failures are kept; only a confirmed status moves them.

export type BootstrapPhase = "launching" | "discovering" | "stopped" | "starting" | "vm_booting" | "docker_starting" | "ready" | "failed" | "unreachable";

export interface LifecycleStatus {
  state: string;
  dockerReady?: boolean;
  mgmtReady?: boolean;
  failure?: unknown;
  diskExpansion?: { active?: boolean } | null;
  /** UC-002: an engine process or lock holder exists. Absent from runtimes that predate it. */
  live?: boolean;
  /** UC-002: stable machine-readable codes explaining the state (docs/runtime-state.md). Unknown codes are informational. */
  reasons?: string[];
  missingEndpoints?: string[];
  pid?: number;
  processAgeSeconds?: number;
}

export interface ReconcileContext { binaryPath: boolean; statusError: boolean; holdUnreachable?: boolean }

const TRANSIENT: BootstrapPhase[] = ["discovering", "launching", "starting", "vm_booting", "docker_starting"];

/** The phase the UI should be in given a fresh status, or null to leave it alone. Pure; the caller applies it. */
export function reconcilePhase(phase: BootstrapPhase, status: LifecycleStatus | null | undefined, ctx: ReconcileContext): BootstrapPhase | null {
  if (!status) return null;
  const s = status.state;
  if (s === "running" && status.dockerReady) {
    if (!ctx.binaryPath) return null;
    // "stopped" and "failed" are not terminal: a start done outside this window, or a startup that was slow but succeeded, ends here.
    if (phase === "failed") return ctx.statusError || status.failure ? null : "ready";
    return phase === "ready" ? null : "ready";
  }
  // Evidence that a plain poll cannot contradict: a process scan found an engine the runtime files do not mention, or its age is unknown
  // (so it was never called degraded). A plain status still says stopped/starting; only a verified check, or Docker answering, ends this.
  if (phase === "unreachable" && ctx.holdUnreachable && (s === "stopped" || s === "stale" || s === "starting" || s === "booting")) return null;
  // a start made elsewhere is followed through its stages; "ready" and "failed" are only changed by the cases above and below
  const following = phase === "stopped" || phase === "starting" || phase === "vm_booting" || phase === "docker_starting" || phase === "unreachable";
  if (s === "running") return following ? "docker_starting" : null;   // running, Docker still coming up
  if (s === "starting") return phase === "stopped" || phase === "unreachable" ? "starting" : null;
  if (s === "booting") return phase === "stopped" || phase === "starting" || phase === "unreachable" ? "vm_booting" : null;
  // An engine that is alive but cannot be reached is neither "starting" (that would wait for something that is not coming) nor
  // "stopped" (that would offer to start a second engine and imply the workloads are gone). Whatever phase the window was in.
  if (isUnreachable(status)) return phase === "unreachable" ? null : "unreachable";
  if (s === "stopped" || s === "stale") return phase === "ready" || phase === "unreachable" || TRANSIENT.includes(phase) ? "stopped" : null;
  if (s === "failed") return phase === "failed" ? null : "failed";
  return null;
}

/** The engine process is alive (or holds the lock) but the runtime cannot be reached: state "degraded" with an engine behind it. A
 *  runtime that does not say (no `live`) is given the benefit of the doubt in the safe direction: it is not started a second time. */
export function isUnreachable(status: LifecycleStatus | null | undefined): boolean {
  return status?.state === "degraded" && status.live !== false;
}

/** Whether the "Harpoon is stopped / Start Harpoon" panel may be shown. Never against a runtime that reports itself running or starting. */
export function stoppedPanelVisible(phase: BootstrapPhase, status: LifecycleStatus | null | undefined): boolean {
  if (phase !== "stopped") return false;
  if (status && ["running", "starting", "booting", "stopping"].includes(status.state)) return false;
  if (isUnreachable(status)) return false;
  return !status?.diskExpansion?.active;
}

/** Start is offered only when nothing is running, in transition, unreachable, or being expanded. */
export function startAvailable(status: LifecycleStatus | null | undefined, phase?: BootstrapPhase): boolean {
  if (phase === "unreachable") return false;
  if (!status) return true;
  return !["running", "starting", "booting", "stopping"].includes(status.state) && !isUnreachable(status) && !status.diskExpansion?.active;
}

// --- an engine that is alive but unreachable (UC-002) ---------------------------------------------------------------------------------

const ENDPOINT_NAMES: Record<string, string> = { docker: "the Docker socket", management: "the management socket", control: "the control socket" };

export function describeUptime(seconds: number): string {
  const s = Math.floor(seconds);
  if (s >= 86_400) return `${Math.floor(s / 86_400)}d ${Math.floor((s % 86_400) / 3600)}h`;
  if (s >= 3600) return `${Math.floor(s / 3600)}h ${Math.floor((s % 3600) / 60)}m`;
  if (s >= 60) return `${Math.floor(s / 60)}m ${s % 60}s`;
  return `${s}s`;
}

/** What to tell the person. It says exactly what the evidence supports: the engine process is alive and cannot be reached. It does not say
 *  the applications stopped (they may well be serving through forwarded ports), and it offers nothing that starts, stops or repairs. */
export function unreachableNotice(status: LifecycleStatus): { title: string; summary: string; endpoints: string[]; guidance: string[] } {
  const who = status.pid !== undefined ? ` (PID ${status.pid}${status.processAgeSeconds !== undefined ? `, running for ${describeUptime(status.processAgeSeconds)}` : ""})` : "";
  const missing = (status.missingEndpoints ?? []).map((n) => ENDPOINT_NAMES[n] ?? `the ${n} endpoint`);
  const found = (status.reasons ?? []).includes("engine-found-without-metadata");
  const summary = found
    ? `Harpoon's runtime files say nothing is running, but an engine process is alive${who}. It was found by inspecting processes.`
    : `Harpoon's engine process is alive${who} but cannot be reached${missing.length ? `: ${missing.join(", ")} ${missing.length === 1 ? "is" : "are"} missing` : ""}.`;
  return {
    title: "Harpoon's engine is running but unreachable",
    summary,
    endpoints: status.missingEndpoints ?? [],
    guidance: [
      "Applications may still be running and serving through their forwarded ports. Nothing here shows that they stopped.",
      "Harpoon did not start, stop or repair anything, and it will not start a second engine while this one is alive.",
      "Open Diagnostics (or run `harpoon doctor`) for details. To restore the endpoints, back up what you rely on, stop the engine in a controlled way, then start it again.",
    ],
  };
}

/** What the Deployments views believe. A live engine that cannot be reached is "not ready", never "stopped": stopped would say the
 *  workloads are gone, which nothing here shows. */
export function runtimeForDeployments(status: LifecycleStatus | null | undefined, phase?: BootstrapPhase): "connected" | "stopped" | "docker-not-ready" {
  if (phase === "unreachable" && status?.state !== "running") return "docker-not-ready";
  if (!status) return "stopped";
  if (status.state === "running") return status.dockerReady ? "connected" : "docker-not-ready";
  if (status.state === "starting" || status.state === "booting" || status.state === "stopping" || isUnreachable(status)) return "docker-not-ready";
  return "stopped";
}

/** The label for the engine menu, and whether it treats the engine as present (so Start is disabled): an unreachable engine is present. */
export function engineMenuState(status: LifecycleStatus | null | undefined, fallback: string): { label: string; present: boolean } {
  if (isUnreachable(status) || fallback === "unreachable") return { label: "unreachable", present: true };
  const label = status?.state ?? fallback;
  return { label, present: ["running", "starting", "booting", "stopping"].includes(label) };
}

// --- startup that cannot hang, and degraded management ------------------------------------------------------------------------------

/** How long a running, Docker-ready runtime may sit behind the startup overlay before the overlay gives way. */
/** Whether an unreachable phase must survive plain polling (see reconcilePhase). */
export function holdsUnreachable(status: LifecycleStatus | null | undefined): boolean {
  const r = status?.reasons ?? [];
  return r.includes("engine-found-without-metadata") || r.includes("process-age-unknown");
}

/** A startup wait that ran out of time: an engine that is still alive is unreachable, not a failed start. */
export function timeoutPhase(last: LifecycleStatus | null | undefined): "unreachable" | "failed" {
  return last?.live === true ? "unreachable" : "failed";
}

export const OVERLAY_GRACE_MS = 10_000;
/** Management channel down this long (while Docker is ready) before a warning is shown; a booting guest answers Docker first. */
export const MGMT_WARNING_AFTER_MS = 20_000;

/** Resolves with the promise's value, or `undefined` when it has not settled in `ms`. Never rejects. */
export function withTimeout<T>(p: Promise<T>, ms: number): Promise<T | undefined> {
  return new Promise((resolve) => {
    const t = setTimeout(() => resolve(undefined), ms);
    p.then((v) => { clearTimeout(t); resolve(v); }, () => { clearTimeout(t); resolve(undefined); });
  });
}

/** The startup overlay may be dropped: a step of the bootstrap sequence is stuck but the runtime itself says running with Docker ready. */
export function overlayShouldYield(phase: BootstrapPhase, status: LifecycleStatus | null | undefined, actionInProgress: boolean): boolean {
  return !actionInProgress && TRANSIENT.includes(phase) && status?.state === "running" && Boolean(status.dockerReady);
}

/** Docker works but the guest management channel (exec, shell, filesystem stats, reclaim) does not, for long enough to be worth saying. */
export function degradedManagement(status: LifecycleStatus | null | undefined, downSince: number | null, now: number): boolean {
  return status?.state === "running" && Boolean(status.dockerReady) && status.mgmtReady === false && downSince !== null && now - downSince >= MGMT_WARNING_AFTER_MS;
}
