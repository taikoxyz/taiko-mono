use std::{
    collections::BTreeMap,
    process::{Child, Command},
    sync::{Mutex, Once, OnceLock},
};

use tokio::signal::unix::{SignalKind, signal};

use crate::docker::remove;

/// Networks and containers owned by this process. Docker mutations hold this lock so signal
/// cleanup cannot race an in-flight create.
pub(crate) fn resources() -> &'static Mutex<BTreeMap<String, Vec<String>>> {
    static RESOURCES: OnceLock<Mutex<BTreeMap<String, Vec<String>>>> = OnceLock::new();
    RESOURCES.get_or_init(Mutex::default)
}

pub(crate) fn processes() -> &'static Mutex<BTreeMap<u32, Child>> {
    static PROCESSES: OnceLock<Mutex<BTreeMap<u32, Child>>> = OnceLock::new();
    PROCESSES.get_or_init(Mutex::default)
}

pub(crate) fn kill_group(child: &mut Child) {
    let _ = Command::new("kill").args(["-KILL", "--", &format!("-{}", child.id())]).status();
    let _ = child.wait();
}

/// The Docker label of this test run (`TAIKO_CLIENT_RS_TEST_RUN`, else this process).
pub(crate) fn run_label() -> String {
    let owner = std::env::var("TAIKO_CLIENT_RS_TEST_RUN")
        .ok()
        .filter(|owner| !owner.is_empty())
        .unwrap_or_else(|| format!("process-{}", std::process::id()));
    format!("taiko-client-rs.test-run={owner}")
}

/// Installs the process-wide SIGINT/SIGTERM cleanup once, on its own thread so it outlives
/// each test's runtime.
pub(crate) fn install() {
    static INSTALLED: Once = Once::new();
    INSTALLED.call_once(|| {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("the signal runtime builds");
        // Both handlers exist before the first container does.
        let (mut interrupt, mut terminate) = {
            let _entered = runtime.enter();
            (
                signal(SignalKind::interrupt()).expect("a SIGINT handler"),
                signal(SignalKind::terminate()).expect("a SIGTERM handler"),
            )
        };
        std::thread::spawn(move || {
            let exit_code = runtime.block_on(async {
                tokio::select! {
                    _ = interrupt.recv() => 130,
                    _ = terminate.recv() => 143,
                }
            });
            // Held until the exit, so that nothing new starts.
            let mut owned = resources().lock().unwrap();
            for (network, containers) in owned.iter_mut() {
                if let Err(error) = remove(network, containers) {
                    eprintln!("signal cleanup: {error:#}");
                }
            }
            for (_, mut child) in std::mem::take(&mut *processes().lock().unwrap()) {
                kill_group(&mut child);
            }
            std::process::exit(exit_code);
        });
    });
}
