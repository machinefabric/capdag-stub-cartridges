//! A cartridge that greets its host and ends at the check its host makes when it
//! starts it: a host finds it, and its start fails.

mod common;

#[tokio::main]
async fn main() {
    let (mut reader, mut writer) = common::greet("brokencartridge").await;
    common::answer_check(&mut reader, &mut writer, |_| {
        eprintln!("brokencartridge: a file it needs is missing");
        std::process::exit(3)
    })
    .await;
}
