//! Reproducible alloc-only Etna genesis and an isolated EL for real L1 fixtures.
use std::{fs, time::Duration};

use crate::{
    boot::{POLL, RPC_TIMEOUT, el_ready, jwt_path, run_el},
    docker::{DockerEnv, docker},
    wait_until,
};
use alloy::consensus::Header;
use alloy_eips::eip7685::EMPTY_REQUESTS_HASH;
use alloy_genesis::{Genesis, GenesisAccount};
use alloy_primitives::{Address, B256, U256, address, keccak256};
use alloy_provider::{Provider, RootProvider};
use alloy_trie::{
    EMPTY_ROOT_HASH, TrieAccount,
    root::{state_root_unhashed, storage_root_unhashed},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use tempfile::TempDir;
use url::Url;

/// Canonical EIP-4788 roots predeploy.
pub const ROOTS: Address = address!("000f3df6d732807ef1319fb7b8bb8522d0beac02");
/// Canonical EIP-2935 historical block-hash predeploy.
pub const HISTORY: Address = address!("0000f90827f1c53a10cb7a02335b175320002935");
const BASE: &str = include_str!("../contracts/devnet-genesis.json");
const SYSTEMS: &str = include_str!("../contracts/system-runtimes.json");

/// The Etna devnet genesis with system predeploys and its independently computed block zero.
#[derive(Debug, Clone)]
pub struct EtnaGenesis {
    /// Deterministic custom-chain JSON, without `stateRoot`.
    pub json: String,
    /// Block zero's header hash.
    pub hash: B256,
}

impl EtnaGenesis {
    /// Builds the genesis with the pinned system predeploys.
    pub fn build() -> Result<Self> {
        let mut base: Value = serde_json::from_str(BASE)?;
        let mut alloc = serde_json::Map::new();
        for (key, value) in base["alloc"].as_object().context("genesis alloc")? {
            let address: Address = key.parse()?;
            ensure!(
                alloc.insert(format!("{address:#x}"), value.clone()).is_none(),
                "duplicate alloc address"
            );
        }
        let systems: serde_json::Map<String, Value> = serde_json::from_str(SYSTEMS)?;
        for (address, code) in systems {
            alloc.insert(address, json!({"balance":"0x0", "nonce":"0x1", "code":code}));
        }
        base["alloc"] = Value::Object(alloc);
        base.as_object_mut().context("genesis object")?.remove("stateRoot");
        let json = serde_json::to_string_pretty(&base)? + "\n";
        let genesis: Genesis = serde_json::from_str(&json)?;
        let state_root = state_root_unhashed(
            genesis.alloc.iter().map(|(address, account)| (*address, trie_account(account))),
        );
        // Osaka at genesis; do not add Ethereum fork fields to the source JSON.
        let header = Header {
            number: genesis.number.unwrap_or_default(),
            parent_hash: genesis.parent_hash.unwrap_or_default(),
            gas_limit: genesis.gas_limit,
            difficulty: genesis.difficulty,
            nonce: genesis.nonce.into(),
            extra_data: genesis.extra_data,
            state_root,
            timestamp: genesis.timestamp,
            mix_hash: genesis.mix_hash,
            beneficiary: genesis.coinbase,
            base_fee_per_gas: genesis.base_fee_per_gas.map(|v| v as u64),
            withdrawals_root: Some(EMPTY_ROOT_HASH),
            parent_beacon_block_root: Some(B256::ZERO),
            blob_gas_used: Some(0),
            excess_blob_gas: Some(0),
            requests_hash: Some(EMPTY_REQUESTS_HASH),
            ..Default::default()
        };
        Ok(Self { json, hash: header.hash_slow() })
    }
}

/// The state-trie account of a genesis alloc entry.
fn trie_account(account: &GenesisAccount) -> TrieAccount {
    TrieAccount {
        nonce: account.nonce.unwrap_or_default(),
        balance: account.balance,
        code_hash: keccak256(account.code.as_ref().map_or(&[][..], |code| code.as_ref())),
        storage_root: storage_root_unhashed(storage_words(account)),
    }
}

/// The nonzero storage words of a genesis alloc entry.
fn storage_words(account: &GenesisAccount) -> impl Iterator<Item = (B256, U256)> + '_ {
    account.storage.iter().flatten().filter_map(|(key, value)| {
        (!value.is_zero()).then_some((*key, U256::from_be_bytes(value.0)))
    })
}

/// A fresh custom-genesis EL.
#[derive(Debug)]
pub struct StandaloneReth {
    /// Public JSON-RPC provider.
    pub provider: RootProvider,
    /// Loopback public RPC endpoint.
    pub http: Url,
    /// Loopback JWT-authenticated Engine endpoint.
    pub auth: Url,
    /// The verified genesis.
    pub genesis: EtnaGenesis,
    docker: DockerEnv,
    _tmp: TempDir,
}
impl StandaloneReth {
    /// The EL container's name.
    pub fn docker_container(&self) -> &str {
        self._tmp.path().file_name().unwrap().to_str().unwrap()
    }

    /// Starts a fresh EL. Its host ports are explicit, so they survive a container restart.
    pub async fn start() -> Result<Self> {
        let genesis = EtnaGenesis::build()?;
        let tmp = tempfile::Builder::new().prefix("etna-el-").tempdir()?;
        let name = tmp.path().file_name().unwrap().to_string_lossy().to_string();
        let path = tmp.path().join("genesis.json");
        fs::write(&path, &genesis.json)?;
        let mut docker = DockerEnv::create(format!("{name}-net")).await?;
        let node = run_el(&mut docker, &name, &path).await?;
        let provider = el_ready(&name, &node, &genesis).await?;
        Ok(Self { provider, http: node.http, auth: node.auth, genesis, docker, _tmp: tmp })
    }
    pub fn engine(&self) -> Result<abci::RpcEngine> {
        Ok(abci::RpcEngine::new(
            self.http.clone(),
            self.auth.clone(),
            &jwt_path()?,
            Duration::from_secs(30),
        )?)
    }
    /// Makes this EL a devp2p peer of `other`, in the other's private network.
    pub async fn connect_to(&self, other: &Self) -> Result<()> {
        let (network, name) = (other.docker.network(), other.docker_container());
        docker(&["network", "connect", network, self.docker_container()])?;
        let format = format!("{{{{(index .NetworkSettings.Networks \"{network}\").IPAddress}}}}");
        let ip = docker(&["inspect", "-f", &format, name])?;
        let info: serde_json::Value =
            other.provider.raw_request("admin_nodeInfo".into(), ()).await?;
        let id = info["enode"].as_str().and_then(|enode| enode.split('@').next());
        let enode = format!("{}@{}:30303", id.context("the EL's enode")?, ip.trim());
        let added: bool = self.provider.raw_request("admin_addPeer".into(), (enode,)).await?;
        anyhow::ensure!(added, "the EL refused its peer");
        Ok(())
    }
    /// Restarts the EL container, keeping its database and ports.
    pub async fn restart(&self) -> Result<()> {
        let name = self._tmp.path().file_name().unwrap().to_string_lossy();
        docker(&["restart", &name])?;
        wait_until("restarted custom genesis EL", RPC_TIMEOUT, POLL, || async {
            Ok(Some(self.provider.get_chain_id().await?))
        })
        .await?;
        Ok(())
    }
    /// Removes the container and its network.
    pub async fn stop(self) -> Result<()> {
        self.docker.cleanup()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use abci::{ChainParams, ChainParamsExt};
    use alloy_primitives::Bytes;
    #[test]
    fn genesis_preserves_the_source_fields() {
        let original: Value = serde_json::from_str(BASE).unwrap();
        let genesis = EtnaGenesis::build().unwrap();
        let mut actual: Value = serde_json::from_str(&genesis.json).unwrap();
        for (key, account) in original["alloc"].as_object().unwrap() {
            let address: Address = key.parse().unwrap();
            if ![ROOTS, HISTORY].contains(&address) {
                assert_eq!(actual["alloc"][format!("{address:#x}")], *account);
            }
        }
        assert!(original.get("stateRoot").is_none(), "the source carries a stale root");
        assert!(actual.get("stateRoot").is_none(), "alloc changes invalidate the source root");
        actual["alloc"] = original["alloc"].clone();
        assert_eq!(actual, original);
    }
    #[test]
    fn committed_genesis_inputs_match_provenance() {
        use sha2::{Digest, Sha256};
        let manifest: Value =
            serde_json::from_str(include_str!("../contracts/genesis.manifest.json")).unwrap();
        for (name, data) in [("devnet-genesis.json", BASE), ("system-runtimes.json", SYSTEMS)] {
            assert_eq!(manifest["artifacts"][name], format!("{:x}", Sha256::digest(data)));
        }
        let fixture_manifest: Value =
            serde_json::from_str(include_str!("../contracts/FeeRoutingFixture.manifest.json"))
                .unwrap();
        for (field, bytes) in [
            ("source", include_bytes!("../contracts/FeeRoutingFixture.sol").as_slice()),
            ("artifact", include_bytes!("../contracts/FeeRoutingFixture.json").as_slice()),
        ] {
            assert_eq!(fixture_manifest[field]["sha256"], format!("{:x}", Sha256::digest(bytes)));
        }
        assert_eq!(fixture_manifest["compiler"]["version"], "0.8.30+commit.73712a01");
        assert_eq!(fixture_manifest["settings"]["evmVersion"], "osaka");
        let systems: Value = serde_json::from_str(SYSTEMS).unwrap();
        for (address, hash) in [
            (ROOTS, "cb7bd3e115730f7d57c15cd892880ed517ff4421bf43dfc7591198868fffe31d"),
            (HISTORY, "41cd74981e0201f79ebca054c4e8102a7e6faa28ce015d0048ab2250c1222c67"),
        ] {
            let code: Bytes = systems[format!("{address:#x}")].as_str().unwrap().parse().unwrap();
            assert_eq!(format!("{:x}", Sha256::digest(code)), hash);
        }
    }

    #[test]
    fn devnet_genesis_has_the_etna_predeploys_and_the_premint() {
        use alethia_reth_primitives::addresses::etna_staking_address;
        use alloy_primitives::b256;

        const IMPLEMENTATION_SLOT: B256 =
            b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");
        let staking = address!("1670010000000000000000000000000000010003");
        let token = address!("1670010000000000000000000000000000000007");
        assert_eq!(ChainParams::builtin(167001).unwrap().staking, staking);
        assert_eq!(etna_staking_address(167001), Some(staking));

        let genesis: Genesis = serde_json::from_str(&EtnaGenesis::build().unwrap().json).unwrap();
        for (address, implementation) in [
            (staking, address!("0167001000000000000000000000000000010003")),
            (token, address!("0167001000000000000000000000000000000007")),
            (
                abci::l2_signal_service_address(167001),
                address!("0167001000000000000000000000000000000005"),
            ),
        ] {
            let account = genesis.alloc.get(&address).expect("predeployed proxy");
            let slot = account.storage.as_ref().unwrap()[&IMPLEMENTATION_SLOT];
            assert_eq!(slot, implementation.into_word(), "{address} points elsewhere");
        }

        let storage = genesis.alloc[&token].storage.as_ref().unwrap();
        let word =
            |slot: B256| U256::from_be_bytes(storage.get(&slot).copied().unwrap_or_default().0);
        let premint = U256::from(3_000_000u64) * U256::from(10u64).pow(U256::from(18));
        let stakers = [0, 1, 2, 3].map(|i| crate::staker(i).address());
        for staker in stakers {
            // `_balances`, slot 301.
            let balance = keccak256([staker.into_word().0, B256::from(U256::from(301)).0].concat());
            assert_eq!(word(balance), premint, "{staker}");
            assert!(!genesis.alloc[&staker].balance.is_zero(), "{staker} holds no ETH");
        }
        // `_totalSupply`, slot 303.
        assert_eq!(word(B256::from(U256::from(303))), premint * U256::from(stakers.len()));
    }
}
