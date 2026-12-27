use gargantua_contracts::*;
use gargantua_runtime::{Runtime, now_ms};
use serde_json::{Value, json};
use uuid::Uuid;

fn request(method: &str, params: Value) -> Request {
    let id = Uuid::new_v4();
    Request {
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
    }
}
struct Device {
    core: Runtime,
    options: Value,
}
impl Device {
    fn new(key: &Value) -> Self {
        Self::open(key, None)
    }
    fn open(key: &Value, path: Option<&std::path::Path>) -> Self {
        let mut d = Self {
            core: Runtime::open(path).unwrap(),
            options: json!({
                "key":key,"deviceName":"Test phone","sections":["history","bookmarks","tabs","favorites","settings","home"]
            }),
        };
        d.call("system.hello",json!({"nonce":Uuid::new_v4(),"minVersion":1,"maxVersion":1,"requiredFeatures":["sync.v1"]}));
        if key.is_null() {
            d.options["key"] = d.call("sync.key", json!({}))["key"].clone();
        }
        d
    }
    fn call(&mut self, method: &str, p: Value) -> Value {
        self.core
            .invoke(request(method, p))
            .unwrap_or_else(|e| panic!("{method}: {e}"))
    }
    fn sync(&mut self, method: &str, params: Value) -> Value {
        let mut options = self.options.clone();
        options
            .as_object_mut()
            .unwrap()
            .extend(params.as_object().unwrap().clone());
        self.call(method, options)
    }
    fn export(&mut self) -> Value {
        self.sync("sync.export", json!({}))
    }
    fn receive(&mut self, file: &Value) -> Value {
        self.sync("sync.import", file.clone())
    }
    fn library(&mut self) -> Value {
        self.sync("sync.library", json!({}))
    }
    fn profile(&mut self) -> Value {
        self.call(
            "profile.create",
            json!({"name":"仕事","engineId":CHROMIUM,"at":123.25}),
        )
    }
    fn history(&mut self, p: &Value, url: &str, transition: &str) {
        self.call(
            "history.save",
            json!({"value":{"id":Uuid::new_v4(),"profileID":p,"url":url,
            "title":"Private title?","visitedAt":12.25,"transition":transition}}),
        );
    }
    fn bookmark(&mut self, p: &Value) -> Value {
        self.call(
            "bookmark.add",
            json!({"profileId":p,"url":"https://book.example.com","title":"本"}),
        )
    }
    fn register(&mut self, id: &str) {
        self.call("engine.registerAll",json!({"values":[{"id":id,"displayName":"Local","version":"1","capabilities":["surface.native","storage.profile-persistent"]}]}));
    }
}

#[test]
fn history_keeps_unknown_requests_local_even_when_an_engine_reports_a_link() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let id = a.profile()["id"].clone();
    let tab = a.call("tab.open", json!({"profileId":id}));
    for safety in ["requiresUserConfirmation", "prohibited", "safeGET"] {
        let mut event = json!({"tabId":tab["id"], "navigationId":Uuid::new_v4(),
           "url":format!("https://example.org/{safety}"),"loadingState":"complete",
           "replaySafety":safety,"transition":"link"});
        a.call("navigation.apply", event.clone());
        event["title"] = json!("Late title");
        event["replaySafety"] = json!("safeGET");
        let tab = a.call("navigation.apply", event);
        assert_eq!(tab["replaySafety"], safety);
    }
    assert_eq!(
        a.call("history.list", json!({"profileId":id}))
            .as_array()
            .unwrap()
            .len(),
        3
    );
    b.receive(&a.export());
    let incoming = b.call("history.list", json!({"profileId":id}));
    assert_eq!(incoming.as_array().unwrap().len(), 1);
    assert_eq!(incoming[0]["url"], "https://example.org/safeGET");
}

#[test]
fn unusual_page_titles_neither_block_sync_nor_delete_shared_links() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let id = a.profile()["id"].clone();
    let url = "https://example.org/long";
    let tab = a.call("tab.open", json!({"profileId":id,"url":url}));
    let mut link = a.bookmark(&id);
    b.receive(&a.export());
    // A page can supply up to 64 KiB locally. Bound only the portable
    // representation, including when the cutoff is inside a UTF-8 character.
    let title = format!("先頭\0{}", "猫".repeat(8000));
    a.call(
        "navigation.apply",
        json!({
            "tabId":tab["id"], "url":url, "title":title,
            "loadingState":"complete","replaySafety":"safeGET","transition":"link"
        }),
    );
    link["title"] = json!(title);
    a.call("bookmark.save", json!({"value":link}));
    a.call(
        "launcher.toggle",
        json!({"profileId":id,"url":url,"title":title}),
    );
    let export = a.export();
    b.receive(&export);
    let state = b.call("state.snapshot", json!({}));
    let tabs = b.library();
    for item in [
        &state["history"][0],
        &state["bookmarks"][0],
        &state["launcherItems"][0],
        &tabs["groups"][0]["tabs"][0],
    ] {
        let shared = item["title"].as_str().unwrap();
        assert!(shared.starts_with("先頭") && shared.ends_with("猫"));
        assert!(!shared.contains('\0') && shared.len() <= 16_384);
    }
    a.receive(&b.export());
    assert_eq!(a.export()["version"], export["version"]);
    let local = a.call("state.snapshot", json!({}));
    assert_eq!(local["bookmarks"][0]["title"], title);
    assert_eq!(local["tabs"][0]["title"], title);
}

#[test]
fn switching_to_a_color_never_publishes_the_previous_avatar() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let mut p = a.profile();
    let id = p["id"].clone();
    let image = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";
    let get = json!({"id":id});
    p["appearance"]["avatar"]["kind"] = json!("image");
    p["appearance"]["avatar"]["imageData"] = json!(image);
    a.call("profile.update", json!({"value":p}));
    b.receive(&a.export());
    assert_eq!(
        b.call("profile.get", get.clone())["appearance"]["avatar"]["imageData"],
        image
    );
    // A previous local selection may leave dormant image bytes behind.
    p["appearance"]["avatar"]["kind"] = json!("color");
    p["appearance"]["avatar"]["colorHex"] = json!("#112233");
    a.call("profile.update", json!({"value":p}));
    b.receive(&a.export());
    assert_eq!(
        b.call("profile.get", get)["appearance"]["avatar"],
        json!({"kind":"color","colorHex":"#112233"})
    );
}

#[test]
fn profile_edits_do_not_roll_back_intervening_sync_imports() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let mut profile = a.profile();
    let id = profile["id"].clone();
    b.receive(&a.export());
    let original = b.call("profile.get", json!({"id":id}));
    let mut edited = original.clone();
    edited["browserSettings"]["webKit"]["linkPreviewsEnabled"] = json!(false);
    edited["appearance"]["avatar"]["colorHex"] = json!("#112233");
    // The network cycle has applied a replica but not yet refreshed the UI.
    profile["name"] = json!("新しい名前");
    profile["browserSettings"]["webKit"]["javaScriptEnabled"] = json!(false);
    profile["appearance"]["theme"]["colors"][0] = json!("#EE1100");
    profile["settings"]["javascript"] = json!(false);
    a.call("profile.update", json!({"value":profile}));
    b.receive(&a.export());
    b.call(
        "profile.update",
        json!({"value":edited,"original":original}),
    );
    a.receive(&b.export());
    let another = b.profile();
    assert!(
        b.core
            .invoke(request(
                "profile.update",
                json!({
                    "value":edited,"original":another
                })
            ))
            .is_err()
    );
    for device in [&mut a, &mut b] {
        let row = device.call("profile.get", json!({"id":id}));
        assert_eq!(row["name"], "新しい名前");
        assert_eq!(row["browserSettings"]["webKit"]["javaScriptEnabled"], false);
        assert_eq!(
            row["browserSettings"]["webKit"]["linkPreviewsEnabled"],
            false
        );
        assert_eq!(row["appearance"]["avatar"]["colorHex"], "#112233");
        assert_eq!(row["appearance"]["theme"]["colors"][0], "#EE1100");
        assert_eq!(row["settings"]["javascript"], false);
    }
}

#[test]
fn two_providers_relay_one_lineage_no_private_or_local_state() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let mut c = Device::new(&a.options["key"]);
    b.register(WEBKIT);
    c.register(CHROMIUM);
    let mut p = a.profile();
    let id = p["id"].clone();
    p["settings"] = json!({"secret":"secret#1","javascript":false});
    p["browserSettings"] = json!({"webKit":{"javaScriptEnabled":false,"developerToolsEnabled":false},"chrome":{"imagesEnabled":false}});
    p["appearance"]["theme"]["colors"][0] = json!("#FF00FF");
    a.call("profile.update", json!({"value":p}));
    let private = a.call(
        "profile.create",
        json!({"engineId":WEBKIT,"name":"Private","isEphemeral":true}),
    );
    a.history(&private["id"], "https://secret.example.com", "link");
    a.history(&id, "https://gargantua.example/path", "typed");
    a.history(&id, "https://book.example/path?token=123", "link");
    a.history(&id, "https://example.com/post", "formSubmit");
    a.bookmark(&id);
    a.bookmark(&private["id"]);
    a.call("launcher.save",json!({"value":{"id":Uuid::new_v4(),"profileID":id,"title":"天気","url":"https://weather.example.org","sortOrder":0,"createdAt":1,"updatedAt":1,"secret":"do not transfer"}}));
    for (profile, url) in [
        (&id, "https://127.0.0.1/"),
        (&private["id"], "https://secret.example.org/"),
        (&id, "https://docs.example.com/"),
    ] {
        a.call("tab.open", json!({"profileId":profile,"url":url}));
    }
    let mut post = a.call(
        "tab.open",
        json!({"profileId":id,"url":"https://forms.example.com/","select":false}),
    );
    post["replaySafety"] = json!("prohibited");
    a.call("tab.save", json!({"value":post}));
    let file = a.export();
    let again = a.export();
    assert_eq!(file["version"], again["version"]);
    assert_ne!(file["payload"], again["payload"]);
    assert!(!file.to_string().contains("example"));
    assert!(b.receive(&file)["changed"].as_bool().unwrap());
    let status = b.call("system.status", json!({}));
    assert_eq!(b.receive(&again)["changed"], false);
    assert_eq!(status, b.call("system.status", json!({})));
    let snapshot = b.call("state.snapshot", json!({}));
    assert_eq!(snapshot["profiles"].as_array().unwrap().len(), 1);
    let recv = &snapshot["profiles"][0];
    assert_eq!(recv["preferredEngine"], WEBKIT);
    assert_eq!(recv["appearance"]["theme"]["colors"][0], "#FF00FF");
    assert_eq!(
        recv["browserSettings"]["webKit"]["javaScriptEnabled"],
        false
    );
    assert_eq!(
        recv["browserSettings"]["webKit"]["developerToolsEnabled"],
        true
    );
    assert_eq!(recv["settings"], json!({"javascript":false}));
    assert_eq!(snapshot["tabs"], json!([]));
    assert_eq!(snapshot["history"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["bookmarks"].as_array().unwrap().len(), 1);
    let tabs = b.library();
    assert_eq!(tabs["groups"][0]["tabs"].as_array().unwrap().len(), 1);
    assert_eq!(
        tabs["groups"][0]["tabs"][0]["url"],
        "https://docs.example.com/"
    );
    assert_eq!(tabs["groups"][0]["tabs"][0]["selected"], true);
    let projected = b.export();
    c.receive(&projected);
    c.receive(&file);
    assert_eq!(
        c.call("profile.get", json!({"id":id}))["preferredEngine"],
        CHROMIUM
    );
    assert_eq!(
        c.call("history.list", json!({"profileId":id}))
            .as_array()
            .unwrap()
            .len(),
        1
    );
    let favorites = c.call("launcher.list", json!({"profileId":id}));
    assert_eq!(favorites[0]["title"], "天気");
    assert!(favorites[0].get("secret").is_none());
    assert_eq!(c.library(), tabs);
    a.receive(&projected);
    assert_eq!(a.export()["version"], file["version"]);
    assert_eq!(
        a.call("profile.get", json!({"id":id}))["settings"]["secret"],
        "secret#1"
    );
}

#[test]
fn offline_edits_and_deletes_converge_even_when_a_stale_provider_returns() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let id = a.profile()["id"].clone();
    a.history(&id, "https://site.example/", "link");
    let mut item = a.bookmark(&id);
    let first = a.export();
    b.receive(&first);
    for (d, title) in [(&mut a, "A"), (&mut b, "B")] {
        item["title"] = json!(title);
        d.call("bookmark.save", json!({"value":item}));
    }
    let left = a.export();
    let right = b.export();
    b.receive(&left);
    a.receive(&right);
    let get = json!({"id":item["id"]});
    assert_eq!(
        a.call("bookmark.get", get.clone()),
        b.call("bookmark.get", get.clone())
    );
    a.call("bookmark.delete", get.clone());
    a.call("history.clear", json!({"profileId":id}));
    item["title"] = json!("stale");
    b.call("bookmark.save", json!({"value":item}));
    b.history(&id, "https://new.example/", "link");
    let offline = b.export();
    let removed = a.export();
    a.receive(&offline);
    b.receive(&removed);
    for d in [&mut a, &mut b] {
        d.receive(&first);
        d.receive(&offline);
        assert!(d.call("bookmark.get", get.clone()).is_null());
        let history = d.call("history.list", json!({"profileId":id}));
        assert_eq!(history.as_array().unwrap().len(), 1);
        assert_eq!(history[0]["url"], "https://new.example/");
    }
}

#[test]
fn encrypted_files_require_the_correct_key_filename_and_integrity_and_cannot_be_receipts() {
    let mut a = Device::new(&Value::Null);
    a.profile();
    let mut b = Device::new(&a.options["key"]);
    let mut file = a.export();
    let mut req = request("sync.key", json!({}));
    req.meta.idempotency_key = Some(Uuid::new_v4());
    assert!(b.core.invoke(req).is_err());
    let other = b.call("sync.key", json!({}));
    let mut params = b.options.clone();
    params["fileName"] = file["fileName"].clone();
    params["payload"] = file["payload"].clone();
    params["key"] = other["key"].clone();
    assert!(
        b.core
            .invoke(request("sync.import", params.clone()))
            .is_err()
    );
    params["key"] = a.options["key"].clone();
    params["fileName"] = b.sync("sync.identity", json!({}))["fileName"].clone();
    assert!(
        b.core
            .invoke(request("sync.import", params.clone()))
            .is_err()
    );
    let mut text = file["payload"].as_str().unwrap().to_owned();
    let replacement = if text.as_bytes()[50] == b'z' {
        "a"
    } else {
        "z"
    };
    text.replace_range(50..51, replacement);
    file["payload"] = json!(text);
    params["fileName"] = file["fileName"].clone();
    params["payload"] = file["payload"].clone();
    assert!(b.core.invoke(request("sync.import", params)).is_err());
    assert_eq!(b.call("profile.list", json!({})), json!([]));
    assert!(
        b.core
            .invoke(request("sync.identity", json!({"key":"G1-guess"})))
            .is_err()
    );
}

#[test]
fn home_is_staged_version_checked_and_does_not_activate_or_transfer_permissions() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let id = a.profile()["id"].clone();
    let mut params = a.options.clone();
    params["profileId"] = id.clone();
    for path in [
        "../outside.js",
        "/absolute.js",
        "d\\file.js",
        ".hidden.json",
        "token.pem",
        "INDEX.HTML",
        "a/../../b.css",
    ] {
        params["value"] = json!({"name":"Work","files":{"index.html":"aGk=",path:"aGk="}});
        assert!(
            a.core
                .invoke(request("sync.home.stage", params.clone()))
                .is_err(),
            "{path}"
        );
    }
    let home = json!({"name":"Work","files":{"index.html":"aGk=","styles/main.css":"e30="}});
    a.sync("sync.home.stage", json!({"profileId":id,"value":home}));
    b.receive(&a.export());
    let summary = b.library()["homes"][0].clone();
    assert_eq!(summary["count"], 2);
    assert_eq!(summary["local"], false);
    assert_eq!(b.sync("sync.home", summary.clone()), home);
    assert_eq!(b.call("state.snapshot", json!({}))["dashboards"], json!([]));
    let newer = json!({"name":"Newer","files":{"index.html":"bmV3"}});
    a.sync("sync.home.stage", json!({"profileId":id,"value":newer}));
    b.receive(&a.export());
    b.sync(
        "sync.home.stage",
        json!({"profileId":id,"value":home,"installedVersion":summary["version"]}),
    );
    b.sync("sync.home.stage", json!({"profileId":id,"value":home}));
    let next = b.library()["homes"][0].clone();
    assert_eq!(next["local"], false);
    assert_eq!(b.sync("sync.home", next.clone()), newer);
    let mut outdated = b.options.clone();
    outdated["profileId"] = id.clone();
    outdated["value"] = home;
    outdated["installedVersion"] = next["version"].clone();
    assert!(b.core.invoke(request("sync.home.stage", outdated)).is_err());
    b.options["sections"] = json!(["bookmarks"]);
    assert_eq!(b.library()["homes"], json!([]));
    let mut wrong = b.options.clone();
    wrong["profileId"] = id;
    wrong["version"] = summary["version"].clone();
    assert!(b.core.invoke(request("sync.home", wrong)).is_err());
}

#[test]
fn durable_identity_uses_no_plaintext_key_and_local_category_choices_are_respected() {
    let temp = tempfile::tempdir().unwrap();
    let db = temp.path().join("sync.sqlite");
    let mut a = Device::open(&Value::Null, Some(&db));
    let id = a.profile()["id"].clone();
    a.history(&id, "https://example.org/", "typed");
    a.bookmark(&id);
    let file = a.export();
    let key = a.options["key"].clone();
    drop(a);
    for entry in std::fs::read_dir(temp.path()).unwrap().flatten() {
        if entry.path().is_file() {
            let data = std::fs::read(entry.path()).unwrap();
            assert!(!String::from_utf8_lossy(&data).contains(key.as_str().unwrap()));
        }
    }
    let mut a = Device::open(&key, Some(&db));
    let mut b = Device::new(&key);
    let after = a.export();
    assert_eq!(file["fileName"], after["fileName"]);
    assert_eq!(file["version"], after["version"]);
    b.options["sections"] = json!(["bookmarks"]);
    b.receive(&after);
    assert_eq!(b.call("history.list", json!({"profileId":id})), json!([]));
    assert_eq!(
        b.call("bookmark.list", json!({"profileId":id}))
            .as_array()
            .unwrap()
            .len(),
        1
    );
    b.options["sections"] = json!(["history"]);
    b.receive(&after);
    assert_eq!(
        b.call("history.list", json!({"profileId":id}))
            .as_array()
            .unwrap()
            .len(),
        1
    );
    a.receive(&b.export());
    assert_eq!(
        a.call("bookmark.list", json!({"profileId":id}))
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn local_defaults_never_override_late_preferences_of_an_imported_profile() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    b.register(WEBKIT);
    let mut profile = a.profile();
    let id = profile["id"].clone();
    profile["browserSettings"] = json!({"webKit":{"javaScriptEnabled":false}});
    a.call("profile.update", json!({"value":profile}));
    let file = a.export();
    b.options["sections"] = json!(["tabs"]);
    b.receive(&file);
    b.options["sections"] = json!(["settings"]);
    let no_edit = b.export();
    a.receive(&no_edit);
    assert_eq!(a.export()["version"], file["version"]);
    b.receive(&file);
    let get = json!({"id":id});
    let mut on_phone = b.call("profile.get", get.clone());
    assert_eq!(on_phone["preferredEngine"], WEBKIT);
    assert_eq!(
        on_phone["browserSettings"]["webKit"]["javaScriptEnabled"],
        false
    );
    on_phone["browserSettings"]["webKit"]["linkPreviewsEnabled"] = json!(false);
    b.call("profile.update", json!({"value":on_phone}));
    a.receive(&b.export());
    let result = a.call("profile.get", get);
    assert_eq!(result["preferredEngine"], CHROMIUM);
    assert_eq!(
        result["browserSettings"]["webKit"]["linkPreviewsEnabled"],
        false
    );
}

#[test]
fn closing_sharing_and_retiring_a_profile_never_revives_other_devices_tabs() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let id = a.profile()["id"].clone();
    a.call(
        "tab.open",
        json!({"profileId":id,"url":"https://a.example.org"}),
    );
    let first = a.export();
    b.receive(&first);
    assert_eq!(b.library()["groups"].as_array().unwrap().len(), 1);
    a.options["sections"] = json!(["bookmarks"]);
    b.receive(&a.export());
    b.receive(&first);
    assert_eq!(b.library()["groups"], json!([]));
    a.options["sections"] = json!(["tabs"]);
    b.receive(&a.export());
    assert_eq!(b.library()["groups"].as_array().unwrap().len(), 1);
    let tab = b.call(
        "tab.open",
        json!({"profileId":id,"url":"https://b.example.org"}),
    );
    a.call("profile.delete", json!({"id":id}));
    b.receive(&a.export());
    b.receive(&first);
    assert_eq!(b.library()["retiredProfiles"], json!([id]));
    b.sync(
        "sync.home.stage",
        json!({"profileId":id,"value":{"name":"Local","files":{"index.html":"aGk="}}}),
    );
    assert_eq!(b.library()["homes"], json!([]));
    assert_eq!(b.library()["groups"], json!([]));
    assert_eq!(
        b.call("tab.get", json!({"id":tab["id"]}))["url"],
        "https://b.example.org"
    );
    a.receive(&b.export());
    assert_eq!(a.call("profile.list", json!({})), json!([]));
}

#[test]
fn concurrent_folder_moves_cannot_form_a_cycle_or_lose_the_child_bookmark() {
    let mut a = Device::new(&Value::Null);
    let mut b = Device::new(&a.options["key"]);
    let profile = a.profile()["id"].clone();
    let folder = |name: &str| {
        json!({"id":Uuid::new_v4(),"profileID":profile,"title":name,
        "root":"bar","sortOrder":1,"createdAt":1,"updatedAt":1})
    };
    let mut left = folder("left");
    let mut right = folder("right");
    a.call("bookmark.saveAll", json!({"values":[left,right]}));
    a.call(
        "bookmark.add",
        json!({"profileId":profile,"parentId":right["id"],"url":"https://books.example/"}),
    );
    b.receive(&a.export());
    left["parentID"] = right["id"].clone();
    right["parentID"] = left["id"].clone();
    a.call("bookmark.save", json!({"value":left}));
    b.call("bookmark.save", json!({"value":right}));
    let change_a = a.export();
    let change_b = b.export();
    a.receive(&change_b);
    b.receive(&change_a);
    b.receive(&a.export());
    a.receive(&b.export());
    let list = json!({"profileId":profile});
    let final_a = a.call("bookmark.list", list.clone());
    assert_eq!(final_a, b.call("bookmark.list", list));
    let items = final_a.as_array().unwrap();
    assert_eq!(items.len(), 3);
    assert_eq!(
        items.iter().filter(|row| row["parentID"].is_null()).count(),
        1
    );
    assert_eq!(
        items.iter().find(|row| row["url"].is_string()).unwrap()["parentID"],
        right["id"]
    );
}
