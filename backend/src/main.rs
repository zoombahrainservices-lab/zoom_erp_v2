#[tokio::main]
async fn main() {
    if std::env::args().nth(1).as_deref() == Some("--version") {
        println!("{}", zoom_accounting_backend::version_line());
        return;
    }
    if let Err(error) = zoom_accounting_backend::run().await {
        eprintln!("backend failed to start: {error}");
        std::process::exit(1);
    }
}
