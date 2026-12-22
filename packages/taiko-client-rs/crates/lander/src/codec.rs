//! The V6 execution-only DA payload, `0x06 || zlib(rlp([ExecutionBlock, ...]))`. Anchor witnesses,
//! Comet headers and certificates are not published.

use std::io::Write;

use alloy_rlp::Header;
use flate2::{Compression, write::ZlibEncoder};

/// Version prefix of `0x06 || zlib(rlp([ExecutionBlock, ...]))`.
pub const VERSION: u8 = 6;

/// Protocol ceiling on the payload's decompressed RLP list.
pub const MAX_DECOMPRESSED_BYTES: usize = 64 * 1024 * 1024;

/// Length of the RLP list over `items_len` bytes of concatenated items.
pub(crate) fn list_len(items_len: usize) -> usize {
    Header { list: true, payload_length: items_len }.length_with_payload()
}

/// The V6 payload of the concatenated `ExecutionBlock` RLP `items`, at zlib's default level.
pub(crate) fn compress(items: &[u8]) -> Vec<u8> {
    let mut header = Vec::new();
    Header { list: true, payload_length: items.len() }.encode(&mut header);
    let mut encoder = ZlibEncoder::new(vec![VERSION], Compression::default());
    encoder.write_all(&header).expect("compressing into a Vec cannot fail");
    encoder.write_all(items).expect("compressing into a Vec cannot fail");
    encoder.finish().expect("compressing into a Vec cannot fail")
}

/// An upper bound on [`compress`]'s output for a `list_len`-byte list: the version byte plus
/// zlib's worst case `n + n/4096 + n/16384 + n/2^25 + 13`. A list whose bound fits needs no
/// trial compression.
pub(crate) const fn payload_bound(list_len: usize) -> usize {
    list_len + list_len / 256 + 64
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::{chain::block, payload::published};

    #[test]
    fn canonical_wire_is_nested_execution_rlp() {
        let first = block(1, Default::default(), 10);
        let blocks = vec![first.clone(), block(2, first.header.hash_slow(), 11)];
        let items = blocks.iter().flat_map(alloy_rlp::encode).collect::<Vec<_>>();
        let list = alloy_rlp::encode(&blocks);
        assert_eq!(list_len(items.len()), list.len());
        let mut encoder = ZlibEncoder::new(vec![6], Compression::default());
        encoder.write_all(&list).unwrap();
        let payload = compress(&items);
        assert_eq!(payload, encoder.finish().unwrap());
        assert_eq!(published(&payload), blocks);
    }

    #[test]
    fn compression_uses_the_pinned_bundled_zlib_version() {
        // zlibVersion returns a process-lifetime NUL-terminated version string.
        let version = unsafe { std::ffi::CStr::from_ptr(libz_sys::zlibVersion()) };
        assert_eq!(version.to_str().unwrap(), "1.3.2");
    }

    #[test]
    fn payload_bound_covers_incompressible_lists() {
        for len in [0, 1, 100, 65_535, 65_536, 300_000, 1 << 20] {
            let payload = compress(&crate::test_utils::chain::noise(len, 0x2545_f491_4f6c_dd1d));
            assert!(payload.len() > len, "random bytes do not compress");
            assert!(payload.len() <= payload_bound(list_len(len)), "{len}: {}", payload.len());
        }
    }
}
