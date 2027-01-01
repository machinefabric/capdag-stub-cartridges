//! A cartridge that never greets its host: it starts, and reads what it is sent,
//! and says nothing at all.

mod common;

#[tokio::main]
async fn main() {
    common::print_manifest_when_asked("silentcartridge");
    let mut nothing = tokio::io::stdin();
    let _ = tokio::io::copy(&mut nothing, &mut tokio::io::sink()).await;
    // Its host has let go of it, and will stop it.
    std::future::pending::<()>().await;
}
