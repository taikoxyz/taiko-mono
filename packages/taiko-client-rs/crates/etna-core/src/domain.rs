//! The CometBFT chain id that binds signatures to a deployment and generation.

use alloc::{format, string::String};
use alloy_primitives::{Address, B256, U256, keccak256};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde::{Deserialize, Serialize};

/// A deployment and generation; chain ids are never narrowed.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeploymentDomain {
    /// L1 chain id.
    pub l1_chain_id: U256,
    /// L2 chain id.
    pub l2_chain_id: U256,
    /// Inbox proxy, not its implementation.
    pub inbox: Address,
    /// Recovery generation; must fit `uint48`.
    pub generation: u64,
}

/// A deployment the signing domain cannot encode.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum DomainError {
    /// The generation exceeds `uint48`.
    #[error("generation {0} exceeds uint48")]
    Generation(u64),
}

/// The 48-byte `etna-` chain id of `domain`.
pub fn chain_id(domain: &DeploymentDomain) -> Result<String, DomainError> {
    chain_domain(domain).map(chain_id_text)
}

/// The hash that commits to every field of `domain`.
fn chain_domain(domain: &DeploymentDomain) -> Result<B256, DomainError> {
    if domain.generation > crate::params::UINT48_MAX {
        return Err(DomainError::Generation(domain.generation));
    }
    let mut tag = [0u8; 32];
    tag[..20].copy_from_slice(b"ETNA_COMET_DOMAIN_V1");
    Ok(keccak256(
        [
            B256::from(tag),
            B256::from(domain.l1_chain_id),
            B256::from(domain.l2_chain_id),
            B256::from(U256::from_be_slice(domain.inbox.as_slice())),
            B256::from(U256::from(domain.generation)),
        ]
        .concat(),
    ))
}

/// The chain id text of a [`chain_domain`].
fn chain_id_text(chain_domain: B256) -> String {
    format!("etna-{}", URL_SAFE_NO_PAD.encode(chain_domain))
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloy_primitives::address;

    fn domain() -> DeploymentDomain {
        DeploymentDomain {
            l1_chain_id: U256::from(1),
            l2_chain_id: U256::from(167001),
            inbox: address!("1111111111111111111111111111111111111111"),
            generation: 0,
        }
    }

    #[test]
    fn domain_binds_every_full_width_identifier() {
        let base = domain();
        let original = chain_id(&base).expect("valid domain");
        assert_eq!(original.len(), 48);
        for altered in [
            DeploymentDomain { l1_chain_id: base.l1_chain_id + (U256::from(1) << 200), ..base },
            DeploymentDomain { l2_chain_id: base.l2_chain_id + (U256::from(1) << 200), ..base },
            DeploymentDomain { inbox: Address::repeat_byte(0x22), ..base },
            DeploymentDomain { generation: 1, ..base },
        ] {
            assert_ne!(chain_id(&altered).unwrap(), original);
        }
    }

    #[test]
    fn domain_accepts_uint48_max_and_rejects_overflow() {
        assert!(chain_id(&DeploymentDomain { generation: (1 << 48) - 1, ..domain() }).is_ok());
        assert!(matches!(
            chain_id(&DeploymentDomain { generation: 1 << 48, ..domain() }),
            Err(DomainError::Generation(_))
        ));
    }
}

#[cfg(test)]
mod protocol_vectors {
    use super::*;
    #[test]
    fn schema4_deployment_domains() {
        for case in crate::test_utils::vectors::at("/chain_domains").as_array().unwrap() {
            let domain = DeploymentDomain {
                l1_chain_id: case["l1_chain_id"].as_str().unwrap().parse().unwrap(),
                l2_chain_id: case["l2_chain_id"].as_str().unwrap().parse().unwrap(),
                inbox: case["inbox"].as_str().unwrap().parse().unwrap(),
                generation: case["generation"].as_str().unwrap().parse().unwrap(),
            };
            assert_eq!(chain_id(&domain).unwrap(), case["chain_id"].as_str().unwrap());
        }
    }
}

#[cfg(test)]
mod conformance {
    use super::*;
    use crate::test_utils::conformance::{CHAIN_ID, cases};
    use alloy_primitives::Bytes;

    #[test]
    fn domains_hash_their_preimage() {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Case {
            l1_chain_id: U256,
            l2_chain_id: U256,
            inbox: Address,
            generation: u64,
            expect: Expect,
        }
        #[derive(Deserialize)]
        struct Expect {
            preimage: Bytes,
        }
        for (id, case) in cases::<Case>(CHAIN_ID, "domains") {
            let domain = DeploymentDomain {
                l1_chain_id: case.l1_chain_id,
                l2_chain_id: case.l2_chain_id,
                inbox: case.inbox,
                generation: case.generation,
            };
            let hash = keccak256(&case.expect.preimage);
            assert_eq!(chain_domain(&domain), Ok(hash), "{id}");
            assert_eq!(chain_id(&domain), Ok(chain_id_text(hash)), "{id}");
        }
    }

    #[test]
    fn chain_domains_encode_as_their_chain_id() {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Case {
            chain_domain: B256,
            expect: Expect,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Expect {
            chain_id: String,
        }
        for (id, case) in cases::<Case>(CHAIN_ID, "chainIds") {
            assert_eq!(chain_id_text(case.chain_domain), case.expect.chain_id, "{id}");
        }
    }
}
