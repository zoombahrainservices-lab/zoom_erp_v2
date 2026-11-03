use base64::Engine;
use sha2::{Digest, Sha256};

use crate::password::{PasswordError, fill_random};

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
}
