#[tokio::main]
async fn main() {
    if let Err(error) = zoom_accounting_backend::run().await {
        eprintln!("backend failed to start: {error}");
        std::process::exit(1);
    }
}
