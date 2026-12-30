//! Build-time data for the iOS and Android test bundles only. Exercise the
//! desktop runtime here so mobile binaries never need a host or a test bypass.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use gargantua_contracts::{CHROMIUM, Metadata, Request, VERSION};
use gargantua_runtime::{Runtime, now_ms};
use serde_json::{Value, json};
use std::{fs, path::Path};
use uuid::Uuid;

fn replica(path: Option<&Path>) -> impl FnMut(&str, Value) -> Value {
    let mut core = Runtime::open(path).unwrap();
    let mut call = move |method: &str, params| {
        let id = Uuid::new_v4();
        core.invoke(Request {
            jsonrpc: "2.0".into(),
            id,
            method: method.into(),
            params,
            meta: Metadata {
                protocol_version: VERSION,
                request_id: id,
                trace_id: Uuid::new_v4(),
                deadline_unix_ms: now_ms() + 30000,
                idempotency_key: None,
            },
        })
        .unwrap_or_else(|err| panic!("{method}: {err}"))
    };
    call(
        "system.hello",
        json!({"nonce":Uuid::new_v4(),"minVersion":1,"maxVersion":1,"requiredFeatures":["sync.pair.v2"]}),
    );
    call
}

fn main() {
    let destination = std::env::args_os().nth(1).expect("test resource directory");
    let folder = tempfile::tempdir().unwrap();
    let db = folder.path().join("pending.db");
    let mut pc = replica(None);
    let mut phone = replica(Some(&db));
    let key = pc("sync.key", json!({}))["key"].clone();
    let qr = pc("sync.key.qr", json!({"key":key}));
    let mobile = phone(
        "sync.key.join",
        json!({"code":qr["code"],"deviceName":"Phone"}),
    );
    let mut request =
        phone("sync.pair.status", json!({"key":mobile["key"]}))["client"]["request"].clone();
    drop(phone);
    request["key"] = key.clone();
    let pending = pc("sync.pair.receive", request)["pending"].clone();
    assert_eq!(pending["code"], mobile["code"]);
    let approve = json!({"key":key,"device":pending["id"],"code":pending["code"]});
    let approval = pc("sync.pair.approve", approve.clone())["posts"][0].clone();
    let id = pc("profile.create", json!({"name":"Mac","engineId":CHROMIUM}))["id"].clone();
    pc(
        "profile.create",
        json!({"name":"Private","engineId":CHROMIUM,"isEphemeral":true}),
    );
    let url = "https://example.org/mobile";
    for method in ["tab.open", "launcher.toggle", "bookmark.add"] {
        pc(method, json!({"profileId":id,"url":url}));
    }
    let params = json!({"key":key,"link":pending["id"],"deviceName":"Test PC","sections":["tabs","favorites","bookmarks"]});
    let initial = pc("sync.export", params.clone());
    let mut profile = pc("profile.get", json!({"id":id}));
    profile["name"] = json!("更新後");
    pc("profile.update", json!({"value":profile}));
    let updated = pc("sync.export", params.clone());
    pc(
        "sync.files.configure",
        json!({"key":key,"deviceName":"Test PC","enabled":true}),
    );
    let mut exchange = params;
    exchange["files"] = json!([]);
    let card = pc("sync.files.exchange", exchange);
    let revoked = pc("sync.pair.revoke", approve)["posts"][0].clone();
    let fixture = json!({
        "database": STANDARD.encode(fs::read(db).unwrap()),
        "key":mobile["key"],"profile":id, "approval":approval,
        "initial":initial, "updated":updated, "card":card,"revoked":revoked
    });
    fs::create_dir_all(&destination).unwrap();
    fs::write(
        Path::new(&destination).join("mobile-sync.json"),
        serde_json::to_vec(&fixture).unwrap(),
    )
    .unwrap();
}
