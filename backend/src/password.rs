use std::sync::OnceLock;

use argon2::password_hash::{PasswordHasher, PasswordVerifier};
use argon2::{Algorithm, Argon2, Params, Version};
use rand::TryRng;
use rand::rngs::SysRng;

pub const MAX_PASSWORD_BYTES: usize = 128;
pub const MIN_PASSWORD_CHARS: usize = 12;
const SALT_BYTES: usize = 16;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PasswordError {
    TooShort,
    TooLong,
    Random,
    Hash,
}

pub fn owasp_params() -> Params {
    Params::new(19 * 1024, 2, 1, None).expect("OWASP Argon2id parameters are valid")
}

fn argon() -> Argon2<'static> {
    Argon2::new(Algorithm::Argon2id, Version::V0x13, owasp_params())
}

pub fn validate_new_password(password: &str) -> Result<(), PasswordError> {
    if password.len() > MAX_PASSWORD_BYTES {
        return Err(PasswordError::TooLong);
    }
    if password.chars().count() < MIN_PASSWORD_CHARS {
        return Err(PasswordError::TooShort);
    }
    Ok(())
}

pub fn hash_password(password: &str) -> Result<String, PasswordError> {
    validate_new_password(password)?;
    let mut salt = [0u8; SALT_BYTES];
    fill_random(&mut salt)?;
    let salt = hex_encode(&salt);
    let hash = argon()
        .hash_password_with_salt(password.as_bytes(), salt.as_bytes())
        .map_err(|_| PasswordError::Hash)?;
    Ok(hash.to_string())
}

pub fn verify_password(password: &str, encoded: &str) -> bool {
    if password.len() > MAX_PASSWORD_BYTES || encoded.len() > 512 {
        return false;
    }
    argon()
        .verify_password(password.as_bytes(), encoded)
        .is_ok()
}

pub fn verify_dummy(password: &str) {
    let encoded = dummy_hash();
    let _ = verify_password(password, encoded);
}

fn dummy_hash() -> &'static str {
    static DUMMY: OnceLock<String> = OnceLock::new();
    DUMMY.get_or_init(|| {
        let mut secret = [0u8; SALT_BYTES];
        fill_random(&mut secret).expect("operating system random number generator");
        let salt = hex_encode(&secret);
        argon()
            .hash_password_with_salt(&secret, salt.as_bytes())
            .expect("dummy password hash")
            .to_string()
    })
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

pub fn fill_random(output: &mut [u8]) -> Result<(), PasswordError> {
    SysRng
        .try_fill_bytes(output)
        .map_err(|_| PasswordError::Random)
}

pub fn allows(role: &str, permission: &str) -> bool {
    permissions_for(role).contains(&permission)
}

pub fn permissions_for(role: &str) -> &'static [&'static str] {
    match role {
        "company_administrator" => &[
            "view_company",
            "manage_accounting",
            "manage_accounts",
            "read_ledger",
            "write_journals",
            "view_audit",
            "import_records",
            "view_staff",
            "manage_staff",
            "view_personal_documents",
            "view_salary_documents",
            "view_company_documents",
            "download_documents",
            "export_documents",
            "manage_documents",
            "manage_retention",
            "view_own_staff",
            "view_project_costs",
        ],
        "accountant" => &[
            "view_company",
            "read_ledger",
            "write_journals",
            "view_audit",
            "import_records",
            "view_staff",
            "view_company_documents",
            "download_documents",
            "view_own_staff",
            "view_project_costs",
        ],
        "viewer" => &[
            "view_company",
            "read_ledger",
            "view_staff",
            "view_own_staff",
        ],
        _ => &[],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn uses_the_owasp_argon2id_minimum() {
        let params = owasp_params();
        assert_eq!(params.m_cost(), 19 * 1024);
        assert_eq!(params.t_cost(), 2);
        assert_eq!(params.p_cost(), 1);
        let encoded = hash_password("correct-horse-1").expect("hash");
        assert!(encoded.starts_with("$argon2id$"));
        assert!(verify_password("correct-horse-1", &encoded));
        assert!(!verify_password("wrong-password-1", &encoded));
        let again = hash_password("correct-horse-1").expect("second hash");
        assert_ne!(encoded, again);
    }

    #[test]
    fn rejects_short_and_oversized_new_passwords() {
        assert_eq!(validate_new_password("short"), Err(PasswordError::TooShort));
        let huge = "a".repeat(MAX_PASSWORD_BYTES + 1);
        assert_eq!(validate_new_password(&huge), Err(PasswordError::TooLong));
        assert!(!verify_password(&huge, "$argon2id$not-a-real-hash"));
    }

    #[test]
    fn company_permissions_are_explicit() {
        assert!(allows("company_administrator", "manage_accounting"));
        assert!(allows("company_administrator", "manage_accounts"));
        assert!(allows("company_administrator", "write_journals"));
        assert!(allows("accountant", "write_journals"));
        assert!(!allows("accountant", "manage_accounts"));
        assert!(!allows("accountant", "manage_accounting"));
        assert!(allows("viewer", "read_ledger"));
        assert!(!allows("viewer", "write_journals"));
        assert!(allows("company_administrator", "import_records"));
        assert!(allows("accountant", "import_records"));
        assert!(!allows("viewer", "import_records"));
        assert!(allows("company_administrator", "view_audit"));
        assert!(allows("accountant", "view_audit"));
        assert!(!allows("viewer", "view_audit"));
        assert!(allows("company_administrator", "view_personal_documents"));
        assert!(allows("company_administrator", "view_salary_documents"));
        assert!(allows("company_administrator", "export_documents"));
        assert!(!allows("accountant", "view_personal_documents"));
        assert!(!allows("accountant", "view_salary_documents"));
        assert!(!allows("accountant", "export_documents"));
        assert!(!allows("accountant", "manage_staff"));
        assert!(allows("accountant", "view_company_documents"));
        assert!(allows("viewer", "view_own_staff"));
        assert!(!allows("viewer", "download_documents"));
        assert!(allows("company_administrator", "view_project_costs"));
        assert!(allows("accountant", "view_project_costs"));
        assert!(!allows("viewer", "view_project_costs"));
        assert!(permissions_for("platform_admin").is_empty());
    }
}
