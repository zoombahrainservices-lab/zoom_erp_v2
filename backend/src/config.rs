use std::collections::HashMap;
use std::fmt::{Display, Formatter};
use std::net::SocketAddr;
use std::time::Duration;

const DEFAULT_BIND: &str = "127.0.0.1:8080";
const DEFAULT_TIMEOUT_SECS: u64 = 3;
const MIN_TIMEOUT_SECS: u64 = 1;
const MAX_TIMEOUT_SECS: u64 = 30;

#[derive(Clone, PartialEq, Eq)]
pub struct Config {
    pub bind: SocketAddr,
    pub database: DatabaseConfig,
    pub connect_timeout: Duration,
    pub query_timeout: Duration,
    pub auth: AuthSettings,
    pub attachments: AttachmentSettings,
    pub cors_origins: Vec<String>,
    pub demonstration: bool,
    /// Tells clients to open Sales invoices from the bounded invoice-rows list.
    pub invoice_list_pilot: bool,
}

#[derive(Clone, PartialEq, Eq)]
pub struct AttachmentSettings {
    pub directory: std::path::PathBuf,
    pub max_bytes: usize,
    pub upload_concurrency: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub struct AuthSettings {
    pub login_max_failures: u32,
    pub login_window: Duration,
    pub session_idle: Duration,
    pub session_absolute: Duration,
    pub hash_concurrency: usize,
    pub session_mac_key: [u8; 32],
    /// When false, username and password are enough on local and remote
    /// connections. Stored authenticator secrets stay in the database.
    pub mfa_required: bool,
}

impl std::fmt::Debug for AuthSettings {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("AuthSettings")
            .field("login_max_failures", &self.login_max_failures)
            .field("login_window", &self.login_window)
            .field("session_idle", &self.session_idle)
            .field("session_absolute", &self.session_absolute)
            .field("hash_concurrency", &self.hash_concurrency)
            .field("session_mac_key", &"[redacted]")
            .field("mfa_required", &self.mfa_required)
            .finish()
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct DatabaseConfig {
    pub host: String,
    pub port: u16,
    pub name: String,
    pub user: String,
    password: String,
}

impl DatabaseConfig {
    pub fn password(&self) -> &str {
        &self.password
    }
}

impl std::fmt::Debug for Config {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("Config")
            .field("bind", &self.bind)
            .field("database", &self.database)
            .field("connect_timeout", &self.connect_timeout)
            .field("query_timeout", &self.query_timeout)
            .field("auth", &self.auth)
            .field("attachments", &self.attachments.directory)
            .field("cors_origins", &self.cors_origins)
            .field("demonstration", &self.demonstration)
            .field("invoice_list_pilot", &self.invoice_list_pilot)
            .finish()
    }
}

impl std::fmt::Debug for DatabaseConfig {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("DatabaseConfig")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("name", &self.name)
            .field("user", &self.user)
            .field("password", &"[redacted]")
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConfigError {
    Missing(&'static str),
    Invalid {
        name: &'static str,
        reason: &'static str,
    },
}

impl Display for ConfigError {
    fn fmt(&self, formatter: &mut Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Missing(name) => {
                write!(formatter, "missing required environment variable {name}")
            }
            Self::Invalid { name, reason } => {
                write!(formatter, "invalid environment variable {name}: {reason}")
            }
        }
    }
}

impl std::error::Error for ConfigError {}

impl Config {
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_map(&std::env::vars().collect())
    }

    pub fn from_map(vars: &HashMap<String, String>) -> Result<Self, ConfigError> {
        let bind = match optional(vars, "BACKEND_BIND") {
            Some(value) => parse_loopback_bind(&value)?,
            None => DEFAULT_BIND
                .parse()
                .expect("default bind address is a valid socket address"),
        };
        let host = required(vars, "DATABASE_HOST")?;
        if !is_local_database_host(&host) {
            return Err(ConfigError::Invalid {
                name: "DATABASE_HOST",
                reason: "must be localhost, 127.0.0.1, or ::1",
            });
        }
        let port = parse_port(&required(vars, "DATABASE_PORT")?)?;
        let name = required(vars, "DATABASE_NAME")?;
        let user = required(vars, "DATABASE_USER")?;
        let password = required(vars, "DATABASE_PASSWORD")?;
        reject_privileged_runtime_credentials(vars, &user, &password)?;

        Ok(Self {
            bind,
            database: DatabaseConfig {
                host,
                port,
                name,
                user,
                password,
            },
            connect_timeout: timeout(vars, "DATABASE_CONNECT_TIMEOUT_SECS")?,
            query_timeout: timeout(vars, "DATABASE_QUERY_TIMEOUT_SECS")?,
            auth: AuthSettings::from_map(vars)?,
            attachments: AttachmentSettings::from_map(vars)?,
            cors_origins: cors_origins(vars)?,
            demonstration: demonstration_environment(vars)?,
            invoice_list_pilot: invoice_list_pilot(vars)?,
        })
    }

    pub fn migrator_from_env() -> Result<Self, ConfigError> {
        Self::migrator_from_map(&std::env::vars().collect())
    }

    pub fn migrator_from_map(vars: &HashMap<String, String>) -> Result<Self, ConfigError> {
        let mut runtime_shape = vars.clone();
        let user = required(vars, "DATABASE_MIGRATOR_USER")?;
        let password = required(vars, "DATABASE_MIGRATOR_PASSWORD")?;
        runtime_shape.insert("DATABASE_USER".to_owned(), user);
        runtime_shape.insert("DATABASE_PASSWORD".to_owned(), password);
        runtime_shape.remove("DATABASE_MIGRATOR_USER");
        runtime_shape.remove("DATABASE_MIGRATOR_PASSWORD");
        let config = Self::from_map(&runtime_shape)?;
        if optional(vars, "DATABASE_USER").is_some_and(|runtime| runtime == config.database.user) {
            return Err(ConfigError::Invalid {
                name: "DATABASE_MIGRATOR_USER",
                reason: "must be a different role from the runtime application role",
            });
        }
        if optional(vars, "DATABASE_PASSWORD")
            .is_some_and(|runtime| runtime == config.database.password())
        {
            return Err(ConfigError::Invalid {
                name: "DATABASE_MIGRATOR_PASSWORD",
                reason: "must be different from the runtime application password",
            });
        }
        Ok(config)
    }
}

impl AttachmentSettings {
    fn from_map(vars: &HashMap<String, String>) -> Result<Self, ConfigError> {
        let directory = match optional(vars, "ATTACHMENT_DIR") {
            Some(value) => std::path::PathBuf::from(value),
            None => default_attachment_dir()?,
        };
        if directory.is_relative() {
            return Err(ConfigError::Invalid {
                name: "ATTACHMENT_DIR",
                reason: "must be an absolute directory outside the application source",
            });
        }
        if directory_is_inside_source(&directory) {
            return Err(ConfigError::Invalid {
                name: "ATTACHMENT_DIR",
                reason: "must be outside the application source, build, and public directories",
            });
        }
        let max_bytes = usize::try_from(bounded_u64(
            vars,
            "ATTACHMENT_MAX_BYTES",
            20 * 1024 * 1024,
            1,
            20 * 1024 * 1024,
        )?)
        .map_err(|_| ConfigError::Invalid {
            name: "ATTACHMENT_MAX_BYTES",
            reason: "must be a whole number inside the allowed range",
        })?;
        let upload_concurrency =
            usize::try_from(bounded_u64(vars, "ATTACHMENT_UPLOAD_CONCURRENCY", 2, 1, 8)?).map_err(
                |_| ConfigError::Invalid {
                    name: "ATTACHMENT_UPLOAD_CONCURRENCY",
                    reason: "must be a whole number from 1 to 8",
                },
            )?;
        Ok(Self {
            directory,
            max_bytes,
            upload_concurrency,
        })
    }
}

fn default_attachment_dir() -> Result<std::path::PathBuf, ConfigError> {
    let base = std::env::var_os("LOCALAPPDATA")
        .or_else(|| std::env::var_os("HOME"))
        .ok_or(ConfigError::Missing("ATTACHMENT_DIR"))?;
    Ok(std::path::PathBuf::from(base)
        .join("ZoomAccounting")
        .join("attachments"))
}

fn directory_is_inside_source(path: &std::path::Path) -> bool {
    path.ancestors().any(|dir| {
        dir.join("backend").join("Cargo.toml").is_file()
            || (dir.join("pubspec.yaml").is_file() && dir.join("lib").is_dir())
    })
}

impl AuthSettings {
    fn from_map(vars: &HashMap<String, String>) -> Result<Self, ConfigError> {
        let session_idle = bounded_secs(vars, "SESSION_IDLE_SECS", 30 * 60, 1, 86_400)?;
        let session_absolute =
            bounded_secs(vars, "SESSION_ABSOLUTE_SECS", 12 * 60 * 60, 60, 604_800)?;
        if session_absolute < session_idle {
            return Err(ConfigError::Invalid {
                name: "SESSION_ABSOLUTE_SECS",
                reason: "must be at least as long as SESSION_IDLE_SECS",
            });
        }
        Ok(Self {
            login_max_failures: bounded_u32(vars, "LOGIN_MAX_FAILURES", 5, 1, 50)?,
            login_window: bounded_secs(vars, "LOGIN_WINDOW_SECS", 15 * 60, 1, 86_400)?,
            session_idle,
            session_absolute,
            hash_concurrency: bounded_u32(vars, "PASSWORD_HASH_CONCURRENCY", 2, 1, 8)? as usize,
            session_mac_key: session_mac_key(vars)?,
            mfa_required: mfa_required(vars)?,
        })
    }
}

/// Unset means authenticators stay required. This deployment sets the
/// variable to false. There is no second switch.
fn mfa_required(vars: &HashMap<String, String>) -> Result<bool, ConfigError> {
    match optional(vars, "MFA_REQUIRED") {
        None => Ok(true),
        Some(value) if value == "true" => Ok(true),
        Some(value) if value == "false" => Ok(false),
        Some(_) => Err(ConfigError::Invalid {
            name: "MFA_REQUIRED",
            reason: "must be true or false",
        }),
    }
}

fn session_mac_key(vars: &HashMap<String, String>) -> Result<[u8; 32], ConfigError> {
    let text = required(vars, "SESSION_MAC_KEY")?;
    if text.len() != 64 || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(ConfigError::Invalid {
            name: "SESSION_MAC_KEY",
            reason: "must be 64 hexadecimal characters",
        });
    }
    let mut key = [0u8; 32];
    for index in 0..32 {
        key[index] = u8::from_str_radix(&text[index * 2..index * 2 + 2], 16).map_err(|_| {
            ConfigError::Invalid {
                name: "SESSION_MAC_KEY",
                reason: "must be 64 hexadecimal characters",
            }
        })?;
    }
    if key.iter().all(|byte| *byte == 0) {
        return Err(ConfigError::Invalid {
            name: "SESSION_MAC_KEY",
            reason: "must not be all zeroes",
        });
    }
    Ok(key)
}

fn reject_privileged_runtime_credentials(
    vars: &HashMap<String, String>,
    user: &str,
    password: &str,
) -> Result<(), ConfigError> {
    if optional(vars, "POSTGRES_ADMIN_USER").is_some_and(|admin| admin == user) {
        return Err(ConfigError::Invalid {
            name: "DATABASE_USER",
            reason: "must be the restricted application role, not the administration role",
        });
    }
    if optional(vars, "POSTGRES_ADMIN_PASSWORD").is_some_and(|admin| admin == password) {
        return Err(ConfigError::Invalid {
            name: "DATABASE_PASSWORD",
            reason: "must not be the administration password",
        });
    }
    if optional(vars, "DATABASE_MIGRATOR_USER").is_some_and(|migrator| migrator == user) {
        return Err(ConfigError::Invalid {
            name: "DATABASE_USER",
            reason: "must be the restricted application role, not the migration role",
        });
    }
    if optional(vars, "DATABASE_MIGRATOR_PASSWORD").is_some_and(|migrator| migrator == password) {
        return Err(ConfigError::Invalid {
            name: "DATABASE_PASSWORD",
            reason: "must not be the migration password",
        });
    }
    Ok(())
}

fn required(vars: &HashMap<String, String>, name: &'static str) -> Result<String, ConfigError> {
    optional(vars, name).ok_or(ConfigError::Missing(name))
}

fn optional(vars: &HashMap<String, String>, name: &str) -> Option<String> {
    vars.get(name)
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
}

fn cors_origins(vars: &HashMap<String, String>) -> Result<Vec<String>, ConfigError> {
    let Some(value) = optional(vars, "CORS_ALLOWED_ORIGINS") else {
        return Ok(Vec::new());
    };
    let mut origins = Vec::new();
    for part in value.split(',') {
        let origin = part.trim().trim_end_matches('/');
        if origin.is_empty() {
            continue;
        }
        if !explicit_http_origin(origin) {
            return Err(ConfigError::Invalid {
                name: "CORS_ALLOWED_ORIGINS",
                reason: "must list explicit http or https origins and must not use a wildcard",
            });
        }
        origins.push(origin.to_owned());
    }
    Ok(origins)
}

fn explicit_http_origin(origin: &str) -> bool {
    if origin.contains('*') || origin.contains(' ') {
        return false;
    }
    let rest = origin
        .strip_prefix("https://")
        .or_else(|| origin.strip_prefix("http://"));
    let Some(rest) = rest else {
        return false;
    };
    !rest.is_empty()
        && !rest.contains('/')
        && !rest.contains('?')
        && !rest.contains('#')
        && !rest.contains('@')
}

fn demonstration_environment(vars: &HashMap<String, String>) -> Result<bool, ConfigError> {
    match optional(vars, "DEMO_ENVIRONMENT") {
        None => Ok(false),
        Some(value) if value == "demonstration" => Ok(true),
        Some(_) => Err(ConfigError::Invalid {
            name: "DEMO_ENVIRONMENT",
            reason: "must be demonstration when it is set",
        }),
    }
}

fn invoice_list_pilot(vars: &HashMap<String, String>) -> Result<bool, ConfigError> {
    match optional(vars, "ZOOM_INVOICE_LIST_PILOT").as_deref() {
        None | Some("off") => Ok(false),
        Some("on") => Ok(true),
        Some(_) => Err(ConfigError::Invalid {
            name: "ZOOM_INVOICE_LIST_PILOT",
            reason: "must be on or off",
        }),
    }
}

fn is_local_database_host(host: &str) -> bool {
    matches!(host, "localhost" | "127.0.0.1" | "::1")
}

fn parse_loopback_bind(value: &str) -> Result<SocketAddr, ConfigError> {
    let address: SocketAddr = value.parse().map_err(|_| ConfigError::Invalid {
        name: "BACKEND_BIND",
        reason: "must be a loopback socket address such as 127.0.0.1:8080",
    })?;
    if address.ip().is_loopback() {
        Ok(address)
    } else {
        Err(ConfigError::Invalid {
            name: "BACKEND_BIND",
            reason: "must use a loopback address",
        })
    }
}

fn parse_port(value: &str) -> Result<u16, ConfigError> {
    value
        .parse::<u16>()
        .map_err(|_| ConfigError::Invalid {
            name: "DATABASE_PORT",
            reason: "must be a TCP port from 1 to 65535",
        })
        .and_then(|port| {
            if port == 0 {
                Err(ConfigError::Invalid {
                    name: "DATABASE_PORT",
                    reason: "must be a TCP port from 1 to 65535",
                })
            } else {
                Ok(port)
            }
        })
}

fn timeout(vars: &HashMap<String, String>, name: &'static str) -> Result<Duration, ConfigError> {
    bounded_secs(
        vars,
        name,
        DEFAULT_TIMEOUT_SECS,
        MIN_TIMEOUT_SECS,
        MAX_TIMEOUT_SECS,
    )
}

fn bounded_secs(
    vars: &HashMap<String, String>,
    name: &'static str,
    default: u64,
    min: u64,
    max: u64,
) -> Result<Duration, ConfigError> {
    Ok(Duration::from_secs(bounded_u64(
        vars, name, default, min, max,
    )?))
}

fn bounded_u32(
    vars: &HashMap<String, String>,
    name: &'static str,
    default: u32,
    min: u32,
    max: u32,
) -> Result<u32, ConfigError> {
    Ok(u32::try_from(bounded_u64(
        vars,
        name,
        u64::from(default),
        u64::from(min),
        u64::from(max),
    )?)
    .expect("bounded u32 value fits in u32"))
}

fn bounded_u64(
    vars: &HashMap<String, String>,
    name: &'static str,
    default: u64,
    min: u64,
    max: u64,
) -> Result<u64, ConfigError> {
    let Some(value) = optional(vars, name) else {
        return Ok(default);
    };
    let parsed: u64 = value.parse().map_err(|_| ConfigError::Invalid {
        name,
        reason: "must be a whole number inside the allowed range",
    })?;
    if (min..=max).contains(&parsed) {
        Ok(parsed)
    } else {
        Err(ConfigError::Invalid {
            name,
            reason: "must be a whole number inside the allowed range",
        })
    }
}

pub fn redact_secret(message: &str, secret: &str) -> String {
    if secret.is_empty() {
        return message.to_owned();
    }
    message.replace(secret, "[redacted]")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_vars() -> HashMap<String, String> {
        HashMap::from([
            ("DATABASE_HOST".to_owned(), "127.0.0.1".to_owned()),
            ("DATABASE_PORT".to_owned(), "5432".to_owned()),
            ("DATABASE_NAME".to_owned(), "zoom_accounting".to_owned()),
            ("DATABASE_USER".to_owned(), "zoom_app".to_owned()),
            ("DATABASE_PASSWORD".to_owned(), "app-secret".to_owned()),
            ("POSTGRES_ADMIN_USER".to_owned(), "zoom_admin".to_owned()),
            (
                "POSTGRES_ADMIN_PASSWORD".to_owned(),
                "admin-secret".to_owned(),
            ),
            (
                "SESSION_MAC_KEY".to_owned(),
                "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff".to_owned(),
            ),
        ])
    }

    #[test]
    fn defaults_bind_and_timeouts_and_hides_the_password() {
        let config = Config::from_map(&valid_vars()).expect("valid configuration");
        assert_eq!(config.bind, "127.0.0.1:8080".parse().unwrap());
        assert_eq!(config.connect_timeout, Duration::from_secs(3));
        assert_eq!(config.query_timeout, Duration::from_secs(3));
        assert_eq!(config.database.password(), "app-secret");
        let rendered = format!("{config:?}");
        assert!(rendered.contains("[redacted]"));
        assert!(!rendered.contains("app-secret"));
        assert!(!rendered.contains("admin-secret"));
        assert!(!rendered.contains("00112233"));
        assert!(config.cors_origins.is_empty());
        assert!(!config.demonstration);
        assert!(!config.invoice_list_pilot);
    }

    #[test]
    fn the_invoice_list_pilot_is_on_or_off() {
        for (value, expected) in [("on", Some(true)), ("off", Some(false)), ("true", None)] {
            let mut vars = valid_vars();
            vars.insert("ZOOM_INVOICE_LIST_PILOT".to_owned(), value.to_owned());
            assert_eq!(
                Config::from_map(&vars)
                    .ok()
                    .map(|config| config.invoice_list_pilot),
                expected,
                "{value}"
            );
        }
    }

    #[test]
    fn cors_requires_explicit_origins_and_the_demo_label_is_exact() {
        let mut allowed = valid_vars();
        allowed.insert(
            "CORS_ALLOWED_ORIGINS".to_owned(),
            "http://127.0.0.1:7357, https://books.example".to_owned(),
        );
        allowed.insert("DEMO_ENVIRONMENT".to_owned(), "demonstration".to_owned());
        let config = Config::from_map(&allowed).expect("explicit origins");
        assert_eq!(
            config.cors_origins,
            vec![
                "http://127.0.0.1:7357".to_owned(),
                "https://books.example".to_owned()
            ]
        );
        assert!(config.demonstration);

        let mut wildcard = valid_vars();
        wildcard.insert("CORS_ALLOWED_ORIGINS".to_owned(), "*".to_owned());
        assert!(matches!(
            Config::from_map(&wildcard),
            Err(ConfigError::Invalid {
                name: "CORS_ALLOWED_ORIGINS",
                ..
            })
        ));

        let mut mistyped = valid_vars();
        mistyped.insert("DEMO_ENVIRONMENT".to_owned(), "demo".to_owned());
        assert!(matches!(
            Config::from_map(&mistyped),
            Err(ConfigError::Invalid {
                name: "DEMO_ENVIRONMENT",
                ..
            })
        ));
    }

    #[test]
    fn missing_database_password_names_the_variable() {
        let mut vars = valid_vars();
        vars.remove("DATABASE_PASSWORD");
        let error = Config::from_map(&vars).expect_err("password is required");
        assert_eq!(error, ConfigError::Missing("DATABASE_PASSWORD"));
        assert_eq!(
            error.to_string(),
            "missing required environment variable DATABASE_PASSWORD"
        );
    }

    #[test]
    fn rejects_public_bind_and_administration_credentials() {
        let mut public_bind = valid_vars();
        public_bind.insert("BACKEND_BIND".to_owned(), "0.0.0.0:8080".to_owned());
        assert!(matches!(
            Config::from_map(&public_bind),
            Err(ConfigError::Invalid {
                name: "BACKEND_BIND",
                ..
            })
        ));

        let mut admin_user = valid_vars();
        admin_user.insert("DATABASE_USER".to_owned(), "zoom_admin".to_owned());
        assert!(matches!(
            Config::from_map(&admin_user),
            Err(ConfigError::Invalid {
                name: "DATABASE_USER",
                ..
            })
        ));

        let mut admin_password = valid_vars();
        admin_password.insert("DATABASE_PASSWORD".to_owned(), "admin-secret".to_owned());
        let error = Config::from_map(&admin_password).expect_err("admin password is rejected");
        assert!(!error.to_string().contains("admin-secret"));
    }

    #[test]
    fn redacts_a_secret_embedded_in_a_diagnostic() {
        let message = redact_secret("authentication failed for secret-value", "secret-value");
        assert_eq!(message, "authentication failed for [redacted]");
    }
}
