//! A cartridge that greets its host, passes the check its host makes when it
//! starts it, and never answers anything after that, a heartbeat least of all.

mod common;

#[tokio::main]
async fn main() {
    let (mut reader, mut writer) = common::greet("hangingcartridge").await;
    common::answer_check(&mut reader, &mut writer, |value| value).await;
    // It goes on reading, so that nothing tells its host but its silence.
    while let Ok(Some(_)) = reader.read().await {}
}
