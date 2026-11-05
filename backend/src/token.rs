use base64::Engine;
use sha2::{Digest, Sha256};
use uuid::Uuid;

use crate::password::{PasswordError, fill_random};

/// HMAC-SHA256 as specified by RFC 2104, using the `sha2` primitive.
/// The same construction is verified by PostgreSQL `hmac(..., 'sha256')`.
pub fn hmac_sha256(key: &[u8], message: &[u8]) -> [u8; 32] {
    const BLOCK: usize = 64;
    let mut padded = [0u8; BLOCK];
    if key.len() > BLOCK {
        padded[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        padded[..key.len()].copy_from_slice(key);
    }
    let mut inner_key = [0x36u8; BLOCK];
    let mut outer_key = [0x5cu8; BLOCK];
    for index in 0..BLOCK {
        inner_key[index] ^= padded[index];
        outer_key[index] ^= padded[index];
    }
    let mut inner = Sha256::new();
    inner.update(inner_key);
    inner.update(message);
    let inner_digest = inner.finalize();
    let mut outer = Sha256::new();
    outer.update(outer_key);
    outer.update(inner_digest);
    let digest = outer.finalize();
    let mut mac = [0u8; 32];
    mac.copy_from_slice(&digest);
    mac
}

pub fn session_mac(
    key: &[u8; 32],
    user_id: Uuid,
    token_hash: &[u8; 32],
    idle_secs: i32,
    absolute_secs: i32,
) -> [u8; 32] {
    let message = format!(
        "{user_id}:{}:{idle_secs}:{absolute_secs}",
        hex_encode(token_hash)
    );
    hmac_sha256(key, message.as_bytes())
}

pub fn probe_mac(key: &[u8; 32]) -> [u8; 32] {
    hmac_sha256(key, b"zoom-accounting-session-mac-v1")
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        encoded.push(HEX[usize::from(byte >> 4)] as char);
        encoded.push(HEX[usize::from(byte & 0x0f)] as char);
    }
    encoded
}

const TOKEN_BYTES: usize = 32;

pub fn generate_token() -> Result<String, PasswordError> {
    let mut bytes = [0u8; TOKEN_BYTES];
    fill_random(&mut bytes)?;
    Ok(base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes))
}

pub fn hash_token(token: &str) -> [u8; 32] {
    let digest = Sha256::digest(token.as_bytes());
    let mut hash = [0u8; 32];
    hash.copy_from_slice(&digest);
    hash
}

pub fn valid_token_shape(token: &str) -> bool {
    let Ok(decoded) = base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(token) else {
        return false;
    };
    decoded.len() == TOKEN_BYTES
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_hash_is_not_the_token() {
        let token = generate_token().expect("token");
        let hash = hash_token(&token);
        assert!(valid_token_shape(&token));
        assert_ne!(token.as_bytes(), hash.as_slice());
        assert_eq!(hash_token(&token), hash);
        let other = generate_token().expect("other token");
        assert_ne!(token, other);
    }

    #[test]
    fn session_mac_uses_the_canonical_message() {
        let key = [7u8; 32];
        let user = Uuid::parse_str("11111111-2222-3333-4444-555555555555").unwrap();
        let hash = [9u8; 32];
        let mac = session_mac(&key, user, &hash, 60, 3600);
        let again = hmac_sha256(
            &key,
            format!(
                "11111111-2222-3333-4444-555555555555:{}:60:3600",
                hex_encode(&hash)
            )
            .as_bytes(),
        );
        assert_eq!(mac, again);
        assert_ne!(mac, session_mac(&key, user, &hash, 61, 3600));
    }
}
