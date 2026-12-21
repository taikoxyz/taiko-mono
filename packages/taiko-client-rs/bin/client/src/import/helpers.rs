//! Runs the EL install helper under the root lock and checks its receipt before publication.
use super::*;
use alloy_consensus::Header;
use alloy_provider::Provider;
use serde::Deserialize;
use std::process::Output;

/// The helper's receipt beside the published datadir.
const RECEIPT: &str = "el.json";

/// Run a helper to completion and keep its output.
async fn run(mut command: tokio::process::Command, name: &str) -> R<Output> {
    command.output().await.map_err(|e| unavailable(format!("cannot run {name}: {:?}", e.kind())))
}

/// The identity fields of the EL helper's receipt; others are informational.
#[derive(Debug, PartialEq, Eq, Deserialize)]
struct ElIdentity {
    /// Runtime EL chain id.
    chain_id: u64,
    /// Original EL genesis hash.
    genesis_hash: B256,
    /// The installed state height s.
    height: u64,
    /// ELHash(s).
    block_hash: B256,
    /// The state root of s, recomputed from the installed leaves.
    state_root: B256,
    /// The inherited checkpoint q.
    finalized_height: u64,
    /// The hash at q.
    finalized_hash: B256,
    /// The first installed header: the header floor.
    first_header: u64,
    /// The last installed header, s.
    last_header: u64,
}

/// Parse the EL receipt; any unreadable receipt is unavailable.
fn receipt(bytes: &[u8]) -> R<ElIdentity> {
    serde_json::from_slice(bytes).map_err(|_| unavailable("invalid etna-el-import receipt"))
}

/// Accept the EL receipt only if it names the authenticated state, q and header range.
fn check_el(stdout: &[u8], expected: &ElIdentity) -> R<()> {
    let receipt = receipt(stdout)?;
    if receipt != *expected {
        return Err(unavailable(format!(
            "etna-el-import installed {receipt:?}, not the authenticated checkpoint {expected:?}"
        )));
    }
    Ok(())
}

/// Answer a published root only if its receipt names the authenticated checkpoint.
pub(super) fn check_installed(ready: &Path, checkpoint: &Checkpoint) -> R<()> {
    let installed = receipt(&read(&ready.join(RECEIPT), 1 << 20)?)?;
    if (installed.height, installed.block_hash) !=
        (checkpoint.landing.height, checkpoint.landing.el_hash)
    {
        return Err(bad(format!(
            "ROOT/ready holds the EL at {} ({}), not the selected checkpoint",
            installed.height, installed.block_hash
        )));
    }
    Ok(())
}

/// Original EL identity from the operator-selected chainspec.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ChainIdentity {
    /// Runtime chain id.
    chain_id: u64,
    /// Original EL block-zero hash, not the Etna start hash.
    genesis_hash: B256,
}

/// Ask the helper for the original EL genesis hash, so the install receipt is fully checked even
/// when Etna starts above block zero.
async fn chain_identity(lock: &File, inputs: &Inputs, chain_id: u64) -> R<B256> {
    let mut command = helper_command(lock, &inputs.el_helper);
    command
        .arg("chain-identity")
        .arg("--chain")
        .arg(&inputs.el_chain)
        .arg("--chain-id")
        .arg(chain_id.to_string());
    let output = run(command, "etna-el-import chain-identity").await?;
    match output.status.code() {
        Some(0) => {}
        Some(1) => return Err(bad("etna-el-import rejected the runtime chain; see its stderr")),
        _ => return Err(unavailable("etna-el-import could not read the runtime chain identity")),
    }
    let identity: ChainIdentity = serde_json::from_slice(&output.stdout)
        .map_err(|_| unavailable("invalid etna-el-import chain identity"))?;
    if identity.chain_id != chain_id || identity.genesis_hash.is_zero() {
        return Err(unavailable("etna-el-import runtime chain identity differs"));
    }
    Ok(identity.genesis_hash)
}

/// The canonical EL header at `number` from `--l2.http`; never trusted until hash-linked.
async fn header(provider: &alloy_provider::RootProvider, number: u64) -> R<Header> {
    let raw: alloy_primitives::Bytes = provider
        .raw_request("debug_getRawHeader".into(), (format!("0x{number:x}"),))
        .await
        .map_err(|_| unavailable(format!("the EL source has no header {number}")))?;
    let header: Header =
        alloy_rlp::decode_exact(&raw).map_err(|_| bad("invalid execution header RLP"))?;
    if alloy_rlp::encode(&header).as_slice() != raw.as_ref() {
        return Err(bad("noncanonical execution header RLP"));
    }
    Ok(header)
}

/// Read and authenticate s's EL header context, then install the EL from `--el-source` into the
/// absent `stage/ready/el`, keeping the checked receipt beside it. Exit 1 is a candidate
/// rejection; any other failure is unavailable.
pub(super) async fn el_install(
    lock: &File,
    inputs: &Inputs,
    stage: &Path,
    params: &abci::ChainParams,
    l1: &OwnL1,
    checkpoint: &Checkpoint,
) -> R<()> {
    let ready = stage.join("ready");
    let datadir = ready.join("el");
    if !fs::metadata(&ready).map_err(io)?.is_dir() || exists(&datadir)? {
        return Err(unavailable("the EL install needs stage/ready and no stage/ready/el"));
    }
    let provider = rpc::client::connect_http_with_limits(
        inputs.l2_http.clone(),
        std::time::Duration::from_secs(30),
        8 << 20,
    );
    let context = lander::el_bootstrap::el_context(checkpoint, params, l1, async |n| {
        header(&provider, n).await
    })
    .await?;
    let landing = &checkpoint.landing;
    let terminal = context.headers.last().expect("the context ends at s");
    let expected = ElIdentity {
        chain_id: params.l2_chain_id,
        genesis_hash: chain_identity(lock, inputs, params.l2_chain_id).await?,
        height: landing.height,
        block_hash: landing.el_hash,
        state_root: terminal.state_root,
        finalized_height: context.finalized_height,
        finalized_hash: context.finalized_hash,
        first_header: context.headers[0].number,
        last_header: landing.height,
    };
    let path = stage.join("headers.jsonl");
    lander::el_bootstrap::write_el_manifest(
        create(&path)?,
        params.l2_chain_id,
        context.finalized_height,
        context.finalized_hash,
        &context.headers,
    )
    .map_err(io)?;
    let mut command = helper_command(lock, &inputs.el_helper);
    command
        .arg("install")
        .arg("--source")
        .arg(&inputs.el_source)
        .arg("--datadir")
        .arg(&datadir)
        .arg("--scratch-parent")
        .arg(stage.join("scratch"))
        .arg("--chain")
        .arg(&inputs.el_chain)
        .arg("--manifest")
        .arg(&path)
        .arg("--chain-id")
        .arg(params.l2_chain_id.to_string())
        .arg("--trusted-el-hash")
        .arg(landing.el_hash.to_string())
        .arg("--trusted-state-root")
        .arg(terminal.state_root.to_string())
        .arg("--trusted-genesis-hash")
        .arg(expected.genesis_hash.to_string());
    let output = run(command, "etna-el-import").await?;
    match output.status.code() {
        Some(0) => check_el(&output.stdout, &expected)?,
        Some(1) => {
            return Err(bad("etna-el-import rejected the EL dataset or manifest; see its stderr"));
        }
        _ => {
            return Err(unavailable(format!(
                "etna-el-import install failed ({}); see its stderr",
                output.status
            )));
        }
    }
    use std::io::Write;
    create(&ready.join(RECEIPT))?.write_all(&output.stdout).map_err(io)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn receipt_json() -> Value {
        json!({
            "schema": 1, "helper_version": "0.1.0", "alethia_revision": "a", "reth_revision": "r",
            "chain_id": 167001, "genesis_hash": B256::repeat_byte(1), "height": 900,
            "block_hash": B256::repeat_byte(2), "state_root": B256::repeat_byte(3),
            "finalized_height": 606, "finalized_hash": B256::repeat_byte(4), "first_header": 600,
            "last_header": 900, "header_count": 301,
            "state": {"accounts": 1, "storage_slots": 0, "bytecodes": 0, "storage_v2": true}
        })
    }

    #[test]
    fn el_receipt_must_name_the_authenticated_state_and_header_range() {
        let expected = ElIdentity {
            chain_id: 167001,
            genesis_hash: B256::repeat_byte(1),
            height: 900,
            block_hash: B256::repeat_byte(2),
            state_root: B256::repeat_byte(3),
            finalized_height: 606,
            finalized_hash: B256::repeat_byte(4),
            first_header: 600,
            last_header: 900,
        };
        let receipt = receipt_json();
        check_el(&serde_json::to_vec(&receipt).unwrap(), &expected).unwrap();
        for (key, value) in [
            ("chain_id", json!(1)),
            ("genesis_hash", json!(B256::repeat_byte(9))),
            ("height", json!(899)),
            ("block_hash", json!(B256::repeat_byte(9))),
            ("state_root", json!(B256::repeat_byte(9))),
            ("finalized_height", json!(600)),
            ("finalized_hash", json!(B256::repeat_byte(9))),
            ("first_header", json!(601)),
            ("last_header", json!(899)),
        ] {
            let mut changed = receipt.clone();
            changed[key] = value;
            assert!(
                matches!(
                    check_el(&serde_json::to_vec(&changed).unwrap(), &expected),
                    Err(ImportError::Unavailable(_))
                ),
                "{key}"
            );
            changed.as_object_mut().unwrap().remove(key);
            assert!(check_el(&serde_json::to_vec(&changed).unwrap(), &expected).is_err(), "{key}");
        }
    }

    /// A rerun answers from the published receipt only for the same s and EL hash.
    #[test]
    fn a_published_root_answers_only_its_own_checkpoint() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join(RECEIPT), receipt_json().to_string()).unwrap();
        let checkpoint = |height, el_hash| Checkpoint {
            landing: lander::el_bootstrap::Landing {
                height,
                parent_height: 600,
                generation: 0,
                el_hash,
                comet_hash: B256::repeat_byte(5),
            },
            start: 0,
            trust_height: 917,
            trust_hash: B256::repeat_byte(6),
        };
        check_installed(dir.path(), &checkpoint(900, B256::repeat_byte(2))).unwrap();
        for other in [checkpoint(906, B256::repeat_byte(2)), checkpoint(900, B256::repeat_byte(9))]
        {
            assert!(matches!(check_installed(dir.path(), &other), Err(ImportError::Candidate(_))));
        }
        fs::remove_file(dir.path().join(RECEIPT)).unwrap();
        assert!(matches!(
            check_installed(dir.path(), &checkpoint(900, B256::repeat_byte(2))),
            Err(ImportError::Unavailable(_))
        ));
    }
}
