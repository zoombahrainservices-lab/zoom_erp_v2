use std::io::{ErrorKind, IsTerminal};
use std::process::ExitCode;

use sqlx::postgres::{PgConnectOptions, PgPoolOptions, PgSslMode};
use zoom_accounting_backend::{
    Config, ProvisionError, create_company, create_user, disable_user, grant_membership, migrate,
    revoke_membership,
};

#[tokio::main]
async fn main() -> ExitCode {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("warn")),
        )
        .init();

    let args: Vec<String> = std::env::args().skip(1).collect();
    if args
        .iter()
        .any(|arg| arg == "--password" || arg.starts_with("--password="))
    {
        eprintln!("Passwords cannot be supplied as command arguments.");
        return ExitCode::from(2);
    }
    let result = match args.first().map(String::as_str) {
        Some("migrate") if args.len() == 1 => migrate_database().await,
        Some("create-admin") => create_account(&args[1..], true).await,
        Some("create-user") => create_account(&args[1..], false).await,
        Some("create-company") => company_command(&args[1..]).await,
        Some("grant-membership") => membership_command(&args[1..]).await,
        Some("revoke-membership") => revoke_command(&args[1..]).await,
        Some("disable-user") => disable_command(&args[1..]).await,
        _ => {
            eprintln!(
                "Usage:
  zoom-accounting-admin migrate
  zoom-accounting-admin create-admin --username NAME
  zoom-accounting-admin create-user --username NAME
  zoom-accounting-admin create-company --name NAME
  zoom-accounting-admin grant-membership --username NAME --company NAME --role ROLE
  zoom-accounting-admin revoke-membership --username NAME --company NAME
  zoom-accounting-admin disable-user --username NAME

Roles: company_administrator, accountant, viewer
The password is read from a hidden prompt and is never accepted as an argument."
            );
            return ExitCode::from(2);
        }
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            eprintln!("{message}");
            ExitCode::from(1)
        }
    }
}

async fn migrate_database() -> Result<(), String> {
    let pool = pool().await?;
    migrate(&pool)
        .await
        .map_err(|error| format!("Migration failed: {error}"))?;
    println!("Migrations applied.");
    Ok(())
}

async fn create_account(args: &[String], platform_admin: bool) -> Result<(), String> {
    let username = required(args, "--username")?;
    let password = prompt_new_password()?;
    let pool = pool().await?;
    match create_user(&pool, &username, &password, platform_admin).await {
        Ok(_) => {
            println!(
                "Created {}.",
                if platform_admin {
                    "platform administrator"
                } else {
                    "user"
                }
            );
            Ok(())
        }
        Err(error) => Err(provision_message(error)),
    }
}

async fn company_command(args: &[String]) -> Result<(), String> {
    let name = required(args, "--name")?;
    let pool = pool().await?;
    create_company(&pool, &name)
        .await
        .map(|_| println!("Created company."))
        .map_err(provision_message)
}

async fn membership_command(args: &[String]) -> Result<(), String> {
    let username = required(args, "--username")?;
    let company = required(args, "--company")?;
    let role = required(args, "--role")?;
    let pool = pool().await?;
    grant_membership(&pool, &username, &company, &role)
        .await
        .map(|_| println!("Granted company membership."))
        .map_err(provision_message)
}

async fn revoke_command(args: &[String]) -> Result<(), String> {
    let username = required(args, "--username")?;
    let company = required(args, "--company")?;
    let pool = pool().await?;
    revoke_membership(&pool, &username, &company)
        .await
        .map(|_| println!("Removed company membership."))
        .map_err(provision_message)
}

async fn disable_command(args: &[String]) -> Result<(), String> {
    let username = required(args, "--username")?;
    let pool = pool().await?;
    disable_user(&pool, &username)
        .await
        .map(|_| println!("Disabled user."))
        .map_err(provision_message)
}

async fn pool() -> Result<sqlx::PgPool, String> {
    let config = Config::migrator_from_env().map_err(|error| error.to_string())?;
    let options = PgConnectOptions::new()
        .host(&config.database.host)
        .port(config.database.port)
        .username(&config.database.user)
        .password(config.database.password())
        .database(&config.database.name)
        .ssl_mode(PgSslMode::Disable);
    Ok(PgPoolOptions::new()
        .max_connections(1)
        .acquire_timeout(config.connect_timeout)
        .connect_lazy_with(options))
}

fn required(args: &[String], name: &str) -> Result<String, String> {
    let mut values = args.iter();
    while let Some(arg) = values.next() {
        if arg == name {
            let Some(value) = values.next() else {
                return Err(format!("{name} requires a value."));
            };
            if value.starts_with("--") || value.trim().is_empty() {
                return Err(format!("{name} requires a value."));
            }
            return Ok(value.clone());
        }
    }
    Err(format!("Missing {name}."))
}

fn prompt_new_password() -> Result<String, String> {
    if !std::io::stdin().is_terminal() {
        return Err("A hidden password prompt requires an interactive terminal.".to_owned());
    }
    let password = rpassword::prompt_password("Password: ").map_err(prompt_error)?;
    let confirm = rpassword::prompt_password("Confirm password: ").map_err(prompt_error)?;
    if password != confirm {
        return Err("The passwords did not match.".to_owned());
    }
    Ok(password)
}

fn prompt_error(error: std::io::Error) -> String {
    if error.kind() == ErrorKind::Unsupported {
        "A hidden password prompt requires an interactive terminal.".to_owned()
    } else {
        "Could not read the password prompt.".to_owned()
    }
}

fn provision_message(error: ProvisionError) -> String {
    match error {
        ProvisionError::InvalidUsername => {
            "Usernames must be 1-64 characters: letters, digits, dots, underscores, or hyphens."
                .to_owned()
        }
        ProvisionError::InvalidPassword => {
            "Passwords must be 12-128 characters and are never stored in readable form.".to_owned()
        }
        ProvisionError::InvalidCompany => "Company names must be 1-120 characters.".to_owned(),
        ProvisionError::InvalidRole => {
            "Role must be company_administrator, accountant, or viewer.".to_owned()
        }
        ProvisionError::NotFound => "That user or company was not found.".to_owned(),
        ProvisionError::AlreadyExists => "That record already exists.".to_owned(),
        ProvisionError::Database => "The database request failed.".to_owned(),
    }
}
