//! Fresh Comet home and empty app directory for a prepared generation. Install never reads,
//! copies or creates a registered key, HRS or signing authority (RECOV-8.2-1..3).
use super::{
    RecoveryCommandError,
    plan::{RecoveryPlan, parent, read_bounded, sync_dir, write_new},
};
use std::{
    os::unix::fs::{DirBuilderExt, PermissionsExt},
    path::{Path, PathBuf},
};

/// Longest Unix socket path without NUL that fits macOS `sun_path`; the supervisor uses the same.
const MAX_UNIX_SOCKET_PATH: usize = 103;
/// The longest name the supervisor gives a per-start signer socket in `<home>/run`.
const SIGNER_SOCKET_SAMPLE: &str = "run/signer-0000000000000000.sock";
/// The app's private trust socket in its data directory.
const TRUST_SOCKET: &str = "checkpoint-trust.sock";
/// Comet's subdirectories; `run/` holds the supervisor's signer sockets.
const HOME_DIRS: [&str; 3] = ["config", "data", "run"];

/// Writes `home` and `app_dir` for `plan`, or completes an interrupted install of the same
/// inputs; a repeated install changes nothing.
///
/// A non-empty app directory is refused: an earlier generation's latches must never count
/// (RECOV-8-14/16, SYNC-9-5c). genesis.json is written last as the completion marker. Nothing is
/// chowned.
pub fn install(
    plan: &RecoveryPlan,
    comet_config: &Path,
    node_key: &Path,
    home: &Path,
    app_dir: &Path,
) -> Result<(), RecoveryCommandError> {
    plan.validate()?;
    let template = parse_comet_template(
        &read_bounded(comet_config, 1024 * 1024)
            .map_err(|_| RecoveryCommandError::Missing("readable Comet config template"))?,
    )?;
    let validator = validator_template(&template)?;
    let config = normalized_comet_config(template)?;
    let key = read_bounded(node_key, 16 * 1024)
        .map_err(|_| RecoveryCommandError::Missing("readable Comet node key"))?;
    validate_node_key(&key)?;
    check_socket_paths(home, app_dir, validator)?;
    check_fresh_app(app_dir)?;
    // genesis.json stays last: the completion marker.
    let files =
        [("config.toml", config), ("node_key.json", key), ("genesis.json", plan.genesis.to_vec())];
    check_fresh_home(home, &files)?;

    private_dir(home)?;
    for name in HOME_DIRS {
        private_dir(&home.join(name))?;
    }
    private_dir(app_dir)?;
    let config_dir = home.join("config");
    let (marker, contents) = files.split_last().expect("three files");
    for (name, bytes) in contents {
        publish(&config_dir, name, bytes)?;
    }
    crate::store_instance::ensure(&home.join("data"))
        .map_err(|_| RecoveryCommandError::Io("store instance ID"))?;
    for dir in HOME_DIRS.iter().map(|name| home.join(name)).chain([home.to_path_buf()]) {
        sync_dir(&dir)?;
    }
    sync_dir(parent(home))?;
    sync_dir(app_dir)?;
    sync_dir(parent(app_dir))?;
    publish(&config_dir, marker.0, &marker.1)?;
    sync_dir(&config_dir)
}

/// `path` with its existing parent resolved, as the supervisor and the app resolve theirs.
fn resolved(path: &Path) -> Result<PathBuf, RecoveryCommandError> {
    let name = path.file_name().ok_or(RecoveryCommandError::Parse("store directory path"))?;
    Ok(parent(path)
        .canonicalize()
        .map_err(|_| RecoveryCommandError::Missing("existing parent of each new store"))?
        .join(name))
}

/// Refuses a home or app directory whose trust or (validator) signer socket path is too long.
fn check_socket_paths(
    home: &Path,
    app_dir: &Path,
    validator: bool,
) -> Result<(), RecoveryCommandError> {
    let fits = |path: PathBuf| path.as_os_str().len() <= MAX_UNIX_SOCKET_PATH;
    if !fits(resolved(app_dir)?.join(TRUST_SOCKET)) {
        return Err(RecoveryCommandError::Missing("shorter app directory path for its Unix socket"));
    }
    if validator && !fits(resolved(home)?.join(SIGNER_SOCKET_SAMPLE)) {
        return Err(RecoveryCommandError::Missing("shorter Comet home path for the signer socket"));
    }
    Ok(())
}

/// The names of a directory's entries.
fn entries(dir: &Path) -> Result<Vec<String>, RecoveryCommandError> {
    std::fs::read_dir(dir)
        .map_err(|_| RecoveryCommandError::Io("read directory"))?
        .map(|entry| {
            entry
                .map_err(|_| RecoveryCommandError::Io("read directory"))
                .map(|e| e.file_name().to_string_lossy().into_owned())
        })
        .collect()
}

/// Whether `path` is absent (false) or a real directory (true); anything else is refused.
fn existing_dir(path: &Path, refusal: &'static str) -> Result<bool, RecoveryCommandError> {
    match std::fs::symlink_metadata(path) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(_) => Err(RecoveryCommandError::Io("directory metadata")),
        Ok(metadata) if metadata.is_dir() => Ok(true),
        Ok(_) => Err(RecoveryCommandError::Missing(refusal)),
    }
}

/// The new generation's app directory must be absent or empty.
fn check_fresh_app(app_dir: &Path) -> Result<(), RecoveryCommandError> {
    const FRESH: &str = "fresh empty app directory";
    if existing_dir(app_dir, FRESH)? && !entries(app_dir)?.is_empty() {
        return Err(RecoveryCommandError::Missing(FRESH));
    }
    Ok(())
}

/// The home may only hold what an earlier run of this same install wrote.
fn check_fresh_home(home: &Path, files: &[(&str, Vec<u8>)]) -> Result<(), RecoveryCommandError> {
    const FRESH: &str = "fresh Comet home";
    if !existing_dir(home, FRESH)? {
        return Ok(());
    }
    for name in entries(home)? {
        if !HOME_DIRS.contains(&name.as_str()) || !existing_dir(&home.join(&name), FRESH)? {
            return Err(RecoveryCommandError::Missing(FRESH));
        }
        let own = |entry: &String| {
            name == "data" &&
                [crate::store_instance::FILE, crate::store_instance::TEMPORARY]
                    .contains(&entry.as_str())
        };
        if name != "config" && !entries(&home.join(&name))?.iter().all(own) {
            return Err(RecoveryCommandError::Missing(FRESH));
        }
    }
    let config = home.join("config");
    if !existing_dir(&config, FRESH)? {
        return Ok(());
    }
    for name in entries(&config)? {
        if let Some((_, bytes)) = files.iter().find(|(file, _)| *file == name) {
            if read_bounded(&config.join(&name), bytes.len() as u64 + 1)
                .map_err(|_| RecoveryCommandError::PlanMismatch)? !=
                *bytes
            {
                return Err(RecoveryCommandError::PlanMismatch);
            }
        } else if !files.iter().any(|(file, _)| name == temporary(file)) {
            return Err(RecoveryCommandError::Missing(FRESH));
        }
    }
    Ok(())
}

/// Creates a private directory, or makes an existing real one private.
fn private_dir(path: &Path) -> Result<(), RecoveryCommandError> {
    if existing_dir(path, "real directory")? {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))
            .map_err(|_| RecoveryCommandError::Io("make directory private"))
    } else {
        std::fs::DirBuilder::new()
            .mode(0o700)
            .create(path)
            .map_err(|_| RecoveryCommandError::Io("create private directory"))
    }
}

/// This install's temporary name for `name`.
fn temporary(name: &str) -> String {
    format!(".{name}.tmp")
}

/// Writes `dir/name` through a temporary file unless it exists ([`check_fresh_home`] checked it).
fn publish(dir: &Path, name: &str, bytes: &[u8]) -> Result<(), RecoveryCommandError> {
    let target = dir.join(name);
    if std::fs::symlink_metadata(&target).is_ok() {
        return Ok(());
    }
    let pending = dir.join(temporary(name));
    if std::fs::symlink_metadata(&pending).is_ok() {
        std::fs::remove_file(&pending)
            .map_err(|_| RecoveryCommandError::Io("discard an interrupted write"))?;
    }
    write_new(&pending, bytes)?;
    std::fs::rename(&pending, &target).map_err(|_| RecoveryCommandError::Io("publish file"))
}

/// Accept a TOML template only when Rust and stock Viper see the same keys: literal dotted keys
/// and mixed-case aliases would shadow normalized settings.
pub(crate) fn parse_comet_template(bytes: &[u8]) -> Result<toml::Table, RecoveryCommandError> {
    let value: toml::Value = toml::from_str(
        std::str::from_utf8(bytes).map_err(|_| RecoveryCommandError::Parse("Comet template"))?,
    )
    .map_err(|_| RecoveryCommandError::Parse("Comet template"))?;
    if !canonical_comet_keys(&value) {
        return Err(RecoveryCommandError::Parse("ambiguous Comet configuration key"))
    }
    match value {
        toml::Value::Table(table) => Ok(table),
        _ => Err(RecoveryCommandError::Parse("Comet template")),
    }
}

/// Whether every key, at any depth, uses only lowercase ASCII, digits, `-` and `_`.
fn canonical_comet_keys(value: &toml::Value) -> bool {
    match value {
        toml::Value::Table(table) => table.iter().all(|(key, v)| {
            !key.is_empty() &&
                key.bytes().all(|b| {
                    b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-')
                }) &&
                canonical_comet_keys(v)
        }),
        toml::Value::Array(values) => values.iter().all(canonical_comet_keys),
        _ => true,
    }
}

/// Whether the template configures an external signer (a validator); a full node has none.
fn validator_template(table: &toml::Table) -> Result<bool, RecoveryCommandError> {
    Ok(!table
        .get("priv_validator_laddr")
        .map(|v| v.as_str().ok_or(RecoveryCommandError::Parse("Comet signer address")))
        .transpose()?
        .unwrap_or("")
        .is_empty())
}

/// Whether a template keeps the settings every validator pins (START-10-6, LIMIT-12-2). Stock
/// defaults may be absent; `p2p.pex` and `p2p.max_num_inbound_peers` must be set. A bare integer
/// tolerance is nanoseconds to Comet, so only duration strings count.
fn stock_validator_settings(table: &toml::Table) -> bool {
    // `Ok(None)` when a section on `path` is absent, `Err` when one is not a table.
    let section = |path: &[&str]| {
        path.iter().try_fold(Some(table), |fields, name| match fields.and_then(|f| f.get(*name)) {
            None => Ok(None),
            Some(value) => value.as_table().map(Some).ok_or(()),
        })
    };
    let stock = |path: &[&str], key: &str, allowed: fn(&toml::Value) -> bool| {
        section(path).is_ok_and(|fields| fields.is_none_or(|f| f.get(key).is_none_or(allowed)))
    };
    let set = |path: &[&str], key: &str, allowed: fn(&toml::Value) -> bool| {
        section(path).is_ok_and(|fields| fields.and_then(|f| f.get(key)).is_some_and(allowed))
    };
    let off = |v: &toml::Value| v.as_bool() == Some(false);
    stock(&["blocksync"], "adaptive_sync", off) &&
        stock(&["consensus"], "double_sign_check_height", |v| v.as_integer() == Some(0)) &&
        stock(&["consensus"], "block_time_tolerance", |v| {
            v.as_str().is_some_and(|s| matches!(s, "1m0s" | "60s" | "1m"))
        }) &&
        set(&["p2p"], "pex", off) &&
        set(&["p2p"], "max_num_inbound_peers", |v| v.as_integer() == Some(0)) &&
        stock(&["p2p"], "seeds", |v| {
            v.as_str().is_some_and(|seeds| seeds.split(',').all(|s| s.trim_matches(' ').is_empty()))
        }) &&
        stock(&["p2p"], "seed_mode", off) &&
        stock(&["p2p", "libp2p"], "enabled", off) &&
        stock(&["rpc"], "unsafe", off)
}

/// Point every stock path-bearing field at the new home, keeping the template's listeners and
/// peers; refuse what a fresh relative home cannot honour. A validator gets the placeholder
/// `unix://run/signer.sock`, which only selects the Unix transport.
pub(crate) fn normalized_comet_config(
    mut table: toml::Table,
) -> Result<Vec<u8>, RecoveryCommandError> {
    if table.get("proxy_app").and_then(toml::Value::as_str).is_none() {
        return Err(RecoveryCommandError::Missing("Comet template proxy_app"));
    }
    if table.contains_key("home") ||
        !table["proxy_app"].as_str().is_some_and(|s| s.starts_with("tcp://"))
    {
        return Err(RecoveryCommandError::Missing("supported Comet template layout"));
    }
    for section in ["rpc", "p2p", "mempool", "consensus", "statesync"] {
        if let Some(value) = table.get_mut(section) {
            let fields = value
                .as_table_mut()
                .ok_or(RecoveryCommandError::Parse("Comet template section"))?;
            if fields.contains_key("home") ||
                ["laddr", "grpc_laddr"].iter().any(|name| {
                    fields.get(*name).is_some_and(|v| {
                        v.as_str().is_none_or(|listeners| {
                            listeners.split(',').any(|address| {
                                address.trim().split_once("://").is_some_and(|(protocol, _)| {
                                    matches!(protocol, "unix" | "unixpacket")
                                })
                            })
                        })
                    })
                })
            {
                return Err(RecoveryCommandError::Missing("supported Comet template layout"));
            }
            if section == "rpc" &&
                ["tls_cert_file", "tls_key_file"]
                    .iter()
                    .any(|name| fields.get(*name).is_some_and(|v| v.as_str() != Some("")))
            {
                return Err(RecoveryCommandError::Missing("fresh Comet TLS configuration"));
            }
            if section == "mempool" {
                fields.insert("wal_dir".into(), toml::Value::String("data/mempool.wal".into()));
            }
            if section == "statesync" {
                if fields.get("enable").is_some_and(|v| v.as_bool() != Some(false)) {
                    return Err(RecoveryCommandError::Missing("state-sync disabled Comet template"));
                }
                fields.insert("temp_dir".into(), toml::Value::String(String::new()));
            }
        }
    }
    let validator = validator_template(&table)?;
    if validator && !stock_validator_settings(&table) {
        return Err(RecoveryCommandError::Missing("stock CometBFT validator settings (START-10-6)"));
    }
    for (name, value) in [
        ("genesis_file", "config/genesis.json"),
        ("db_dir", "data"),
        ("node_key_file", "config/node_key.json"),
        ("priv_validator_key_file", "config/priv_validator_key.json"),
        ("priv_validator_state_file", "data/priv_validator_state.json"),
    ] {
        table.insert(name.into(), toml::Value::String(value.into()));
    }
    if validator {
        table.insert(
            "priv_validator_laddr".into(),
            toml::Value::String("unix://run/signer.sock".into()),
        );
    }
    let p2p = table
        .get_mut("p2p")
        .and_then(toml::Value::as_table_mut)
        .ok_or(RecoveryCommandError::Missing("Comet p2p template"))?;
    p2p.insert("addr_book_file".into(), toml::Value::String("config/addrbook.json".into()));
    if let Some(consensus) = table.get_mut("consensus") {
        let consensus = consensus
            .as_table_mut()
            .ok_or(RecoveryCommandError::Parse("Comet consensus template"))?;
        consensus.insert("wal_file".into(), toml::Value::String("data/cs.wal/wal".into()));
    }
    toml::to_string(&table)
        .map(String::into_bytes)
        .map_err(|_| RecoveryCommandError::Parse("Comet template serialization"))
}

/// Stock transport-key envelope; FilePV metadata is refused.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct TransportKey {
    /// The key; the decoder checks the Ed25519 seed/public-key pair.
    priv_key: tendermint::private_key::PrivateKey,
}

/// Validates stock CometBFT Ed25519 P2P key bytes. A registered FilePV key or another algorithm
/// is never a transport identity (RECOV-8.2-2).
pub fn validate_node_key(bytes: &[u8]) -> Result<(), RecoveryCommandError> {
    if bytes.len() > 16 * 1024 {
        return Err(RecoveryCommandError::Parse("Comet node key size"));
    }
    let shape: serde_json::Value =
        serde_json::from_slice(bytes).map_err(|_| RecoveryCommandError::Parse("Comet node key"))?;
    if shape.get("priv_key").and_then(serde_json::Value::as_object).is_none_or(|fields| {
        fields.len() != 2 || !fields.contains_key("type") || !fields.contains_key("value")
    }) {
        return Err(RecoveryCommandError::Parse("Comet node key"));
    }
    let key: TransportKey =
        serde_json::from_slice(bytes).map_err(|_| RecoveryCommandError::Parse("Comet node key"))?;
    if !matches!(key.priv_key, tendermint::private_key::PrivateKey::Ed25519(_)) {
        return Err(RecoveryCommandError::Parse("Comet node key algorithm"));
    }
    Ok(())
}

#[cfg(test)]
mod effective_config_tests {
    use super::*;
    #[test]
    fn viper_aliases_cannot_shadow_canonical_paths_or_consensus_settings() {
        for extra in [
            "DB_BACKEND='memdb'",
            "DB_DIR='foreign'",
            "'statesync.enable'=true",
            "'consensus.wal_file'='foreign/wal'",
            "'consensus.timeout_propose'='-1s'",
            "[CONSENSUS]\nTIMEOUT_PROPOSE='-1s'",
            "[[test]]\n'foo.bar'=true",
            "statesync.enable='true'",
            "rpc.tls_key_file=1",
        ] {
            let input = format!("proxy_app='tcp://127.0.0.1:26658'\n{extra}\n[p2p]\npex=false");
            assert!(
                parse_comet_template(input.as_bytes()).and_then(normalized_comet_config).is_err(),
                "accepted {extra}"
            );
        }
        let ordinary=b"proxy_app='tcp://127.0.0.1:26658'\ndb_backend='goleveldb'\nconsensus.timeout_propose='3s'\n[mempool]\nkeep-invalid-txs-in-cache=false\n[p2p]\npex=false";
        assert!(parse_comet_template(ordinary).and_then(normalized_comet_config).is_ok());
    }

    #[test]
    fn normalized_config_refuses_non_stock_validator_settings() {
        let template = |signer: &str, settings: &str, p2p: &str| {
            let input = format!(
                "proxy_app='tcp://127.0.0.1:26658'\npriv_validator_laddr='{signer}'\n{settings}\n[p2p]\n{p2p}"
            );
            parse_comet_template(input.as_bytes()).and_then(normalized_comet_config)
        };
        let pinned = "pex=false\nmax_num_inbound_peers=0";
        let normalized = |signer: &str, settings: &str| template(signer, settings, pinned);
        let validator = "tcp://127.0.0.1:26659";
        for settings in [
            "[blocksync]\nadaptive_sync=true",
            "[consensus]\ndouble_sign_check_height=10",
            "[consensus]\nblock_time_tolerance='2m0s'",
            // Stock Comet reads a bare integer as nanoseconds.
            "[consensus]\nblock_time_tolerance=60",
            "[rpc]\nunsafe=true",
        ] {
            assert!(
                matches!(
                    normalized(validator, settings),
                    Err(RecoveryCommandError::Missing(
                        "stock CometBFT validator settings (START-10-6)"
                    ))
                ),
                "accepted {settings}"
            );
        }
        for tolerance in ["1m0s", "60s", "1m"] {
            let stock = format!(
                "[blocksync]\nadaptive_sync=false\n[consensus]\ndouble_sign_check_height=0\nblock_time_tolerance='{tolerance}'"
            );
            assert!(normalized(validator, &stock).is_ok(), "refused {stock}");
        }
        assert!(normalized(validator, "").is_ok(), "refused absent settings");
        // LIMIT-12-2.
        for p2p in [
            "max_num_inbound_peers=0",
            "pex=false",
            "pex=true\nmax_num_inbound_peers=0",
            "pex=false\nmax_num_inbound_peers=40",
            "pex=false\nmax_num_inbound_peers=0\nseeds='aa@seed.example:26656'",
            "pex=false\nmax_num_inbound_peers=0\nseed_mode=true",
            "pex=false\nmax_num_inbound_peers=0\n[p2p.libp2p]\nenabled=true",
        ] {
            assert!(
                matches!(
                    template(validator, "", p2p),
                    Err(RecoveryCommandError::Missing(
                        "stock CometBFT validator settings (START-10-6)"
                    ))
                ),
                "accepted {p2p}"
            );
        }
        let explicit = "pex=false\nmax_num_inbound_peers=0\nseeds=' , '\nseed_mode=false\n\
            unconditional_peer_ids='aa'\n[p2p.libp2p]\nenabled=false";
        assert!(template(validator, "[rpc]\nunsafe=false", explicit).is_ok());
        // Full nodes are not pinned.
        assert!(normalized("", "[blocksync]\nadaptive_sync=true").is_ok());
        assert!(template("", "", "pex=true").is_ok());
    }
}
