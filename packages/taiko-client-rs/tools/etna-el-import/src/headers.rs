//! Validate the header context an import installs before touching stores.

use std::io::{BufRead, Read, Write};

use alloy_consensus::Header;
use alloy_primitives::B256;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use crate::ImportError;

/// The largest unsettled block limit, 262,144, plus the inherited finalized checkpoint just below
/// the range.
const MAX_HEADERS: u64 = 262_145;
/// One manifest line's capacity; a canonical header's JSON line is under 2 KiB.
const LINE_LIMIT: u64 = 16 * 1024;
/// The only supported manifest schema.
const SCHEMA: u32 = 2;
/// Exclusive upper bound for a landed protocol height.
const HEIGHT_LIMIT: u64 = 1 << 48;

/// Trusted expectations from the caller's own-finalized-L1 verifier, never from a publisher.
#[derive(Clone, Debug)]
pub struct ElTrust {
    /// L2 chain ID.
    pub chain_id: u64,
    /// Original EL genesis hash, not a recovery generation's start.
    pub genesis_hash: B256,
    /// Landed terminal EL hash.
    pub terminal_hash: B256,
    /// State root of the terminal EL header.
    pub state_root: B256,
}

/// The helper's header input, built from the verified app-import context.
///
/// The caller chooses the coverage floor and checks the receipt before publishing. On disk it
/// is JSON Lines: a head with every field but the headers, then one header per line.
#[derive(Clone, Debug)]
pub struct HeaderManifest {
    /// Input schema; only `SCHEMA` is accepted.
    pub schema: u32,
    /// L2 chain ID, also checked against the runtime chainspec.
    pub chain_id: u64,
    /// Checkpoint proven by the inherited anchor; the next block may advance it.
    pub finalized_height: u64,
    /// Hash at `finalized_height`; never replaced with the terminal hash or zero.
    pub finalized_hash: B256,
    /// Contiguous ascending context ending at the terminal header.
    pub headers: Vec<Header>,
}

/// The manifest's first line: every [`HeaderManifest`] field but the headers.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct ManifestHead {
    /// [`HeaderManifest::schema`].
    schema: u32,
    /// [`HeaderManifest::chain_id`].
    chain_id: u64,
    /// [`HeaderManifest::finalized_height`].
    finalized_height: u64,
    /// [`HeaderManifest::finalized_hash`].
    finalized_hash: B256,
}

/// Decode the next line, `None` at the end; an overlong or unterminated line is refused.
fn next_line<T: DeserializeOwned>(
    reader: &mut impl BufRead,
    line: &mut Vec<u8>,
) -> Result<Option<T>, ImportError> {
    line.clear();
    let n = reader.take(LINE_LIMIT + 1).read_until(b'\n', line)?;
    if n == 0 {
        return Ok(None);
    }
    if n as u64 > LINE_LIMIT || line.last() != Some(&b'\n') {
        return Err(ImportError::Invalid("overlong or incomplete header manifest line"));
    }
    serde_json::from_slice(line)
        .map(Some)
        .map_err(|_| ImportError::Invalid("invalid header manifest line"))
}

/// A manifest checked against [`ElTrust`]; only [`HeaderManifest::verify`] builds one.
pub struct VerifiedHeaders<'a> {
    /// The verified manifest.
    manifest: &'a HeaderManifest,
    /// Original EL genesis hash, kept separately when outside the range.
    genesis_hash: B256,
}

impl HeaderManifest {
    /// Stream a manifest one bounded line at a time; unverified until
    /// [`HeaderManifest::verify`].
    pub fn read(mut reader: impl BufRead) -> Result<Self, ImportError> {
        let mut line = Vec::new();
        let head: ManifestHead = next_line(&mut reader, &mut line)?
            .ok_or(ImportError::Invalid("empty header manifest"))?;
        if head.schema != SCHEMA {
            return Err(ImportError::Invalid("unsupported header manifest schema"));
        }
        let mut headers = Vec::new();
        while !reader.fill_buf()?.is_empty() {
            if headers.len() as u64 == MAX_HEADERS {
                return Err(ImportError::Invalid("header manifest holds more than 262,145 headers"));
            }
            headers.extend(next_line::<Header>(&mut reader, &mut line)?);
        }
        Ok(Self {
            schema: head.schema,
            chain_id: head.chain_id,
            finalized_height: head.finalized_height,
            finalized_hash: head.finalized_hash,
            headers,
        })
    }

    /// Write the manifest in the form [`HeaderManifest::read`] streams.
    pub fn write(&self, writer: impl Write) -> Result<(), ImportError> {
        let mut writer = std::io::BufWriter::new(writer);
        let head = ManifestHead {
            schema: self.schema,
            chain_id: self.chain_id,
            finalized_height: self.finalized_height,
            finalized_hash: self.finalized_hash,
        };
        serde_json::to_writer(&mut writer, &head)?;
        writer.write_all(b"\n")?;
        for header in &self.headers {
            serde_json::to_writer(&mut writer, header)?;
            writer.write_all(b"\n")?;
        }
        writer.flush()?;
        Ok(())
    }

    /// Check the links back from the trusted terminal and the finalized identity.
    ///
    /// Coverage is the caller's `header_floor`; any longer linked range is accepted.
    pub fn verify(&self, trust: &ElTrust) -> Result<VerifiedHeaders<'_>, ImportError> {
        if self.schema != SCHEMA ||
            self.chain_id != trust.chain_id ||
            self.headers.is_empty() ||
            self.headers.len() as u64 > MAX_HEADERS
        {
            return Err(ImportError::Invalid("unsupported header manifest or limits"));
        }
        let terminal = self.headers.last().expect("nonempty range checked");
        if terminal.number >= HEIGHT_LIMIT ||
            terminal.hash_slow() != trust.terminal_hash ||
            terminal.state_root != trust.state_root
        {
            return Err(ImportError::Invalid("terminal header differs from authenticated context"));
        }
        for pair in self.headers.windows(2) {
            if pair[0].number.checked_add(1) != Some(pair[1].number) ||
                pair[1].parent_hash != pair[0].hash_slow()
            {
                return Err(ImportError::Invalid("canonical header hash/number links differ"));
            }
        }
        let first = self.headers[0].number;
        // At the unsettled limit the range starts just above the checkpoint, which the first
        // header's parent hash commits.
        let actual_finalized = if self.finalized_height.checked_add(1) == Some(first) {
            self.headers[0].parent_hash
        } else {
            let index = self
                .finalized_height
                .checked_sub(first)
                .filter(|index| *index < self.headers.len() as u64)
                .ok_or(ImportError::Invalid(
                    "finalized checkpoint lies outside the imported header range",
                ))?;
            self.headers[index as usize].hash_slow()
        };
        if actual_finalized != self.finalized_hash ||
            (self.finalized_height == 0 && self.finalized_hash != trust.genesis_hash)
        {
            return Err(ImportError::Invalid("finalized checkpoint hash differs from its header"));
        }
        if first == 0 && self.headers[0].hash_slow() != trust.genesis_hash {
            return Err(ImportError::Invalid("imported original genesis hash differs"));
        }
        Ok(VerifiedHeaders { manifest: self, genesis_hash: trust.genesis_hash })
    }
}

impl VerifiedHeaders<'_> {
    /// The header range to install.
    pub fn headers(&self) -> &[Header] {
        &self.manifest.headers
    }

    /// The terminal header.
    pub fn terminal(&self) -> &Header {
        self.manifest.headers.last().expect("verified range is nonempty")
    }

    /// The inherited finalized checkpoint and its hash.
    pub fn finalized(&self) -> (u64, B256) {
        (self.manifest.finalized_height, self.manifest.finalized_hash)
    }

    /// Original EL genesis hash, not the recovery generation's start.
    pub fn genesis_hash(&self) -> B256 {
        self.genesis_hash
    }
}
