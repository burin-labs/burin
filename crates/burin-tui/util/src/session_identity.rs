//! Unified session identity — the ONE place a session's two ids are defined.
//!
//! Burin/Harn already mints exactly one canonical session id: a bare UUIDv7
//! (`uuid::Uuid::now_v7().to_string()` in harn's `agent_sessions.rs`), returned
//! to every surface in the `session/new` ACP response and threaded through the
//! TUI, IDE, headless runner, and portal. We do NOT mint a second
//! id here.
//!
//! What we add is a **short, human-friendly handle** that a person can read
//! aloud, type as a slash-command argument, or paste into a bug report. It is a
//! pure deterministic function of the canonical UUID: Crockford base32 of the
//! 16 UUID bytes, truncated to 8 chars. Because it is derived (not generated),
//! every surface that holds the same UUID computes the *same* short id with no
//! coordination, no storage round-trip, and no second generator to drift.
//!
//! ```text
//! canonical (UUIDv7):  018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70   <- harn-owned, one generator
//! short (derived):     06ky7972                               <- pure fn(canonical), every surface
//! ```
//!
//! Swift calls this derivation through the generated native host bridge.

/// Crockford base32 alphabet (no I, L, O, U — chosen to avoid ambiguity when a
/// human reads or types the short id). Lowercased for a calmer terminal look.
const CROCKFORD: &[u8; 32] = b"0123456789abcdefghjkmnpqrstvwxyz";

/// Number of characters in the short, human-friendly handle. 8 Crockford chars
/// encode 40 bits of the UUID — ample collision resistance for the number of
/// sessions one project ever holds, while staying short enough to read aloud.
pub const SHORT_ID_LEN: usize = 8;

/// The two faces of a session's identity. `canonical` is the harn-owned UUIDv7
/// (the source of truth, used for every file/path/wire lookup). `short` is the
/// derived human handle (used for display, slash-command arguments, and bug
/// reports). Both are always present and always agree across surfaces.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionIdentity {
    /// The canonical, harn-minted session id (a UUIDv7 string). Source of truth.
    pub canonical: String,
    /// The short, human-friendly handle derived from `canonical`.
    pub short: String,
}

impl SessionIdentity {
    /// Build the identity pair for a known canonical session id. Never fails:
    /// a non-UUID id (legacy/synthetic) still yields a stable short handle by
    /// hashing its raw bytes, so the contract "every session has both ids"
    /// holds even for ids that predate UUIDv7.
    #[must_use]
    pub fn from_canonical(canonical: impl Into<String>) -> Self {
        let canonical = canonical.into();
        let short = short_id(&canonical);
        Self { canonical, short }
    }
}

/// Derive the short, human-friendly handle from a canonical session id.
///
/// Primary path: parse the id as a UUID (any hyphenation) and Crockford-base32
/// its 16 bytes. Fallback path (non-UUID ids such as the headless `sess-1`
/// fixtures or any future synthetic id): fold the raw UTF-8 bytes with FNV-1a
/// into 16 bytes and encode those, so the function is total and deterministic.
#[must_use]
pub fn short_id(canonical: &str) -> String {
    let bytes = uuid_bytes(canonical).unwrap_or_else(|| fnv_fill(canonical));
    // 8 Crockford chars carry 40 bits, but a raw leading-40-bit slice would
    // ignore the low UUID bytes — and for UUIDv7 the low bytes hold the random
    // tail that disambiguates sessions minted in the same millisecond. Fold all
    // 16 bytes into a 5-byte digest first so every input bit reaches the handle.
    let digest = fold_to_five(&bytes);
    encode_crockford(&digest, SHORT_ID_LEN)
}

/// XOR-fold a 16-byte block down to 5 bytes (40 bits) so every source bit
/// influences the short handle. Position-mixed to avoid trivial cancellation.
fn fold_to_five(bytes: &[u8; 16]) -> [u8; 5] {
    let mut digest = [0u8; 5];
    for (index, &byte) in bytes.iter().enumerate() {
        // Rotate each byte by a position-dependent amount before folding so two
        // bytes landing in the same slot don't simply cancel.
        let rotated = byte.rotate_left((index as u32) % 8);
        digest[index % 5] ^= rotated;
    }
    digest
}

/// Parse a UUID string (with or without hyphens) into its 16 raw bytes.
/// Returns `None` if the string is not exactly 32 hex digits once hyphens are
/// removed.
fn uuid_bytes(id: &str) -> Option<[u8; 16]> {
    let mut hex = [0u8; 16];
    let mut nibbles = id.bytes().filter(|b| *b != b'-');
    for slot in &mut hex {
        let hi = hex_val(nibbles.next()?)?;
        let lo = hex_val(nibbles.next()?)?;
        *slot = (hi << 4) | lo;
    }
    // Reject overlong strings (more hex than a UUID) so we don't silently
    // accept a truncated-but-prefix-matching id.
    if nibbles.next().is_some() {
        return None;
    }
    Some(hex)
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// FNV-1a fold of arbitrary bytes into a 16-byte block, used only for non-UUID
/// canonical ids so the short handle stays total. Two independent 64-bit FNV
/// streams (different offset bases) fill the two halves.
fn fnv_fill(id: &str) -> [u8; 16] {
    let mut out = [0u8; 16];
    for (half, base) in [0xcbf2_9ce4_8422_2325u64, 0x1000_0000_0000_01b3u64]
        .into_iter()
        .enumerate()
    {
        let mut hash = base;
        for &b in id.as_bytes() {
            hash ^= u64::from(b);
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        out[half * 8..half * 8 + 8].copy_from_slice(&hash.to_be_bytes());
    }
    out
}

/// Crockford base32-encode the leading bits of `bytes`, producing exactly
/// `len` characters (5 bits each, MSB-first).
fn encode_crockford(bytes: &[u8], len: usize) -> String {
    let mut out = String::with_capacity(len);
    let mut bit_pos = 0usize;
    for _ in 0..len {
        let byte_idx = bit_pos / 8;
        let bit_off = bit_pos % 8;
        // Pull 5 bits starting at `bit_pos`, MSB-first, across a byte boundary.
        let mut chunk = 0u16;
        if byte_idx < bytes.len() {
            chunk = u16::from(bytes[byte_idx]) << 8;
            if byte_idx + 1 < bytes.len() {
                chunk |= u16::from(bytes[byte_idx + 1]);
            }
        }
        let shift = 16 - bit_off - 5;
        let value = ((chunk >> shift) & 0b1_1111) as usize;
        out.push(CROCKFORD[value] as char);
        bit_pos += 5;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Frozen cross-surface contract. The Swift IDE derivation
    /// (`SessionIdentity.swift`) MUST produce the identical short id for each
    /// canonical input here. Changing these means changing both surfaces.
    const KNOWN_VECTORS: &[(&str, &str)] = &[
        ("018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70", "qphb2198"),
        ("00000000-0000-0000-0000-000000000000", "00000000"),
        ("ffffffff-ffff-ffff-ffff-ffffffffffff", "03zzzzzz"),
    ];

    #[test]
    fn short_id_matches_frozen_vectors() {
        for (canonical, expected_short) in KNOWN_VECTORS {
            assert_eq!(
                short_id(canonical),
                *expected_short,
                "short id drift for {canonical}"
            );
        }
    }

    #[test]
    fn short_id_is_eight_lowercase_crockford_chars() {
        let short = short_id("018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70");
        assert_eq!(short.len(), SHORT_ID_LEN);
        assert!(short
            .bytes()
            .all(|b| CROCKFORD.contains(&b) && !b.is_ascii_uppercase()));
    }

    #[test]
    fn short_id_is_deterministic_and_hyphen_insensitive() {
        let hyphenated = "018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70";
        let bare = "018f9e2a7c417b3e9f1a2b6c4d5e6f70";
        assert_eq!(short_id(hyphenated), short_id(bare));
        assert_eq!(short_id(hyphenated), short_id(hyphenated));
    }

    #[test]
    fn non_uuid_ids_still_get_a_stable_short_handle() {
        // Headless fixtures and any synthetic id must not panic and must be
        // stable run-to-run.
        let a = short_id("sess-1");
        let b = short_id("sess-1");
        assert_eq!(a, b);
        assert_eq!(a.len(), SHORT_ID_LEN);
        assert_ne!(short_id("sess-1"), short_id("sess-2"));
    }

    #[test]
    fn distinct_uuids_yield_distinct_short_ids() {
        let one = short_id("018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70");
        let two = short_id("018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f71");
        assert_ne!(one, two);
    }

    #[test]
    fn from_canonical_pairs_both_faces() {
        let id = SessionIdentity::from_canonical("018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70");
        assert_eq!(id.canonical, "018f9e2a-7c41-7b3e-9f1a-2b6c4d5e6f70");
        assert_eq!(id.short, "qphb2198");
    }
}
