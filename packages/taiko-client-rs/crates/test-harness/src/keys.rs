//! Native consensus keys and separate deterministic Ed25519 transport identities.

use abci::key::ConsensusKey;
use alloy_primitives::{B256, hex};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use ed25519_dalek::SigningKey;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

/// Seed label of the CometBFT node (P2P) keys.
const NODE_LABEL: &str = "abci-devnet-node";

/// Seed label of the harness full node's CometBFT node (P2P) key.
const FULL_NODE_LABEL: &str = "abci-devnet-full-node";

/// A disposable secp256k1eth consensus key.
#[derive(Clone, Debug)]
pub struct ValidatorKey {
    signing: k256::ecdsa::SigningKey,
}

impl ValidatorKey {
    /// A disposable validator from an explicitly supplied test seed.
    pub fn from_seed(seed: [u8; 32]) -> Self {
        Self {
            signing: k256::ecdsa::SigningKey::from_bytes((&seed).into())
                .expect("valid test scalar"),
        }
    }

    /// Loads a disposable key file written by the bootstrap CLI.
    pub fn from_file(path: &std::path::Path) -> anyhow::Result<Self> {
        let value: Value = serde_json::from_slice(&std::fs::read(path)?)?;
        let seed = STANDARD.decode(
            value["priv_key"]["value"]
                .as_str()
                .ok_or_else(|| anyhow::anyhow!("missing test private key"))?,
        )?;
        Ok(Self::from_seed(seed.try_into().map_err(|_| anyhow::anyhow!("native scalar width"))?))
    }

    /// The 65-byte recoverable signature `R ‖ S ‖ V` of `digest`.
    pub fn sign_digest(&self, digest: B256) -> Vec<u8> {
        let (signature, recovery) = self
            .signing
            .sign_prehash_recoverable(digest.as_slice())
            .expect("native test signature");
        let mut result = signature.to_bytes().to_vec();
        result.push(recovery.to_byte());
        result
    }

    /// The validated 33-byte native consensus public key.
    pub fn pubkey(&self) -> ConsensusKey {
        ConsensusKey::from_slice(self.signing.verifying_key().to_encoded_point(true).as_bytes())
            .expect("valid test key")
    }

    /// The CometBFT validator address: upper-case hex of its Ethereum address.
    pub fn address(&self) -> String {
        abci::genesis::validator_address(self.pubkey())
    }
}

/// A separate deterministic Ed25519 P2P transport identity.
#[derive(Clone, Debug)]
pub struct NodeKey {
    signing: SigningKey,
}
impl NodeKey {
    /// The key whose seed is `sha256(label ‖ be64(index))`.
    pub fn derive(label: &str, index: u64) -> Self {
        let mut hasher = Sha256::new();
        hasher.update(label.as_bytes());
        hasher.update(index.to_be_bytes());
        Self { signing: SigningKey::from_bytes(&hasher.finalize().into()) }
    }
    pub fn pubkey(&self) -> B256 {
        self.signing.verifying_key().to_bytes().into()
    }
    /// Lowercase stock Ed25519 node ID.
    pub fn node_id(&self) -> String {
        hex::encode(&Sha256::digest(self.pubkey())[..20])
    }
    /// `config/node_key.json`.
    pub fn node_key_json(&self) -> Value {
        json!({"priv_key":{"type":"tendermint/PrivKeyEd25519", "value":STANDARD.encode(self.signing.to_keypair_bytes())}})
    }
}

/// The first `n` CometBFT node (P2P) keys.
pub fn node_keys(n: usize) -> Vec<NodeKey> {
    (0..n as u64).map(|i| NodeKey::derive(NODE_LABEL, i)).collect()
}

/// The P2P key of a test's full node, which every validator accepts inbound. Run one per chain
/// at a time.
pub fn full_node_key() -> NodeKey {
    NodeKey::derive(FULL_NODE_LABEL, 0)
}
