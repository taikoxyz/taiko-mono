//! Process-owned Docker resources and child processes, and their signal cleanup, independent of a
//! test's tokio runtime.

use std::{
    collections::BTreeMap,
    process::{Child, Command},
    sync::{Mutex, OnceLock},
};

use anyhow::{Result, anyhow};

use crate::docker::docker_blocking;

/// Networks and containers owned by this process. Docker mutations hold this lock so signal
/// cleanup cannot race an in-flight create.
pub(crate) fn resources() -> &'static Mutex<BTreeMap<String, Vec<String>>> {
    static RESOURCES: OnceLock<Mutex<BTreeMap<String, Vec<String>>>> = OnceLock::new();
    RESOURCES.get_or_init(Mutex::default)
}

/// Child processes owned by this process, by PID.
pub(crate) fn processes() -> &'static Mutex<BTreeMap<u32, Child>> {
    static PROCESSES: OnceLock<Mutex<BTreeMap<u32, Child>>> = OnceLock::new();
    PROCESSES.get_or_init(Mutex::default)
}

/// Kills `child`, the leader of its process group, with that group.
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
pub(crate) fn install() -> Result<()> {
    static INSTALLED: OnceLock<std::result::Result<(), String>> = OnceLock::new();
    INSTALLED
        .get_or_init(|| {
            let (ready_tx, ready_rx) = std::sync::mpsc::sync_channel(1);
            std::thread::Builder::new()
                .name("devnet-signal-cleanup".into())
                .spawn(move || {
                    let setup = (|| {
                        let runtime =
                            tokio::runtime::Builder::new_current_thread().enable_all().build()?;
                        let entered = runtime.enter();
                        let interrupt = tokio::signal::unix::signal(
                            tokio::signal::unix::SignalKind::interrupt(),
                        )?;
                        let terminate = tokio::signal::unix::signal(
                            tokio::signal::unix::SignalKind::terminate(),
                        )?;
                        drop(entered);
                        Ok::<_, std::io::Error>((runtime, interrupt, terminate))
                    })();
                    match setup {
                        Ok((runtime, mut interrupt, mut terminate)) => {
                            let _ = ready_tx.send(Ok(()));
                            let exit_code = runtime.block_on(async {
                                tokio::select! {
                                    _ = interrupt.recv() => 130,
                                    _ = terminate.recv() => 143,
                                }
                            });
                            let owned = resources().lock().unwrap();
                            for (network, containers) in owned.iter() {
                                if !containers.is_empty() {
                                    let mut args = vec!["rm", "-f", "-v"];
                                    args.extend(containers.iter().map(String::as_str));
                                    if let Err(error) = docker_blocking(&args) {
                                        eprintln!("signal cleanup: {error:#}");
                                    }
                                }
                                if let Err(error) = docker_blocking(&["network", "rm", network]) {
                                    eprintln!("signal cleanup: {error:#}");
                                }
                            }
                            for (_, mut child) in std::mem::take(&mut *processes().lock().unwrap())
                            {
                                kill_group(&mut child);
                            }
                            std::process::exit(exit_code);
                        }
                        Err(error) => {
                            let _ = ready_tx.send(Err(error.to_string()));
                        }
                    }
                })
                .map_err(|error| error.to_string())?;
            ready_rx.recv().map_err(|error| error.to_string())?
        })
        .as_ref()
        .map_err(|error| anyhow!("install test signal cleanup: {error}"))?;
    Ok(())
}
