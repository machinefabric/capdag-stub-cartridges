//! What the cartridges that go wrong share: each greets its host as a sound one
//! does, so that it is found and attached, and goes wrong after.

use capdag::{
    handshake_accept, identity_cap, Cap, CapGroup, CapManifest, CapUrn, CartridgeChannel, Frame, FrameReader,
    FrameType, FrameWriter, PoolDeclarations,
};
use tokio::io::{Stdin, Stdout};

/// The manifest of the cartridge `name`, which serves the identity and
/// `cap:in="media:void";<name>;out="media:void"`.
fn manifest(name: &str) -> CapManifest {
    let own = CapUrn::from_string(&format!(r#"cap:in="media:void";{name};out="media:void""#)).expect("a cap URN");
    let cap = Cap::new(own, format!("What {name} would do"), vec![name.to_string()]);
    CapManifest::new(
        name.to_string(),
        env!("CARGO_PKG_VERSION").to_string(),
        CartridgeChannel::from_build_env(env!("MFR_CARTRIDGE_CHANNEL")),
        None,
        format!("A cartridge that goes wrong, for tests: {name}"),
        vec![CapGroup { name: name.to_string(), caps: vec![identity_cap(), cap], adapter_urns: Vec::new() }],
    )
}

/// Print the manifest, and end, when asked for it, as every cartridge does. Gives
/// it, and as it is said.
pub fn print_manifest_when_asked(name: &str) -> (CapManifest, Vec<u8>) {
    let manifest = manifest(name);
    manifest.validate().expect("the manifest is sound");
    let said = serde_json::to_vec(&manifest).expect("a manifest is JSON");
    if std::env::args().nth(1).as_deref() == Some("manifest") {
        println!("{}", String::from_utf8(said).expect("a manifest is text"));
        std::process::exit(0);
    }
    (manifest, said)
}

/// Print the manifest when asked for it; otherwise greet the host and give back
/// what the cartridge reads from and writes to it.
#[allow(dead_code)] // One of the cartridges never greets.
pub async fn greet(name: &str) -> (FrameReader<Stdin>, FrameWriter<Stdout>) {
    let (manifest, said) = print_manifest_when_asked(name);
    let caps: Vec<CapUrn> = manifest.all_caps().into_iter().map(|cap| cap.urn.clone()).collect();
    let pools = PoolDeclarations::default().declared_states(&caps);
    let mut reader = FrameReader::new(tokio::io::stdin());
    let mut writer = FrameWriter::new(tokio::io::stdout());
    handshake_accept(&mut reader, &mut writer, &said, &pools).await.expect("the host greets");
    (reader, writer)
}

/// Answer the check the host makes when it starts the cartridge: a call of the
/// identity, whose value `answer` turns into what is sent back.
#[allow(dead_code)]
pub async fn answer_check(
    reader: &mut FrameReader<Stdin>,
    writer: &mut FrameWriter<Stdout>,
    answer: impl Fn(Vec<u8>) -> Vec<u8>,
) {
    let mut call = None;
    let mut value = Vec::new();
    while let Some(frame) = reader.read().await.expect("the host speaks the protocol") {
        match frame.frame_type {
            FrameType::Req => call = Some(frame),
            FrameType::Chunk => value.extend(frame.payload.unwrap_or_default()),
            FrameType::End => break,
            _ => {}
        }
    }
    // A host that only came to see the manifest asks nothing.
    let Some(call) = call else { return };
    let answer = answer(value);
    let stream = "answer".to_string();
    let checksum = Frame::compute_checksum(&answer);
    let frames = [
        Frame::stream_start(call.id.clone(), stream.clone(), "media:".to_string(), Some(false)),
        Frame::chunk(call.id.clone(), stream.clone(), 0, answer, 0, checksum),
        Frame::stream_end(call.id.clone(), stream, 1),
        Frame::end_ok(call.id.clone(), None),
    ];
    for (seq, mut frame) in frames.into_iter().enumerate() {
        frame.routing_id = call.routing_id.clone();
        frame.seq = seq as u64;
        writer.write(&frame).await.expect("the host reads its check");
    }
}
