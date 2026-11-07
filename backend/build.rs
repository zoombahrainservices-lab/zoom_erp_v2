use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

/// Everything that decides what the binary does. The build id fingerprints these files,
/// so two binaries with the same id were compiled from the same source.
const INPUTS: &[&str] = &["src", "migrations", "Cargo.toml", "Cargo.lock", "build.rs"];

fn main() {
    // sqlx::migrate! embeds the migration bytes at compile time and stable Rust does not
    // track that directory, so a stale binary could carry old bytes and old checksums.
    for input in INPUTS {
        println!("cargo:rerun-if-changed={input}");
    }
    let root = PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("manifest dir"));
    watch_git_head(&root);

    let mut files = Vec::new();
    for input in INPUTS {
        collect(&root, &root.join(input), &mut files);
    }
    files.sort();
    let mut hash = Fnv::new();
    for (relative, path) in &files {
        let bytes = std::fs::read(path).unwrap_or_default();
        hash.write(relative.as_bytes());
        hash.write(&[0]);
        hash.write(&(bytes.len() as u64).to_le_bytes());
        hash.write(&bytes);
    }
    let source = format!("{:012x}", hash.0 & 0xffff_ffff_ffff);

    let commit = git(&root, &["rev-parse", "--short=10", "HEAD"]);
    let modified = git(&root, &["status", "--porcelain", "--", "."]).map(|out| !out.is_empty());
    let version = std::env::var("CARGO_PKG_VERSION").expect("package version");
    let id = match (commit, modified) {
        (Some(commit), Some(true)) => format!("{version}+{commit}-modified-{source}"),
        (Some(commit), _) => format!("{version}+{commit}-{source}"),
        (None, _) => format!("{version}+nogit-{source}"),
    };
    println!("cargo:rustc-env=ZOOM_BUILD_ID={id}");
    println!("cargo:rustc-env=ZOOM_BUILT_AT={}", utc_now());
}

fn collect(root: &Path, path: &Path, files: &mut Vec<(String, PathBuf)>) {
    if path.is_dir() {
        if let Ok(entries) = std::fs::read_dir(path) {
            for entry in entries.flatten() {
                collect(root, &entry.path(), files);
            }
        }
    } else if path.is_file() {
        let relative = path
            .strip_prefix(root)
            .unwrap_or(path)
            .to_string_lossy()
            .replace('\\', "/");
        files.push((relative, path.to_owned()));
    }
}

/// A commit or checkout changes HEAD or the branch ref without touching the sources.
fn watch_git_head(root: &Path) {
    let Some(git_dir) = git(root, &["rev-parse", "--absolute-git-dir"]) else {
        return;
    };
    let git_dir = PathBuf::from(git_dir);
    let head = git_dir.join("HEAD");
    if head.is_file() {
        println!("cargo:rerun-if-changed={}", head.display());
    }
    if let Some(reference) = git(root, &["symbolic-ref", "-q", "HEAD"]) {
        let path = git_dir.join(reference);
        if path.is_file() {
            println!("cargo:rerun-if-changed={}", path.display());
        }
    }
}

fn git(root: &Path, args: &[&str]) -> Option<String> {
    let output = Command::new("git")
        .args(args)
        .current_dir(root)
        .output()
        .ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}

struct Fnv(u64);

impl Fnv {
    fn new() -> Self {
        Self(0xcbf2_9ce4_8422_2325)
    }

    fn write(&mut self, bytes: &[u8]) {
        for byte in bytes {
            self.0 ^= u64::from(*byte);
            self.0 = self.0.wrapping_mul(0x0000_0100_0000_01b3);
        }
    }
}

fn utc_now() -> String {
    let seconds = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0);
    let days = (seconds / 86_400) as i64;
    let time = seconds % 86_400;
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let day_of_era = z.rem_euclid(146_097);
    let year_of_era =
        (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 {
        month_index + 3
    } else {
        month_index - 9
    };
    let year = year_of_era + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
        time / 3_600,
        time % 3_600 / 60,
        time % 60
    )
}
