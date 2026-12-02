use crate::runtime_state::{next_step, timeout_step, unreachable_message, Facts, Step};
use serde_json::json;
use std::sync::{mpsc, Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{AppHandle, Emitter};

const STATUS_EVENT: &str = "bootstrap-status";
const COMPLETE_EVENT: &str = "bootstrap-complete";
const INTERVAL: Duration = Duration::from_millis(750);
const TIMEOUT: Duration = Duration::from_secs(60);

struct Worker {
    stop: Arc<std::sync::atomic::AtomicBool>,
    wake: mpsc::Sender<()>,
    thread: thread::JoinHandle<()>,
}

fn state() -> &'static Mutex<Option<Worker>> {
    static STATE: OnceLock<Mutex<Option<Worker>>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(None))
}

fn now_ms() -> u128 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis()).unwrap_or(0)
}

fn emit_status(app: &AppHandle, status: &crate::HarpoonStatus) {
    let _ = app.emit(STATUS_EVENT, json!({
        "status": status,
        "observedAtMs": now_ms(),
    }));
}

fn emit_complete(app: &AppHandle, ok: bool, error: Option<String>) {
    let _ = app.emit(COMPLETE_EVENT, json!({ "ok": ok, "error": error }));
}

fn facts(status: &crate::HarpoonStatus) -> Facts<'_> {
    Facts { state: status.state.as_str(), docker_ready: status.docker_ready, live: status.live, expansion_active: status.expansion_active() }
}

/// An engine is alive and cannot be reached. This is not a failed start (nothing was started) and not a timeout (nothing is coming), so it
/// is its own completion: `degraded: true`, with the explanation and the status that produced it. Nothing is started, stopped or repaired.
fn emit_unreachable(app: &AppHandle, status: &crate::HarpoonStatus) {
    let message = unreachable_message(status.pid, status.process_age_seconds, &status.missing_endpoints, &status.reasons);
    let _ = app.emit(COMPLETE_EVENT, json!({ "ok": false, "degraded": true, "error": message, "status": status }));
}

pub fn start(app: AppHandle) -> Result<(), String> {
    stop();
    let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let worker_stop = stop.clone();
    let (wake, wake_rx) = mpsc::channel::<()>();
    let thread = thread::Builder::new().name("harpoon-bootstrap".into()).spawn(move || {
        let mut started = std::time::Instant::now();
        let initial = match crate::refresh_status() {
            Ok(status) => status,
            Err(error) => { emit_complete(&app, false, Some(error)); return; }
        };
        emit_status(&app, &initial);
        let mut current = initial;

        // "Stopped" is the runtime FILES speaking. Before deciding to start an engine, look at the processes once (a scan, never in the
        // poll loop below): an engine whose files are gone is still an engine, and must not be started on top of.
        if next_step(&facts(&current)) == Step::Start {
            if let Ok(verified) = crate::refresh_status_verified() {
                emit_status(&app, &verified);
                current = verified;
            }
        }
        match next_step(&facts(&current)) {
            Step::Failed => {
                let message = current.failure.as_ref().map(|failure| failure.message.clone()).unwrap_or_else(|| "Harpoon reported an authoritative runtime failure.".into());
                emit_complete(&app, false, Some(message));
                return;
            }
            Step::Unreachable => { emit_unreachable(&app, &current); return; }
            Step::Start => {
                match crate::start_harpoon_blocking() {
                    Err(error) => { emit_complete(&app, false, Some(error)); return; }
                    Ok(output) => {
                        // The launcher refuses to start over a live engine and says so. Then there is nothing to wait for: look, and report.
                        if output.to_lowercase().contains("already running") {
                            if let Ok(verified) = crate::refresh_status_verified() {
                                emit_status(&app, &verified);
                                if next_step(&facts(&verified)) == Step::Unreachable { emit_unreachable(&app, &verified); return; }
                            }
                        }
                    }
                }
            }
            Step::Wait | Step::Ready => {}
        }

        loop {
            if worker_stop.load(std::sync::atomic::Ordering::Relaxed) { return; }
            if started.elapsed() >= TIMEOUT {
                // One last look, with the process scan: an engine that is still alive is reported as such, not as a timed-out start.
                if let Ok(last) = crate::refresh_status_verified().or_else(|_| crate::refresh_status()) {
                    emit_status(&app, &last);
                    if timeout_step(&facts(&last)) == Step::Unreachable { emit_unreachable(&app, &last); return; }
                }
                emit_complete(&app, false, Some("Harpoon startup timed out.".into()));
                return;
            }
            match crate::refresh_status() {
                Ok(status) => {
                    // The startup clock does not run while a disk expansion has the VM stopped; it restarts when the expansion ends.
                    if status.expansion_active() { started = std::time::Instant::now(); }
                    emit_status(&app, &status);
                    match next_step(&facts(&status)) {
                        Step::Ready => { emit_complete(&app, true, None); return; }
                        Step::Failed => {
                            let message = status.failure.as_ref().map(|failure| failure.message.clone()).unwrap_or_else(|| "Harpoon reported an authoritative runtime failure.".into());
                            emit_complete(&app, false, Some(message));
                            return;
                        }
                        // An engine that was starting and turned out to be older than the startup grace and not ready: stop waiting for it.
                        Step::Unreachable => { emit_unreachable(&app, &status); return; }
                        Step::Start | Step::Wait => {}
                    }
                }
                Err(error) => {
                    emit_complete(&app, false, Some(error));
                    return;
                }
            }
            if wake_rx.recv_timeout(INTERVAL).is_ok() { return; }
        }
    }).map_err(|error| format!("failed to start bootstrap worker: {error}"))?;
    if let Ok(mut guard) = state().lock() {
        *guard = Some(Worker { stop, wake, thread });
    }
    Ok(())
}

pub fn stop() {
    let worker = state().lock().ok().and_then(|mut guard| guard.take());
    if let Some(worker) = worker {
        worker.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        let _ = worker.wake.send(());
        let _ = worker.thread.join();
    }
}
