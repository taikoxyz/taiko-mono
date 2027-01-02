//! Copy a stopped, operator-owned Reth datadir into a new network and container.
//! This module exists only in the runner's staged test harness.
use super::*;
use crate::{
    app::free_port,
    boot::{RethNode, SNAPSHOT_CMD, local_url},
};

// Both images run the pinned node command. Reserve room before generating
// the source DB and before copying sparse database files into the reader.
const SOURCE: &str = r#"
test "$(df -k --output=avail /snapshot | tail -n 1)" -ge 1048576
exec "$@" --datadir /snapshot
"#;
const INSTALL: &str = r#"
test "$(df -k --output=avail / | tail -n 1)" -ge 1048576
mkdir /installed
cp -a --sparse=always /snapshot/. /installed/
exec "$@" --datadir /installed
"#;

impl StandaloneReth {
    /// Start the writer, or install its stopped database on an isolated reader.
    pub async fn local_snapshot(writer: Option<&Self>) -> Result<Self> {
        let genesis = EtnaGenesis::build()?;
        let tmp = tempfile::Builder::new().prefix("etna-el-").tempdir()?;
        let name = tmp.path().file_name().unwrap().to_string_lossy().to_string();
        let mut docker_env = DockerEnv::create(format!("{name}-net")).await?;
        let (http, auth) = (free_port()?, free_port()?);
        let http_port = format!("127.0.0.1:{http}:8545");
        let auth_port = format!("127.0.0.1:{auth}:8551");
        let image = std::env::var("ALETHIA_RETH_IMAGE")?;
        ensure!(image.starts_with("sha256:"), "expected the checked Reth image ID");
        let mut args = vec!["-p", &http_port, "-p", &auth_port];
        let (mount, jwt);
        let script = if let Some(source) = writer {
            let container = source.docker_container();
            docker(&["stop", "--signal", "SIGINT", "-t", "45", container])?;
            let exit = docker(&["inspect", "-f", "{{.State.ExitCode}}", container])?;
            ensure!(exit == "0", "snapshot writer exit {exit}");
            // Inherit the genesis and fixture JWT mounts as well. The writer's
            // volume stays read-only and is released after the reader exits.
            mount = format!("{container}:ro");
            args.extend(["--volumes-from", &mount]);
            INSTALL
        } else {
            let path = tmp.path().join("genesis.json");
            fs::write(&path, &genesis.json)?;
            mount = format!("{}:/genesis.json:ro", path.display());
            jwt = format!("{}:/jwt.hex:ro", jwt_path()?.display());
            args.extend(["-v", &mount, "-v", &jwt, "-v", "/snapshot"]);
            SOURCE
        };
        args.extend([image.as_str(), "/bin/sh", "-ec", script, "snapshot"]);
        args.extend(SNAPSHOT_CMD.split_whitespace());
        docker_env.run(&name, &args).await?;
        let node = RethNode { http: local_url(http)?, auth: local_url(auth)? };
        let provider = el_ready(&name, &node, &genesis).await?;
        Ok(Self {
            provider,
            http: node.http,
            auth: node.auth,
            genesis,
            docker: docker_env,
            _tmp: tmp,
        })
    }
}
