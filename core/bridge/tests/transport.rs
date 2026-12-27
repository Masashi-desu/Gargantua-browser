use gargantua_bridge::{
    transport::{read_frame, write_frame},
    *,
};
use gargantua_contracts::{MAX_FRAME, WEBKIT};
use gargantua_runtime::now_ms;
use serde_json::{Value, json};
use std::{
    mem::MaybeUninit,
    process::{Command, Stdio},
    ptr,
};
use uuid::Uuid;

fn frame(method: &str, p: Value) -> Vec<u8> {
    operation(method, p, None)
}

fn operation(method: &str, params: Value, key: Option<Uuid>) -> Vec<u8> {
    let id = Uuid::new_v4();
    let mut request = json!({
        "jsonrpc":"2.0", "id":id, "method":method, "params":params,
        "meta":{"protocolVersion":1,"requestId":id,"traceId":Uuid::new_v4(),
                "deadlineUnixMs":now_ms()+5000}
    });
    if let Some(key) = key {
        request["meta"]["idempotencyKey"] = json!(key);
    }
    serde_json::to_vec(&request).unwrap()
}

#[test]
fn refuses_partial_or_oversized_streams() {
    for body in [
        vec![0],
        vec![0, 0, 0, 0],
        vec![0, 0, 0, 2, 1],
        vec![255; 4],
        vec![0, 0, 0, 11],
    ] {
        assert!(read_frame(body.as_slice(), 10).is_err());
    }
    assert!(read_frame([].as_slice(), 10).unwrap().is_none());
}

#[test]
fn ffi_and_child_run_the_same_protocol() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_gargantua-core"))
        .arg("--memory")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut stdin = child.stdin.take().unwrap();
    let mut stdout = child.stdout.take().unwrap();
    let mut handle = 0;
    let mut ticket = 0;
    let mut token = 0;
    let frames = [
        frame(
            "system.hello",
            json!({"minVersion":1,"maxVersion":1,"nonce":Uuid::new_v4()}),
        ),
        frame("state.snapshot", json!({})),
        frame("database.configuration", json!({})),
        frame("unknown", json!({})),
        b"invalid".to_vec(),
    ];
    // SAFETY: the local handle and each ticket outlive their call. No returned buffer
    // is read after its matching release.
    unsafe {
        assert_eq!(ga_core_open(2, ptr::null(), 0, &mut handle), -4);
        assert_eq!(ga_core_open(1, ptr::null(), 0, &mut handle), 0);
        assert_eq!(ga_core_submit(handle, ptr::null(), 1, &mut ticket), -1);
        assert_eq!(
            ga_core_submit(handle, ptr::null(), MAX_FRAME + 1, &mut ticket),
            -1
        );
        for mut f in frames {
            write_frame(&mut stdin, &f).unwrap();
            assert_eq!(ga_core_submit(handle, f.as_ptr(), f.len(), &mut ticket), 0);
            f.fill(0);
            let mut buffer = MaybeUninit::uninit();
            assert_eq!(ga_core_drain(handle, 5000, buffer.as_mut_ptr()), 0);
            let buffer = buffer.assume_init();
            assert_eq!(ticket, buffer.ticket);
            if token != 0 {
                assert_eq!(ga_core_release(token), 0)
            }
            token = buffer.token;
            let ffi: Value =
                serde_json::from_slice(std::slice::from_raw_parts(buffer.bytes, buffer.length))
                    .unwrap();
            let ipc: Value =
                serde_json::from_slice(&read_frame(&mut stdout, MAX_FRAME).unwrap().unwrap())
                    .unwrap();
            assert_eq!(ffi["id"], ipc["id"]);
            assert_eq!(ffi["error"], ipc["error"]);
            if ffi["result"]["nonce"].is_null() {
                assert_eq!(ffi["result"], ipc["result"])
            } else {
                assert_eq!(ffi["result"]["nonce"], ipc["result"]["nonce"])
            }
        }
    }
    assert_eq!(ga_core_close(handle), 0);
    assert_eq!(ga_core_close(handle), -2);
    assert_eq!(ga_core_release(token), 0);
    assert_eq!(ga_core_release(token), -1);
    drop(stdin);
    assert!(child.wait().unwrap().success());
}

#[test]
fn abandoning_on_timeout_cannot_deliver_a_stale_reply() {
    let mut handle = 0;
    let mut ticket = 0;
    let mut reply = MaybeUninit::<CoreBuffer>::uninit();
    // SAFETY: owned input frames and output pointers are valid for each call.
    unsafe {
        assert_eq!(ga_core_open(1, ptr::null(), 0, &mut handle), 0);
        assert_eq!(ga_core_drain(handle, 0, reply.as_mut_ptr()), 1);
        let data = frame("system.status", json!({}));
        // The worker can move the packet between queues at any moment.
        for _ in 0..1024 {
            assert_eq!(
                ga_core_submit(handle, data.as_ptr(), data.len(), &mut ticket),
                0
            );
            assert_eq!(ga_core_abandon(handle, ticket), 0);
            assert_eq!(ga_core_abandon(handle, ticket), -1);
        }
        assert_eq!(
            ga_core_submit(handle, data.as_ptr(), data.len(), &mut ticket),
            0
        );
        assert_eq!(ga_core_drain(handle, 5000, reply.as_mut_ptr()), 0);
        let valid = reply.assume_init_ref();
        assert_eq!(valid.ticket, ticket);
        assert_eq!(ga_core_release(valid.token), 0);
        assert_eq!(ga_core_drain(handle, 0, reply.as_mut_ptr()), 1);
        assert_eq!(ga_core_close(handle), 0);
    }
}

#[test]
fn slow_consumers_apply_backpressure_and_close_wakes_waiters() {
    let mut handle = 0;
    let mut ticket = 0;
    let data = frame("system.status", json!({}));
    // SAFETY: valid buffers, no ownership transferred on a failed drain.
    unsafe {
        assert_eq!(ga_core_open(1, ptr::null(), 0, &mut handle), 0);
        for _ in 0..32 {
            assert_eq!(
                ga_core_submit(handle, data.as_ptr(), data.len(), &mut ticket),
                0
            );
        }
        assert_eq!(
            ga_core_submit(handle, data.as_ptr(), data.len(), &mut ticket),
            -3
        );
        assert_eq!(ga_core_abandon(handle, ticket), 0);
        assert_eq!(
            ga_core_submit(handle, data.as_ptr(), data.len(), &mut ticket),
            0
        );
        assert_eq!(ga_core_close(handle), 0);

        assert_eq!(ga_core_open(1, ptr::null(), 0, &mut handle), 0);
        let waiter = std::thread::spawn(move || {
            let mut buffer = MaybeUninit::uninit();
            ga_core_drain(handle, 3000, buffer.as_mut_ptr())
        });
        assert_eq!(ga_core_close(handle), 0);
        assert_eq!(waiter.join().unwrap(), -2);
    }
}

struct Client(u64);

impl Client {
    fn open(path: &std::path::Path) -> Self {
        let bytes = path.to_str().unwrap().as_bytes();
        let mut handle = 0;
        // SAFETY: bytes and handle are alive for the call. The worker owns the opened DB.
        unsafe {
            assert_eq!(ga_core_open(1, bytes.as_ptr(), bytes.len(), &mut handle), 0);
        }
        Self(handle)
    }

    fn call(&self, bytes: Vec<u8>) -> Value {
        let mut ticket = 0;
        let mut buffer = MaybeUninit::uninit();
        // SAFETY: input is copied during submission, a successful drain initializes
        // the output, and deserialization owns its data before the buffer is released.
        unsafe {
            assert_eq!(
                ga_core_submit(self.0, bytes.as_ptr(), bytes.len(), &mut ticket),
                0
            );
            assert_eq!(ga_core_drain(self.0, 5000, buffer.as_mut_ptr()), 0);
            let buffer = buffer.assume_init();
            let reply =
                serde_json::from_slice(std::slice::from_raw_parts(buffer.bytes, buffer.length));
            assert_eq!(ga_core_release(buffer.token), 0);
            assert_eq!(buffer.ticket, ticket);
            reply.unwrap()
        }
    }
}

impl Drop for Client {
    fn drop(&mut self) {
        assert_eq!(ga_core_close(self.0), 0);
    }
}

#[test]
fn committed_operations_survive_switching_transports_in_both_directions() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("接続先 1.sqlite3");
    let hello = || {
        frame(
            "system.hello",
            json!({"minVersion":1,"maxVersion":1,"nonce":Uuid::new_v4()}),
        )
    };
    let create = Uuid::new_v4();
    let private = Uuid::new_v4();
    let bookmark = Uuid::new_v4();
    let key = Uuid::new_v4();
    let profile = |name| {
        operation(
            "profile.create",
            json!({"name":name,"engineId":WEBKIT}),
            Some(create),
        )
    };
    let lookup = |id: Uuid| frame("operation.get", json!({"operationId":id}));
    let snapshot = || frame("state.snapshot", json!({}));
    let ffi = Client::open(&path);
    assert!(ffi.call(hello())["result"].is_object());
    let original = ffi.call(profile("資料"));
    let saved = &original["result"];
    assert!(saved["id"].is_string());
    let ephemeral = ffi.call(operation(
        "profile.create",
        json!({"name":"非公開","engineId":WEBKIT,"isEphemeral":true}),
        Some(private),
    ));
    assert_eq!(ephemeral["result"]["isEphemeral"], true);
    assert_eq!(ffi.call(lookup(private))["result"]["state"], "Committed");
    drop(ffi);

    let mut child = Command::new(env!("CARGO_BIN_EXE_gargantua-core"))
        .arg("--database")
        .arg(&path)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = child.stdout.take().unwrap();
    let mut ipc = |message: Vec<u8>| -> Value {
        write_frame(&mut input, &message).unwrap();
        let bytes = read_frame(&mut output, MAX_FRAME).unwrap().unwrap();
        let response: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(
            response["id"],
            serde_json::from_slice::<Value>(&message).unwrap()["id"]
        );
        response
    };
    assert!(ipc(hello())["result"].is_object());
    assert_eq!(ipc(lookup(private))["result"]["state"], "Unknown");
    let retry = ipc(profile("資料"));
    assert_ne!(retry["id"], original["id"]);
    assert_eq!(&retry["result"], saved);
    assert_eq!(retry["meta"]["revision"], original["meta"]["revision"]);
    assert_eq!(
        ipc(profile("別の資料"))["error"]["data"]["kind"],
        "Conflict"
    );
    let tab = ipc(frame("tab.open", json!({"profileId":saved["id"]})));
    let url = "https://example.test/document";
    let parameters = json!({"tabId":tab["result"]["id"],"url":url,"loadingState":"complete",
        "title":"資料","transition":"typed","expectedRevision":1,"navigationId":Uuid::new_v4()});
    let navigate = || operation("navigation.apply", parameters.clone(), Some(key));
    let toggle = || {
        operation(
            "bookmark.toggle",
            json!({"profileId":saved["id"],"url":url}),
            Some(bookmark),
        )
    };
    let navigation = ipc(navigate());
    assert!(navigation.get("result").is_some(), "{navigation}");
    assert_eq!(ipc(toggle())["result"]["saved"], true);
    let before = ipc(snapshot());
    drop(input);
    assert!(child.wait().unwrap().success());

    let ffi = Client::open(&path);
    assert!(ffi.call(hello())["result"].is_object());
    assert_eq!(
        ffi.call(lookup(key))["result"]["result"],
        navigation["result"]
    );
    assert_eq!(ffi.call(navigate())["result"], navigation["result"]);
    assert_eq!(ffi.call(toggle())["result"]["saved"], true);
    let after = ffi.call(snapshot());
    assert_eq!(after["meta"]["revision"], before["meta"]["revision"]);
    for entity in ["profiles", "tabs", "history", "bookmarks"] {
        assert_eq!(
            after["result"][entity].as_array().unwrap().len(),
            1,
            "{entity}"
        );
        assert_eq!(
            after["result"][entity], before["result"][entity],
            "{entity}"
        );
    }
}
