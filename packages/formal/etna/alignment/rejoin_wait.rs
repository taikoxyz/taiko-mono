//! Observe a test-owned child without sending a signal.
use super::Process;

impl Process {
    pub(crate) async fn wait_exit(&mut self) -> std::io::Result<std::process::ExitStatus> {
        self.child.wait().await
    }
}
