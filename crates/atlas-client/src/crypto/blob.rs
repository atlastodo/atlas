//! The attachment blob format (`blob.ts`): a file sealed under its own key (AEK) in fixed-size
//! chunks.
//!
//! ```text
//! bytes 0..8     magic "ATLSBLOB"
//! byte  8        format version (2)
//! bytes 9..13    chunk size, u32 big-endian
//! bytes 13..21   nonce prefix, random per file
//! then per chunk AES-256-GCM ciphertext ‖ 16-byte tag
//! ```
//!
//! Chunk i uses nonce `prefix ‖ u32be(i)` and authenticates the header plus a flag byte that is 1
//! on the last chunk only. Older clients wrote one AES-GCM message (12-byte IV, ciphertext, tag):
//! still read, never written.

use aes_gcm::aead::{Aead, Payload};
use aes_gcm::Nonce;
use sha2::{Digest, Sha256};

use super::{cipher, random_bytes, CryptoError, CryptoResult};

const MAGIC: &[u8; 8] = b"ATLSBLOB";
pub const BLOB_FORMAT_VERSION: u8 = 2;
pub const BLOB_HEADER_LENGTH: usize = 8 + 1 + 4 + 8;
pub const BLOB_CHUNK_SIZE: usize = 64 * 1024;
pub const BLOB_TAG_LENGTH: usize = 16;
const MAX_CHUNK_SIZE: usize = 4 * 1024 * 1024;
const LEGACY_IV_LENGTH: usize = 12;

/// The sealed size of `plain_size` bytes.
pub fn sealed_blob_size(plain_size: usize, chunk_size: usize) -> CryptoResult<usize> {
    if !(1..=MAX_CHUNK_SIZE).contains(&chunk_size) {
        return Err(CryptoError::new(format!(
            "chunk size {chunk_size} is out of range"
        )));
    }
    let chunks = plain_size.div_ceil(chunk_size).max(1);
    let overhead = chunks
        .checked_mul(BLOB_TAG_LENGTH)
        .and_then(|t| t.checked_add(BLOB_HEADER_LENGTH))
        .ok_or_else(|| CryptoError::new("blob size overflow"))?;
    plain_size
        .checked_add(overhead)
        .ok_or_else(|| CryptoError::new("blob size overflow"))
}

/// The largest plaintext whose sealed blob fits in `blob_size`.
pub fn max_plain_size(blob_size: usize, chunk_size: usize) -> CryptoResult<usize> {
    if !(1..=MAX_CHUNK_SIZE).contains(&chunk_size) {
        return Err(CryptoError::new(format!(
            "chunk size {chunk_size} is out of range"
        )));
    }
    let Some(room) = blob_size.checked_sub(BLOB_HEADER_LENGTH) else {
        return Ok(0);
    };
    if room < BLOB_TAG_LENGTH {
        return Ok(0);
    }
    let stride = chunk_size + BLOB_TAG_LENGTH;
    let full = room / stride;
    let rest = room - full * stride;
    let full_plain = full
        .checked_mul(chunk_size)
        .ok_or_else(|| CryptoError::new("blob size overflow"))?;
    full_plain
        .checked_add(rest.saturating_sub(BLOB_TAG_LENGTH).min(chunk_size))
        .ok_or_else(|| CryptoError::new("blob size overflow"))
}

fn nonce(prefix: &[u8], index: u32) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[..8].copy_from_slice(prefix);
    n[8..].copy_from_slice(&index.to_be_bytes());
    n
}

fn aad(header: &[u8], last: bool) -> Vec<u8> {
    let mut a = header.to_vec();
    a.push(u8::from(last));
    a
}

/// A blob's header: magic, version, chunk size and nonce prefix.
pub fn blob_header(
    chunk_size: usize,
    nonce_prefix: [u8; 8],
) -> CryptoResult<[u8; BLOB_HEADER_LENGTH]> {
    if !(1..=MAX_CHUNK_SIZE).contains(&chunk_size) {
        return Err(CryptoError::new(format!(
            "chunk size {chunk_size} is out of range"
        )));
    }
    let mut h = [0u8; BLOB_HEADER_LENGTH];
    h[..8].copy_from_slice(MAGIC);
    h[8] = BLOB_FORMAT_VERSION;
    h[9..13].copy_from_slice(&(chunk_size as u32).to_be_bytes());
    h[13..].copy_from_slice(&nonce_prefix);
    Ok(h)
}

/// Whether `head` starts with the chunked format's magic.
pub fn has_blob_magic(head: &[u8]) -> bool {
    head.len() >= MAGIC.len() && &head[..MAGIC.len()] == MAGIC
}

/// The chunk size a chunked blob's header names, once its version and size are checked.
pub fn parse_blob_header(header: &[u8]) -> CryptoResult<usize> {
    if header.len() != BLOB_HEADER_LENGTH || !has_blob_magic(header) {
        return Err(integrity("not a blob header"));
    }
    if header[8] != BLOB_FORMAT_VERSION {
        return Err(integrity(format!(
            "unknown blob format version {}",
            header[8]
        )));
    }
    let chunk_size = u32::from_be_bytes(header[9..13].try_into().expect("4 bytes")) as usize;
    if !(1..=MAX_CHUNK_SIZE).contains(&chunk_size) {
        return Err(integrity(format!(
            "blob chunk size {chunk_size} is out of range"
        )));
    }
    Ok(chunk_size)
}

/// Chunk `index` of the blob under `header`, sealed; `last` only on the final chunk.
pub fn seal_blob_chunk(
    aek: &[u8],
    header: &[u8],
    index: u32,
    chunk: &[u8],
    last: bool,
) -> CryptoResult<Vec<u8>> {
    parse_blob_header(header)?;
    cipher(aek)?
        .encrypt(
            &Nonce::from(nonce(&header[13..], index)),
            Payload {
                msg: chunk,
                aad: &aad(header, last),
            },
        )
        .map_err(|_| CryptoError::new("blob encryption failed"))
}

/// Sealed chunk `index` of the blob under `header`, opened.
pub fn open_blob_chunk(
    aek: &[u8],
    header: &[u8],
    index: u32,
    sealed: &[u8],
    last: bool,
) -> CryptoResult<Vec<u8>> {
    parse_blob_header(header)?;
    let c = cipher(aek)?;
    if sealed.len() < BLOB_TAG_LENGTH {
        return Err(integrity(format!("blob chunk {index} is too short")));
    }
    c.decrypt(
        &Nonce::from(nonce(&header[13..], index)),
        Payload {
            msg: sealed,
            aad: &aad(header, last),
        },
    )
    .map_err(|_| {
        integrity(format!(
            "blob chunk {index} does not open: tampered, reordered, cut short or wrong key"
        ))
    })
}

/// An older client's single-message blob (12-byte IV, ciphertext, tag).
pub fn open_legacy_blob(aek: &[u8], blob: &[u8]) -> CryptoResult<Vec<u8>> {
    let c = cipher(aek)?;
    if blob.len() < LEGACY_IV_LENGTH + BLOB_TAG_LENGTH {
        return Err(integrity("the blob is too short"));
    }
    let n: [u8; 12] = blob[..LEGACY_IV_LENGTH].try_into().expect("12 bytes");
    c.decrypt(&Nonce::from(n), &blob[LEGACY_IV_LENGTH..])
        .map_err(|_| integrity("the blob does not open: tampered or wrong key"))
}

/// `plain` sealed under `aek`; `nonce_prefix` and `chunk_size` only to reproduce a vector.
pub fn seal_blob_with(
    aek: &[u8],
    plain: &[u8],
    nonce_prefix: [u8; 8],
    chunk_size: usize,
) -> CryptoResult<Vec<u8>> {
    let header = blob_header(chunk_size, nonce_prefix)?;
    let mut out = Vec::with_capacity(sealed_blob_size(plain.len(), chunk_size)?);
    out.extend_from_slice(&header);
    let mut at = 0;
    let mut i: u32 = 0;
    loop {
        let end = (at + chunk_size).min(plain.len());
        let last = end == plain.len();
        out.extend(seal_blob_chunk(aek, &header, i, &plain[at..end], last)?);
        if last {
            return Ok(out);
        }
        at = end;
        i = i
            .checked_add(1)
            .ok_or_else(|| CryptoError::new("too many chunks"))?;
    }
}

/// `plain` sealed under `aek` in 64 KiB chunks.
pub fn seal_blob(aek: &[u8], plain: &[u8]) -> CryptoResult<Vec<u8>> {
    seal_blob_with(aek, plain, random_bytes(), BLOB_CHUNK_SIZE)
}

fn integrity(msg: impl Into<String>) -> CryptoError {
    CryptoError::new(format!("blob integrity: {}", msg.into()))
}

/// The plaintext of `blob`; fails on any tamper, reorder, truncation or wrong key, and when it
/// does not hash to `expected_plain_sha` (hex).
pub fn open_blob(
    aek: &[u8],
    blob: &[u8],
    expected_plain_sha: Option<&str>,
) -> CryptoResult<Vec<u8>> {
    let plain = if !has_blob_magic(blob) {
        open_legacy_blob(aek, blob)?
    } else {
        if blob.len() < BLOB_HEADER_LENGTH {
            return Err(integrity("the blob ends inside its header"));
        }
        let header = &blob[..BLOB_HEADER_LENGTH];
        let sealed_chunk = parse_blob_header(header)? + BLOB_TAG_LENGTH;
        let mut out = Vec::with_capacity(blob.len());
        let mut at = BLOB_HEADER_LENGTH;
        let mut i: u32 = 0;
        loop {
            let rest = blob.len() - at;
            if rest < BLOB_TAG_LENGTH {
                return Err(integrity(
                    "the blob is cut short: its last chunk is missing",
                ));
            }
            let last = rest <= sealed_chunk;
            let end = if last { blob.len() } else { at + sealed_chunk };
            out.extend(open_blob_chunk(aek, header, i, &blob[at..end], last)?);
            if last {
                break out;
            }
            at = end;
            i = i
                .checked_add(1)
                .ok_or_else(|| integrity("too many chunks"))?;
        }
    };
    if let Some(sha) = expected_plain_sha {
        if hex::encode(Sha256::digest(&plain)) != sha.to_lowercase() {
            return Err(integrity(
                "decrypted plaintext does not match the recorded plain sha",
            ));
        }
    }
    Ok(plain)
}
