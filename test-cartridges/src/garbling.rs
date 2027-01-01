//! A cartridge that greets its host and answers the check its host makes when it
//! starts it with other bytes than it was sent.

mod common;

#[tokio::main]
async fn main() {
    let (mut reader, mut writer) = common::greet("garblingcartridge").await;
    common::answer_check(&mut reader, &mut writer, |value| {
        // A CBOR value still, of the same length, and another one.
        let mut other = value;
        if let Some(last) = other.last_mut() {
            *last ^= 1;
        }
        other
    })
    .await;
    // It stays, so that what its host sees is the answer and not its end.
    while let Ok(Some(_)) = reader.read().await {}
}
