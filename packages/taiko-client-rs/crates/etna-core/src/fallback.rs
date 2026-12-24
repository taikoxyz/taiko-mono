//! The DAO fallback key set the Inbox keeps: its keys, hash and ABI encoding, and the Inbox ABI
//! around it. A list is accepted only when its hash equals the one that applies.

use crate::{
    committee::{tag, word},
    key::ConsensusKey,
    params::MAX_SET_MEMBERS,
};
use alloc::vec::Vec;
use alloy_primitives::{B256, b256, keccak256};
use serde::{Deserialize, Serialize};

alloy_sol_types::sol! {
    #![sol(all_derives)]

    /// One compressed secp256k1 key of the Inbox's fallback key list.
    struct FallbackKey {
        /// `0x02` or `0x03`.
        uint8 ckPrefix;
        /// The key's X coordinate, big-endian.
        bytes32 ckX;
    }

    /// The fallback key list the Inbox stores, whose hash slot 255 holds.
    function getFallbackKeys() external view returns (FallbackKey[] keys);

    /// Emitted when the Inbox stores a fallback key list.
    event FallbackKeysUpdated(bytes32 indexed fallbackKeysHash, FallbackKey[] keys);

    /// Emitted when the Inbox stores `minTotalStake` (slot 256).
    event MinTotalStakeUpdated(uint256 value);
}

/// Topic0 of [`FallbackKeysUpdated`].
pub const FALLBACK_KEYS_UPDATED: B256 =
    b256!("ad67b35e197f2041d061711ea23ef099f669424769b341298aaa52161dd9f88c");

/// Domain tag of [`FallbackKeys::hash`].
const FALLBACK_KEYS_TAG: B256 = tag(b"ETNA_FALLBACK_KEYS_V1");

/// 1 to [`MAX_SET_MEMBERS`] keys, strictly ascending by their 33 bytes, so the list and its hash
/// are unique. JSON is the key array, checked on deserialize.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "Vec<ConsensusKey>", into = "Vec<ConsensusKey>")]
pub struct FallbackKeys(Vec<ConsensusKey>);

/// Why a fallback key list was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum FallbackKeysError {
    /// The list holds no key.
    #[error("a fallback key list holds at least one key")]
    Empty,
    /// The list holds more than [`MAX_SET_MEMBERS`] keys; the count.
    #[error("a fallback key list holds at most {MAX_SET_MEMBERS} keys, not {0}")]
    TooMany(usize),
    /// The key at this index is not above the key before it.
    #[error("fallback key {0} is not above the key before it")]
    NotAscending(usize),
    /// The data is not the canonical ABI encoding of a list of valid keys.
    #[error("not the canonical ABI encoding of a fallback key list")]
    Abi,
}

impl FallbackKeys {
    /// The list of `keys`, if valid.
    pub fn new(keys: Vec<ConsensusKey>) -> Result<Self, FallbackKeysError> {
        check_count(keys.len())?;
        if let Some(index) = keys.windows(2).position(|pair| pair[0] >= pair[1]) {
            return Err(FallbackKeysError::NotAscending(index + 1));
        }
        Ok(Self(keys))
    }

    /// Decodes the canonical `abi.encode(keys)` of `getFallbackKeys()` and
    /// `FallbackKeysUpdated`; anything else or an invalid key is [`FallbackKeysError::Abi`].
    pub fn from_abi(data: &[u8]) -> Result<Self, FallbackKeysError> {
        let (head, body) = data.split_at_checked(64).ok_or(FallbackKeysError::Abi)?;
        let (entries, rest) = body.as_chunks::<64>();
        if !rest.is_empty() ||
            head[..32] != word(0x20u64)[..] ||
            head[32..] != word(entries.len())[..]
        {
            return Err(FallbackKeysError::Abi);
        }
        check_count(entries.len())?;
        let keys = entries.iter().map(decode_key).collect::<Result<Vec<_>, _>>()?;
        Self::new(keys)
    }

    /// `abi.encode(keys)`, the inverse of [`FallbackKeys::from_abi`].
    pub fn abi_encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(64 * (1 + self.0.len()));
        out.extend_from_slice(word(0x20u64).as_slice());
        self.encode_array(&mut out);
        out
    }

    /// `fallbackKeysHash = keccak256(abi.encode(bytes32("ETNA_FALLBACK_KEYS_V1"), keys))`.
    pub fn hash(&self) -> B256 {
        keccak256(self.hash_preimage())
    }

    /// The keys, in ascending order.
    pub fn keys(&self) -> &[ConsensusKey] {
        &self.0
    }

    /// The validator set: each key at voting power 1.
    pub fn validator_set(&self) -> Vec<(ConsensusKey, u64)> {
        self.0.iter().map(|key| (*key, 1)).collect()
    }

    /// The preimage of [`FallbackKeys::hash`].
    fn hash_preimage(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(96 + 64 * self.0.len());
        out.extend_from_slice(FALLBACK_KEYS_TAG.as_slice());
        out.extend_from_slice(word(0x40u64).as_slice());
        self.encode_array(&mut out);
        out
    }

    /// Appends the list's ABI array (length, then entries) to `out`.
    fn encode_array(&self, out: &mut Vec<u8>) {
        out.extend_from_slice(word(self.0.len()).as_slice());
        for key in &self.0 {
            out.extend_from_slice(word(key.prefix()).as_slice());
            out.extend_from_slice(key.x().as_slice());
        }
    }
}

/// Refuses a key count outside 1 to [`MAX_SET_MEMBERS`].
fn check_count(count: usize) -> Result<(), FallbackKeysError> {
    match count {
        0 => Err(FallbackKeysError::Empty),
        count if count > MAX_SET_MEMBERS => Err(FallbackKeysError::TooMany(count)),
        _ => Ok(()),
    }
}

/// The key of one ABI entry; the prefix word must fit a `uint8`.
fn decode_key(entry: &[u8; 64]) -> Result<ConsensusKey, FallbackKeysError> {
    if entry[..31].iter().any(|byte| *byte != 0) {
        return Err(FallbackKeysError::Abi);
    }
    ConsensusKey::from_slice(&entry[31..]).map_err(|_| FallbackKeysError::Abi)
}

impl TryFrom<Vec<ConsensusKey>> for FallbackKeys {
    /// The list is empty, too long or not strictly ascending.
    type Error = FallbackKeysError;
    /// [`FallbackKeys::new`].
    fn try_from(keys: Vec<ConsensusKey>) -> Result<Self, Self::Error> {
        Self::new(keys)
    }
}

impl From<FallbackKeys> for Vec<ConsensusKey> {
    /// The keys, in ascending order.
    fn from(keys: FallbackKeys) -> Self {
        keys.0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{
        conformance::{FALLBACK_KEYS, cases},
        vectors,
        vectors::{key_results_at, keys_at},
    };
    use alloy_primitives::{Bytes, FixedBytes, U256, hex};
    use alloy_sol_types::SolValue;

    /// The compressed public key of private key 1.
    const K1: [u8; 33] = hex!("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798");
    /// The compressed public key of private key 2.
    const K2: [u8; 33] = hex!("02c6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5");

    fn key(bytes: &[u8]) -> ConsensusKey {
        ConsensusKey::from_slice(bytes).unwrap()
    }

    fn with_prefix(prefix: u8, bytes: [u8; 33]) -> ConsensusKey {
        let mut bytes = bytes;
        bytes[0] = prefix;
        key(&bytes)
    }

    fn sorted_keys(n: u64) -> Vec<ConsensusKey> {
        let mut keys: Vec<_> = (0..n).map(crate::test_utils::test_key).collect();
        keys.sort();
        keys
    }

    fn word(value: u64) -> [u8; 32] {
        U256::from(value).to_be_bytes()
    }

    fn accepted(name: &str) -> (FallbackKeys, Vec<u8>, B256) {
        let index = (0..vectors::len_at("/fallback_keys/accepted"))
            .find(|index| vectors::str_at(&format!("/fallback_keys/accepted/{index}/name")) == name)
            .unwrap_or_else(|| panic!("no accepted fallback key vector {name}"));
        let path = |field: &str| format!("/fallback_keys/accepted/{index}/{field}");
        let keys = keys_at(&path("keys"));
        let preimage = hex::decode(vectors::str_at(&path("preimage"))).unwrap();
        (FallbackKeys::new(keys).unwrap(), preimage, vectors::b256_at(&path("hash")))
    }

    #[test]
    fn hash_of_one_key() {
        let keys = FallbackKeys::new(vec![key(&K1)]).unwrap();
        let (vector, preimage, hash) = accepted("one_key");
        assert_eq!(keys, vector);
        assert_eq!(keys.hash_preimage().len(), 160);
        assert_eq!(keys.hash_preimage(), preimage);
        assert_eq!(keys.hash(), hash);
    }

    #[test]
    fn hash_of_two_keys() {
        let keys = FallbackKeys::new(vec![key(&K1), key(&K2)]).unwrap();
        let (vector, preimage, hash) = accepted("two_keys");
        assert_eq!(keys, vector);
        assert_eq!(keys.hash_preimage().len(), 224);
        assert_eq!(keys.hash_preimage(), preimage);
        assert_eq!(keys.hash(), hash);
    }

    #[test]
    fn shared_vectors_accept_and_reject_their_lists() {
        assert_eq!(FALLBACK_KEYS_TAG, tag(vectors::str_at("/fallback_keys/tag").as_bytes()));
        for index in 0..vectors::len_at("/fallback_keys/accepted") {
            let path = |field: &str| format!("/fallback_keys/accepted/{index}/{field}");
            let (keys, preimage, hash) = accepted(vectors::str_at(&path("name")));
            assert_eq!(keys.hash_preimage(), preimage, "{}", path("name"));
            assert_eq!(keys.hash(), hash, "{}", path("name"));
            assert_eq!(vectors::b256_at(&path("event/topic0")), FALLBACK_KEYS_UPDATED);
            assert_eq!(vectors::b256_at(&path("event/topic1")), hash);
            let data = hex::decode(vectors::str_at(&path("event/data"))).unwrap();
            assert_eq!(keys.abi_encode(), data, "{}", path("name"));
            assert_eq!(FallbackKeys::from_abi(&data), Ok(keys.clone()));
            let validators: Vec<_> = keys
                .validator_set()
                .into_iter()
                .map(|(key, power)| (format!("{:#x}", key.address()), power.to_string()))
                .collect();
            let expected: Vec<_> = (0..vectors::len_at(&path("validators")))
                .map(|validator| {
                    let field = |name: &str| format!("{}/{validator}/{name}", path("validators"));
                    (
                        vectors::str_at(&field("ck_addr")).to_string(),
                        vectors::str_at(&field("power")).to_string(),
                    )
                })
                .collect();
            assert_eq!(validators, expected, "{}", path("name"));
        }
        for index in 0..vectors::len_at("/fallback_keys/rejected") {
            let path = |field: &str| format!("/fallback_keys/rejected/{index}/{field}");
            let name = vectors::str_at(&path("name"));
            let keys = key_results_at(&path("keys"));
            match vectors::str_at(&path("reason")) {
                "key" => assert!(keys.iter().any(Result::is_err), "{name}"),
                "count" => assert!(
                    matches!(
                        FallbackKeys::new(keys.into_iter().map(Result::unwrap).collect()),
                        Err(FallbackKeysError::Empty | FallbackKeysError::TooMany(_))
                    ),
                    "{name}"
                ),
                "order" => assert!(
                    matches!(
                        FallbackKeys::new(keys.into_iter().map(Result::unwrap).collect()),
                        Err(FallbackKeysError::NotAscending(_))
                    ),
                    "{name}"
                ),
                other => panic!("{name}: no rejection reason named {other}"),
            }
        }
    }

    #[test]
    fn conformance_vectors_accept_and_reject_their_lists() {
        #[derive(Deserialize)]
        struct Case {
            keys: Vec<FixedBytes<33>>,
            expect: Expect,
        }
        #[derive(Deserialize)]
        struct Expect {
            valid: bool,
            reasons: Vec<String>,
            preimage: Option<Bytes>,
        }
        for (id, Case { keys, expect }) in cases::<Case>(FALLBACK_KEYS, "vectors") {
            let entries: Vec<_> = keys
                .iter()
                .map(|key| FallbackKey { ckPrefix: key[0], ckX: B256::from_slice(&key[1..]) })
                .collect();
            let data = entries.abi_encode();
            // `from_abi` reports an invalid key as `Abi`.
            let parsed = keys
                .iter()
                .map(|key| ConsensusKey::from_slice(key.as_slice()))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| FallbackKeysError::Abi);
            for list in [parsed.and_then(FallbackKeys::new), FallbackKeys::from_abi(&data)] {
                assert_eq!(list.is_ok(), expect.valid, "{id}: {list:?}");
                let list = match list {
                    Ok(list) => list,
                    Err(error) => {
                        let reason = match error {
                            FallbackKeysError::Empty => "empty",
                            FallbackKeysError::TooMany(_) => "too-many",
                            FallbackKeysError::NotAscending(_) => "not-ascending",
                            FallbackKeysError::Abi => "invalid-key",
                        };
                        assert!(expect.reasons.iter().any(|r| r == reason), "{id}: {error}");
                        continue;
                    }
                };
                let preimage = Bytes::from(list.hash_preimage());
                assert_eq!(Some(&preimage), expect.preimage.as_ref(), "{id}");
                assert_eq!(list.hash(), keccak256(&preimage), "{id}");
                assert_eq!(list.abi_encode(), data, "{id}");
            }
        }
    }

    #[test]
    fn order_is_the_33_byte_value() {
        // A prefix 0x02 key with the larger X precedes a prefix 0x03 key with the smaller X.
        let larger_x_even = key(&K2);
        let smaller_x_odd = with_prefix(3, K1);
        let keys = FallbackKeys::new(vec![larger_x_even, smaller_x_odd]).unwrap();
        assert_eq!(keys.keys(), [larger_x_even, smaller_x_odd]);
        assert_eq!(
            FallbackKeys::new(vec![smaller_x_odd, larger_x_even]),
            Err(FallbackKeysError::NotAscending(1))
        );
        assert_eq!(
            FallbackKeys::new(vec![key(&K2), key(&K1)]),
            Err(FallbackKeysError::NotAscending(1))
        );
        assert_eq!(
            FallbackKeys::new(vec![key(&K1), key(&K1)]),
            Err(FallbackKeysError::NotAscending(1))
        );
        let mut keys = sorted_keys(4);
        keys.swap(2, 3);
        assert_eq!(FallbackKeys::new(keys), Err(FallbackKeysError::NotAscending(3)));
    }

    #[test]
    fn size_bounds() {
        assert_eq!(FallbackKeys::new(vec![]), Err(FallbackKeysError::Empty));
        assert_eq!(FallbackKeys::new(sorted_keys(129)), Err(FallbackKeysError::TooMany(129)));
        let full = FallbackKeys::new(sorted_keys(128)).unwrap();
        assert_eq!(full.keys().len(), crate::params::MAX_SET_MEMBERS);
        assert_eq!(full.hash_preimage().len(), 8_288);
    }

    #[test]
    fn abi_round_trip_and_canonical_only() {
        let x = &K1[1..];
        let one = [&word(0x20)[..], &word(1), &word(2), x].concat();
        let decoded = FallbackKeys::from_abi(&one).unwrap();
        assert_eq!(decoded.keys(), [key(&K1)]);
        assert_eq!(decoded.abi_encode(), one);
        for keys in [vec![key(&K1), key(&K2)], sorted_keys(128)] {
            let keys = FallbackKeys::new(keys).unwrap();
            assert_eq!(FallbackKeys::from_abi(&keys.abi_encode()), Ok(keys));
        }

        let prefix_word = |prefix: u64| [&word(0x20)[..], &word(1), &word(prefix), x].concat();
        let malformed = [
            [&one[..], &word(0)].concat(),
            [&word(0x40)[..], &word(1), &word(2), x].concat(),
            prefix_word(4),
            prefix_word(0x102),
            [&word(0x20)[..], &word(2), &word(2), x].concat(),
            [&word(0x20)[..], &word(1), &word(2)].concat(),
            Vec::new(),
        ];
        for data in malformed {
            assert_eq!(
                FallbackKeys::from_abi(&data),
                Err(FallbackKeysError::Abi),
                "{}",
                hex::encode(&data)
            );
        }
        assert_eq!(
            FallbackKeys::from_abi(&[&word(0x20)[..], &word(0)].concat()),
            Err(FallbackKeysError::Empty)
        );
        let descending = [&word(0x20)[..], &word(2), &word(2), &K2[1..], &word(2), x].concat();
        assert_eq!(FallbackKeys::from_abi(&descending), Err(FallbackKeysError::NotAscending(1)));
    }

    #[test]
    fn validator_set_is_power_one() {
        let keys = FallbackKeys::new(vec![key(&K1), key(&K2)]).unwrap();
        assert_eq!(keys.validator_set(), [(key(&K1), 1), (key(&K2), 1)]);
    }

    #[test]
    fn json_is_an_array_of_keys_validated_on_deserialize() {
        let keys = FallbackKeys::new(vec![key(&K1), key(&K2)]).unwrap();
        let json = serde_json::to_value(&keys).unwrap();
        assert_eq!(
            json,
            serde_json::json!([format!("0x{}", hex::encode(K1)), format!("0x{}", hex::encode(K2))])
        );
        assert_eq!(serde_json::from_value::<FallbackKeys>(json).unwrap(), keys);
        for refused in [
            serde_json::json!([]),
            serde_json::json!([format!("0x{}", hex::encode(K2)), format!("0x{}", hex::encode(K1))]),
        ] {
            assert!(serde_json::from_value::<FallbackKeys>(refused).is_err());
        }
    }
}
