//! A sound cartridge: it serves the published cap `join-prose`, which puts pieces
//! of prose one after the other into one text file. It takes as long to greet as
//! the file `greets-after-seconds` beside it says, if there is one.

use capdag::{
    async_trait, identity_cap, ArgSource, Cap, CapArg, CapGroup, CapManifest, CapOutput, CapUrn, CartridgeChannel,
    CartridgeRuntime, DryContext, MediaUrn, Op, OpError, OpMetadata, OpResult, Request, WetContext, WET_KEY_REQUEST,
};

const PROSE: &str = "media:enc=utf8;text=prose";
const SEPARATOR: &str = "media:enc=utf8;separator";
const TEXT_FILE: &str = "media:enc=utf8;ext=txt;text=prose";
const JOIN: &str = r#"cap:concat;in="media:enc=utf8;text=prose";out="media:enc=utf8;ext=txt;text=prose""#;

#[derive(Default)]
struct Join;

fn failed(e: impl std::fmt::Display) -> OpError {
    OpError::ExecutionFailed(e.to_string())
}

#[async_trait]
impl Op<()> for Join {
    async fn perform(&self, _dry: &mut DryContext, wet: &mut WetContext) -> OpResult<()> {
        let request = wet.get_required::<Request>(WET_KEY_REQUEST).map_err(failed)?;
        let mut input = request.take_input().map_err(failed)?;
        let separator_urn = MediaUrn::from_string(SEPARATOR).map_err(failed)?;
        let mut separator = "\n\n".to_string();
        let mut pieces = Vec::new();
        while let Some(stream) = input.recv().await {
            let stream = stream.map_err(failed)?;
            let given = MediaUrn::from_string(stream.media_urn()).map_err(failed)?;
            if given.is_equivalent(&separator_urn) {
                separator = String::from_utf8(stream.collect_bytes().await.map_err(failed)?).map_err(failed)?;
                continue;
            }
            for (piece, _) in stream.collect_items().await.map_err(failed)? {
                pieces.push(String::from_utf8(piece).map_err(failed)?);
            }
        }
        let said: Vec<&str> =
            pieces.iter().filter(|piece| !piece.trim().is_empty()).map(|piece| piece.trim_matches(['\n', '\r'])).collect();
        if said.is_empty() {
            return Err(failed("there is no text to join"));
        }
        let output = request.output();
        output.start(false, None).map_err(failed)?;
        output.emit_cbor(&ciborium::Value::Text(format!("{}\n", said.join(&separator)))).await.map_err(failed)
    }

    fn metadata(&self) -> OpMetadata {
        OpMetadata::builder("Join").description("Pieces of prose as one text file").build()
    }
}

fn manifest() -> CapManifest {
    let urn = CapUrn::from_string(JOIN).expect("a cap URN");
    let mut cap = Cap::new(urn, "Join Prose".to_string(), vec!["join-prose".to_string()]);
    let mut pieces = CapArg::with_description(
        PROSE,
        "input",
        true,
        vec![ArgSource::Stdin { stdin: PROSE.to_string() }],
        "The pieces of prose to join, in order".to_string(),
    );
    pieces.is_sequence = true;
    cap.add_arg(pieces);
    let mut separator = CapArg::with_description(
        SEPARATOR,
        "separator",
        false,
        vec![ArgSource::CliFlag { cli_flag: "--separator".to_string() }],
        "What to put between two pieces".to_string(),
    );
    separator.default_value = Some(serde_json::json!("\n\n"));
    cap.add_arg(separator);
    cap.add_output(CapOutput::new(TEXT_FILE, "output", "All the pieces, as one text file"));
    CapManifest::new(
        "workingcartridge".to_string(),
        env!("CARGO_PKG_VERSION").to_string(),
        CartridgeChannel::from_build_env(env!("MFR_CARTRIDGE_CHANNEL")),
        None,
        "A cartridge that works, for tests".to_string(),
        vec![CapGroup { name: "working".to_string(), caps: vec![identity_cap(), cap], adapter_urns: Vec::new() }],
    )
}

#[tokio::main]
async fn main() {
    let beside = std::env::current_exe().expect("where it is").with_file_name("greets-after-seconds");
    if let Ok(seconds) = std::fs::read_to_string(beside) {
        tokio::time::sleep(std::time::Duration::from_secs(seconds.trim().parse().expect("a number of seconds"))).await;
    }
    let mut runtime = CartridgeRuntime::with_manifest(manifest());
    runtime.register_op_type::<Join>(JOIN);
    if let Err(e) = runtime.run().await {
        eprintln!("workingcartridge: {e}");
        std::process::exit(1);
    }
}
