use sha2::{Digest, Sha256};

use crate::password::{PasswordError, fill_random};
use crate::token::hmac_sha256;

pub const SECRET_BYTES: usize = 20;
pub const TOTP_STEP_SECS: u64 = 30;
pub const TOTP_DIGITS: u32 = 6;

/// SHA-256 TOTP (RFC 6238) for the 30-second step that includes `unix_time`.
pub fn totp_sha256(secret: &[u8], unix_time: u64) -> u32 {
    hotp_sha256(secret, unix_time / TOTP_STEP_SECS)
}

#[cfg_attr(not(test), allow(dead_code))]
pub fn totp_matches(secret: &[u8], code: &str, unix_time: u64) -> bool {
    let Some(entered) = totp_code(code) else {
        return false;
    };
    let now = i64::try_from(unix_time).unwrap_or(i64::MAX);
    for offset in [-1_i64, 0, 1] {
        let Some(at) = now.checked_add(offset * i64::try_from(TOTP_STEP_SECS).unwrap_or(30)) else {
            continue;
        };
        if at < 0 {
            continue;
        }
        let stamp = u64::try_from(at).unwrap_or(0);
        if hotp_sha256(secret, stamp / TOTP_STEP_SECS) == entered {
            return true;
        }
    }
    false
}

#[cfg_attr(not(test), allow(dead_code))]
fn totp_code(code: &str) -> Option<u32> {
    if code.len() != usize::try_from(TOTP_DIGITS).unwrap_or(6)
        || !code.bytes().all(|byte| byte.is_ascii_digit())
    {
        return None;
    }
    code.parse().ok()
}

fn hotp_sha256(secret: &[u8], counter: u64) -> u32 {
    let mac = hmac_sha256(secret, &counter.to_be_bytes());
    let offset = usize::from(mac[mac.len() - 1] & 0x0f);
    let binary = u32::from_be_bytes([
        mac[offset] & 0x7f,
        mac[offset + 1],
        mac[offset + 2],
        mac[offset + 3],
    ]);
    binary % 10_u32.pow(TOTP_DIGITS)
}

pub fn random_secret() -> Result<[u8; SECRET_BYTES], PasswordError> {
    let mut secret = [0u8; SECRET_BYTES];
    fill_random(&mut secret)?;
    Ok(secret)
}

pub fn base32_encode(data: &[u8]) -> String {
    const ALPHABET: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    let mut encoded = String::new();
    let mut buffer = 0u32;
    let mut bits = 0;
    for byte in data {
        buffer = (buffer << 8) | u32::from(*byte);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            let index = ((buffer >> bits) & 0x1f) as usize;
            encoded.push(ALPHABET[index] as char);
        }
    }
    if bits > 0 {
        let index = ((buffer << (5 - bits)) & 0x1f) as usize;
        encoded.push(ALPHABET[index] as char);
    }
    encoded
}

pub fn base32_decode(value: &str) -> Option<Vec<u8>> {
    let mut buffer = 0u32;
    let mut bits = 0;
    let mut decoded = Vec::new();
    for byte in value.as_bytes() {
        let index = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a',
            b'2'..=b'7' => byte - b'2' + 26,
            b'=' => break,
            _ => return None,
        };
        buffer = (buffer << 5) | u32::from(index);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            decoded.push((buffer >> bits) as u8);
        }
    }
    Some(decoded)
}

pub fn recovery_codes() -> Result<Vec<String>, PasswordError> {
    let mut codes = Vec::with_capacity(8);
    for _ in 0..8 {
        let mut bytes = [0u8; 5];
        fill_random(&mut bytes)?;
        codes.push(format_recovery(&bytes));
    }
    Ok(codes)
}

fn format_recovery(bytes: &[u8; 5]) -> String {
    const ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut value = 0u64;
    for byte in bytes {
        value = (value << 8) | u64::from(*byte);
    }
    let mut chars = [0u8; 8];
    for index in (0..8).rev() {
        chars[index] = ALPHABET[(value & 31) as usize];
        value >>= 5;
    }
    let text = std::str::from_utf8(&chars).unwrap_or("AAAAAAAA");
    format!("{}-{}", &text[..4], &text[4..])
}

pub fn normalize_recovery(code: &str) -> Option<String> {
    let mut normalized = String::new();
    for character in code.chars() {
        if character == '-' || character == ' ' {
            continue;
        }
        if !character.is_ascii_alphanumeric() {
            return None;
        }
        normalized.push(character.to_ascii_uppercase());
    }
    if normalized.len() == 8 {
        Some(normalized)
    } else {
        None
    }
}

pub fn recovery_hash(normalized: &str) -> [u8; 32] {
    let digest = Sha256::digest(normalized.as_bytes());
    let mut hash = [0u8; 32];
    hash.copy_from_slice(&digest);
    hash
}

pub fn otpauth_uri(account: &str, secret: &str) -> String {
    format!(
        "otpauth://totp/Zoom%20Accounting:{}?secret={secret}&issuer=Zoom%20Accounting&algorithm=SHA256&digits=6&period=30",
        encode_component(account)
    )
}

fn encode_component(value: &str) -> String {
    let mut encoded = String::new();
    for byte in value.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

#[allow(dead_code)]
pub fn unix_time() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sha256_totp_matches_rfc6238() {
        let secret = b"12345678901234567890123456789012";
        // Six-digit truncation of the RFC 6238 SHA-256 eight-digit vectors.
        let cases = [
            (59_u64, 119_246_u32),
            (1_111_111_109, 84_774),
            (1_111_111_111, 62_674),
            (1_234_567_890, 819_424),
            (2_000_000_000, 698_825),
            (20_000_000_000, 737_706),
        ];
        for (time, code) in cases {
            assert_eq!(totp_sha256(secret, time), code, "{time}");
            let text = format!("{code:06}");
            assert!(totp_matches(secret, &text, time));
            assert!(!totp_matches(secret, &text, time + 120));
        }
    }

    #[test]
    fn base32_round_trip_keeps_the_secret() {
        assert_eq!(base32_encode(b"Hello"), "JBSWY3DP");
        let secret = random_secret().expect("secret");
        let encoded = base32_encode(&secret);
        assert_eq!(base32_decode(&encoded).as_deref(), Some(&secret[..]));
        assert!(base32_decode("!!!!").is_none());
    }

    #[test]
    fn recovery_codes_are_display_form_and_hash_without_the_hyphen() {
        let codes = recovery_codes().expect("codes");
        assert_eq!(codes.len(), 8);
        for code in &codes {
            assert_eq!(code.len(), 9);
            let normalized = normalize_recovery(code).expect("code");
            assert_eq!(normalized.len(), 8);
            assert_ne!(recovery_hash(&normalized), [0u8; 32]);
        }
        assert_eq!(normalize_recovery("abcd efgh"), Some("ABCDEFGH".to_owned()));
        assert!(normalize_recovery("short").is_none());
    }
}
