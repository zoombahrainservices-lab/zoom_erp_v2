fn main() {
    // sqlx::migrate! embeds the migration bytes at compile time and stable Rust does not
    // track that directory, so a stale binary could carry old bytes and old checksums.
    println!("cargo:rerun-if-changed=migrations");
}
