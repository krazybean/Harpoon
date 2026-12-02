//! What the desktop does with a runtime status (UC-002). Pure: no Tauri, no I/O, no dependencies, so every case is unit-tested on its
//! own (`rustc --test runtime_state.rs` works) and the bootstrap worker only has to call it.
//!
//! The failure it exists for: an engine that is alive and serving but whose sockets and lock have vanished reported `starting` forever,
//! so the desktop waited out its startup timeout, and had no word for "alive but unreachable". The rule it enforces is one-directional:
//! **a status that says an engine is alive can never lead to starting another one**, whatever its `state` string says.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Step {
    /// Nothing is running and nothing claims to be: start the engine.
    Start,
    /// Something is in progress (starting, booting, stopping, Docker not answering yet): keep polling.
    Wait,
    /// Running with Docker answering.
    Ready,
    /// The runtime recorded a failure.
    Failed,
    /// An engine is alive but cannot be reached. Report it; start, stop and repair nothing.
    Unreachable,
}

/// The few fields of a status that decide the step. `live` is `None` for a runtime that predates it.
pub struct Facts<'a> {
    pub state: &'a str,
    pub docker_ready: Option<bool>,
    pub live: Option<bool>,
    pub expansion_active: bool,
}

pub fn next_step(f: &Facts) -> Step {
    let live = f.live == Some(true);
    match f.state {
        "failed" => Step::Failed,
        // "degraded" is either an engine that is alive and unreachable, or a leftover socket with no engine behind it. Only a runtime
        // that says so explicitly (`live: false`) is treated as the second; one that does not say is never started on top of.
        "degraded" => {
            if f.live == Some(false) { start_or_wait(f) } else { Step::Unreachable }
        }
        // A stopped/stale status is the runtime FILES speaking. If anything says an engine is alive, it is not stopped.
        "stopped" | "stale" => {
            if live { Step::Unreachable } else { start_or_wait(f) }
        }
        "running" => {
            if f.docker_ready == Some(true) { Step::Ready } else { Step::Wait }
        }
        // starting, booting, stopping, and anything a newer runtime adds: wait, never act.
        _ => Step::Wait,
    }
}

/// What a bootstrap that has used up its time does. An engine that is still alive was never going to become ready in this window (its age
/// may be unknown, so it was never called degraded): that is unreachable, not "startup timed out", and never a reason to start another.
pub fn timeout_step(f: &Facts) -> Step {
    if f.live == Some(true) { Step::Unreachable } else { Step::Failed }
}

/// A disk expansion stops and starts the VM itself; starting it here would fight it for the lifecycle lock.
fn start_or_wait(f: &Facts) -> Step {
    if f.expansion_active { Step::Wait } else { Step::Start }
}

/// "17d 1h", "3m 20s".
pub fn describe_age(seconds: f64) -> String {
    let s = if seconds.is_finite() && seconds > 0.0 { seconds as u64 } else { 0 };
    if s >= 86_400 { format!("{}d {}h", s / 86_400, (s % 86_400) / 3600) }
    else if s >= 3600 { format!("{}h {}m", s / 3600, (s % 3600) / 60) }
    else if s >= 60 { format!("{}m {}s", s / 60, s % 60) }
    else { format!("{}s", s) }
}

fn endpoint_name(code: &str) -> String {
    match code {
        "docker" => "the Docker socket".to_string(),
        "management" => "the management socket".to_string(),
        "control" => "the control socket".to_string(),
        other => format!("the {} endpoint", other),
    }
}

/// What to tell the person. It says what the evidence supports (the engine process is alive and cannot be reached), does not say the
/// applications stopped, and offers nothing that starts, stops or repairs.
pub fn unreachable_message(pid: Option<u64>, age_seconds: Option<f64>, missing: &[String], reasons: &[String]) -> String {
    let who = match (pid, age_seconds) {
        (Some(p), Some(a)) => format!(" (PID {}, running for {})", p, describe_age(a)),
        (Some(p), None) => format!(" (PID {})", p),
        _ => String::new(),
    };
    let found = reasons.iter().any(|r| r == "engine-found-without-metadata");
    let head = if found {
        format!("Harpoon's runtime files say nothing is running, but an engine process is alive{}.", who)
    } else if missing.is_empty() {
        format!("Harpoon's engine process is alive{} but cannot be reached.", who)
    } else {
        let names: Vec<String> = missing.iter().map(|m| endpoint_name(m)).collect();
        format!("Harpoon's engine process is alive{} but cannot be reached: {} {} missing.", who, names.join(", "), if names.len() == 1 { "is" } else { "are" })
    };
    format!("{} Applications may still be running and serving through their forwarded ports. Nothing was started, stopped or repaired, and no second engine will be started while this one is alive. Run `harpoon doctor` for details.", head)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn step(state: &str, docker: Option<bool>, live: Option<bool>) -> Step {
        next_step(&Facts { state, docker_ready: docker, live, expansion_active: false })
    }

    #[test]
    fn healthy_stopped_and_in_progress_runtimes_behave_as_before() {
        assert_eq!(step("running", Some(true), Some(true)), Step::Ready);
        assert_eq!(step("running", Some(false), Some(true)), Step::Wait);
        assert_eq!(step("running", None, None), Step::Wait, "an older runtime that does not say is not ready");
        assert_eq!(step("stopped", None, Some(false)), Step::Start);
        assert_eq!(step("stale", None, Some(false)), Step::Start);
        assert_eq!(step("stopped", None, None), Step::Start, "a runtime that predates `live` and says stopped still starts");
        for s in ["starting", "booting", "stopping", "something-newer"] { assert_eq!(step(s, None, Some(true)), Step::Wait, "{}", s); }
        assert_eq!(step("failed", None, None), Step::Failed);
    }

    #[test]
    fn the_uc001_incident_is_unreachable_and_never_a_startup_timeout_or_a_second_engine() {
        // alive 17 days, every endpoint gone: the runtime reports degraded + live
        assert_eq!(step("degraded", Some(false), Some(true)), Step::Unreachable);
    }

    #[test]
    fn a_live_engine_is_never_started_on_top_of() {
        // Every state string, with `live: true`: the step is never Start.
        for state in ["stopped", "stale", "degraded", "starting", "booting", "stopping", "running", "failed", "unknown", ""] {
            for docker in [None, Some(false), Some(true)] {
                assert_ne!(step(state, docker, Some(true)), Step::Start, "state {:?} docker {:?}", state, docker);
            }
        }
        // ...including a status whose files claim it is stopped while a process is alive
        assert_eq!(step("stopped", None, Some(true)), Step::Unreachable);
        assert_eq!(step("stale", None, Some(true)), Step::Unreachable);
    }

    #[test]
    fn a_degraded_runtime_that_does_not_say_whether_an_engine_is_alive_is_not_started_on_top_of() {
        assert_eq!(step("degraded", None, None), Step::Unreachable);
    }

    #[test]
    fn a_leftover_socket_with_no_engine_behind_it_may_be_started() {
        assert_eq!(step("degraded", None, Some(false)), Step::Start);
    }

    #[test]
    fn nothing_starts_while_a_disk_expansion_owns_the_vm() {
        let f = |state: &'static str, live| Facts { state, docker_ready: None, live, expansion_active: true };
        assert_eq!(next_step(&f("stopped", Some(false))), Step::Wait);
        assert_eq!(next_step(&f("stale", None)), Step::Wait);
        assert_eq!(next_step(&f("degraded", Some(false))), Step::Wait);
        assert_eq!(next_step(&f("degraded", Some(true))), Step::Unreachable, "a live engine is still reported");
    }

    #[test]
    fn a_bootstrap_that_runs_out_of_time_with_a_live_engine_reports_it_unreachable() {
        let f = |state: &'static str, live| Facts { state, docker_ready: Some(false), live, expansion_active: false };
        // age unknown: the classifier says "starting" forever; the deadline is what ends the wait
        assert_eq!(timeout_step(&f("starting", Some(true))), Step::Unreachable);
        assert_eq!(timeout_step(&f("booting", Some(true))), Step::Unreachable);
        assert_eq!(timeout_step(&f("starting", Some(false))), Step::Failed);
        assert_eq!(timeout_step(&f("starting", None)), Step::Failed);
    }

    #[test]
    fn recovery_is_a_matter_of_the_next_status() {
        let seq = [("degraded", Some(false), Some(true)), ("running", Some(true), Some(true))];
        let steps: Vec<Step> = seq.iter().map(|(s, d, l)| step(s, *d, *l)).collect();
        assert_eq!(steps, vec![Step::Unreachable, Step::Ready]);
    }

    #[test]
    fn the_message_says_what_is_known_and_claims_no_more() {
        let missing = vec!["docker".to_string(), "management".to_string(), "control".to_string()];
        let m = unreachable_message(Some(98475), Some(17.0 * 86_400.0 + 3600.0), &missing, &[]);
        assert!(m.contains("PID 98475, running for 17d 1h"), "{}", m);
        assert!(m.contains("the Docker socket, the management socket, the control socket are missing"), "{}", m);
        assert!(m.contains("may still be running and serving"), "{}", m);
        assert!(m.contains("Nothing was started, stopped or repaired"), "{}", m);
        let lower = m.to_lowercase();
        for forbidden in ["has stopped", "have stopped", "crashed", "failed to start", "is not running"] { assert!(!lower.contains(forbidden), "{}", forbidden); }
        let one = unreachable_message(Some(1), None, &["docker".to_string()], &[]);
        assert!(one.contains("the Docker socket is missing"), "{}", one);
        let found = unreachable_message(Some(7), None, &[], &["engine-found-without-metadata".to_string()]);
        assert!(found.contains("runtime files say nothing is running, but an engine process is alive"), "{}", found);
        assert!(unreachable_message(None, None, &[], &[]).contains("cannot be reached."));
    }

    #[test]
    fn ages_read_as_a_person_would_say_them() {
        assert_eq!(describe_age(5.0), "5s");
        assert_eq!(describe_age(200.0), "3m 20s");
        assert_eq!(describe_age(7380.0), "2h 3m");
        assert_eq!(describe_age(17.0 * 86_400.0 + 3600.0), "17d 1h");
        assert_eq!(describe_age(f64::NAN), "0s");
        assert_eq!(describe_age(-4.0), "0s");
    }
}
