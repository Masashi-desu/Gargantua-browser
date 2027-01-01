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
fn hello(rt: &mut Runtime) {
    let nonce = Uuid::new_v4();
    let v = rt
        .invoke(request(
            "system.hello",
            json!({"minVersion":1,"maxVersion":2,"nonce":nonce,"requiredFeatures":["browser.v1"]}),
        ))
        .unwrap();
    assert_eq!(v["nonce"], json!(nonce));
}
fn call(rt: &mut Runtime, method: &str, params: Value) -> Value {
    rt.invoke(request(method, params))
        .unwrap_or_else(|e| panic!("{method}: {e}"))
}
fn engine(id: &str) -> Value {
    json!({"id":id,"displayName":"Engine","version":"1","capabilities":["surface.native","storage.ephemeral","storage.profile-persistent"]})
}
fn setup() -> (Runtime, Value, Value) {
    let mut rt = Runtime::open(None).unwrap();
    hello(&mut rt);
    call(
        &mut rt,
        "engine.registerAll",
        json!({"values":[engine(WEBKIT),engine(CHROMIUM)]}),
    );
    let profile = call(
        &mut rt,
        "profile.create",
        json!({"name":"Work","engineId":WEBKIT}),
    );
    let tab = call(
        &mut rt,
        "tab.open",
        json!({"profileId":profile["id"],"url":"https://example.test/a"}),
    );
    (rt, profile, tab)
}

#[test]
fn protocol_gate_and_deadline() {
    let mut rt = Runtime::open(None).unwrap();
    let bad = request(
        "system.hello",
        json!({"minVersion":2,"maxVersion":2,"nonce":Uuid::new_v4()}),
    );
    assert_eq!(rt.invoke(bad).unwrap_err().kind, "Incompatible");
    assert!(rt.invoke(request("state.snapshot", json!({}))).is_err());
    hello(&mut rt);
    let mut expired = request(
        "profile.create",
        json!({"name":"expired","engineId":WEBKIT}),
    );
    expired.meta.deadline_unix_ms = 1;
    assert_eq!(rt.invoke(expired).unwrap_err().kind, "DeadlineExceeded");
    assert_eq!(call(&mut rt, "profile.list", json!({})), json!([]));
    let invalid: Value = serde_json::from_slice(&rt.dispatch(b"not json")).unwrap();
    assert_eq!(invalid["error"]["code"], -32700);
}

#[test]
fn atomic_navigation_recovery_and_receipt_conflict() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("core.db");
    let mut rt = Runtime::open(Some(&path)).unwrap();
    hello(&mut rt);
    let profile = call(
        &mut rt,
        "profile.create",
        json!({"name":"My profile","engineId":WEBKIT}),
    );
    let tab = call(&mut rt, "tab.open", json!({"profileId":profile["id"]}));
    let mut req = request(
        "navigation.apply",
        json!({"tabId":tab["id"],"url":"https://example.test/","loadingState":"complete","title":"Loaded","transition":"typed","expectedRevision":1,"navigationId":Uuid::new_v4()}),
    );
    let key = Uuid::new_v4();
    req.meta.idempotency_key = Some(key);
    let commit = rt.invoke(req.clone()).unwrap();
    drop(rt);
    let mut rt = Runtime::open(Some(&path)).unwrap();
    hello(&mut rt);
    assert_eq!(
        call(&mut rt, "operation.get", json!({"operationId":key}))["result"],
        commit
    );
    assert_eq!(rt.invoke(req.clone()).unwrap(), commit);
    req.params["title"] = json!("rebound");
    assert_eq!(rt.invoke(req).unwrap_err().kind, "Conflict");
    let snapshot = call(&mut rt, "state.snapshot", json!({}));
    assert_eq!(snapshot["tabs"][0]["title"], "Loaded");
    assert_eq!(snapshot["history"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["tabs"][0]["revision"], 2);
    let mut visit = snapshot["history"][0].clone();
    visit["profileID"] = json!(Uuid::new_v4());
    let bad = request(
        "navigation.apply",
        json!({"tabId":tab["id"],"url":"https://other.test","loadingState":"complete","historyEntry":visit}),
    );
    assert!(rt.invoke(bad).is_err());
    assert_eq!(call(&mut rt, "state.snapshot", json!({})), snapshot);
}
#[test]
fn surfaces_and_document_generation_discard_stale_completions() {
    let (mut rt, profile, tab) = setup();
    let bind = json!({"tabId":tab["id"],"profileId":profile["id"],"engineId":WEBKIT});
    let mut event = call(&mut rt, "session.bind", bind.clone());
    event["navigationId"] = json!(Uuid::new_v4());
    event["eventSequence"] = json!(1);
    call(&mut rt, "session.begin", event.clone());
    event["eventSequence"] = json!(2);
    event["url"] = json!("https://example.test/b");
    event["loadingState"] = json!("complete");
    call(&mut rt, "session.event", event.clone());
    assert_eq!(
        rt.invoke(request("session.event", event.clone()))
            .unwrap_err()
            .kind,
        "StaleContext"
    );
    let next = call(&mut rt, "surface.acquire", event.clone());
    event["eventSequence"] = json!(3);
    assert_eq!(
        rt.invoke(request("session.event", event.clone()))
            .unwrap_err()
            .kind,
        "StaleContext"
    );
    event["surfaceGeneration"] = next["surfaceGeneration"].clone();
    call(&mut rt, "session.event", event.clone());
    call(&mut rt, "session.bind", bind);
    assert_eq!(
        rt.invoke(request("session.event", event)).unwrap_err().kind,
        "StaleContext"
    );
    assert_eq!(
        call(&mut rt, "history.list", json!({"profileId":profile["id"]}))
            .as_array()
            .unwrap()
            .len(),
        1
    );
}
#[test]
fn switching_checks_revision_even_for_the_same_url_and_timestamp() {
    let (mut rt, _, tab) = setup();
    let args = json!({"tabId":tab["id"],"targetEngineId":CHROMIUM});
    let plan = call(&mut rt, "switch.prepare", args.clone());
    let mut update = json!({"tabId":tab["id"],"url":tab["url"],"at":tab["updatedAt"],"loadingState":"complete","replaySafety":"prohibited"});
    call(&mut rt, "navigation.apply", update.clone());
    assert_eq!(
        rt.invoke(request("switch.commit", json!({"plan":plan})))
            .unwrap_err()
            .kind,
        "StaleEngineSwitch"
    );
    assert_eq!(
        rt.invoke(request("switch.prepare", args.clone()))
            .unwrap_err()
            .kind,
        "UnsafeNavigationReplay"
    );
    update["replaySafety"] = json!("safeGET");
    call(&mut rt, "navigation.apply", update);
    let plan = call(&mut rt, "switch.prepare", args);
    let commit = call(&mut rt, "switch.commit", json!({"plan":plan}));
    assert_eq!(commit["engineID"], CHROMIUM);
}
#[test]
fn private_grants_history_and_tabs_disappear_together() {
    let (mut rt, _, _) = setup();
    let p = call(
        &mut rt,
        "profile.create",
        json!({"name":"Private","engineId":WEBKIT,"isEphemeral":true}),
    );
    let tab = call(&mut rt, "tab.open", json!({"profileId":p["id"]}));
    call(
        &mut rt,
        "navigation.apply",
        json!({"tabId":tab["id"],"url":"https://private.test","loadingState":"complete","transition":"link"}),
    );
    call(
        &mut rt,
        "permission.save",
        json!({"value":{"id":Uuid::new_v4(),"profileID":p["id"],"decision":"allow","scope":"tabs.read",
        "subject":{"user":{"_0":"a"}},"resource":{"profile":{"_0":p["id"]}},"grantedBy":{"user":{"_0":"a"}},"createdAt":0}}),
    );
    call(&mut rt, "profile.delete", json!({"id":p["id"]}));
    let snapshot = call(&mut rt, "state.snapshot", json!({}));
    assert_eq!(snapshot["tabs"].as_array().unwrap().len(), 1);
    assert_eq!(snapshot["history"], json!([]));
    assert_eq!(snapshot["permissions"], json!([]));
}

#[test]
fn clearing_history_retires_only_the_affected_receipts() {
    let (mut rt, profile, tab) = setup();
    let mut create = request(
        "profile.create",
        json!({"name":"Personal","engineId":WEBKIT}),
    );
    create.meta.idempotency_key = Some(Uuid::new_v4());
    let another = rt.invoke(create.clone()).unwrap();
    let mut open = request("tab.open", json!({"profileId":profile["id"]}));
    open.meta.idempotency_key = Some(Uuid::new_v4());
    let other_tab = rt.invoke(open.clone()).unwrap();

    let mut event = call(
        &mut rt,
        "session.bind",
        json!({"tabId":tab["id"],"engineId":WEBKIT,"profileId":profile["id"]}),
    );
    event["eventSequence"] = json!(1);
    event["navigationId"] = json!(Uuid::new_v4());
    call(&mut rt, "session.begin", event.clone());
    event["eventSequence"] = json!(2);
    event["url"] = json!("https://forgotten.test/");
    event["title"] = json!("Before");
    event["loadingState"] = json!("complete");
    event["sharedResources"] = json!(["untrusted"]);
    let mut completed = request("session.event", event.clone());
    let receipt = Uuid::new_v4();
    completed.meta.idempotency_key = Some(receipt);
    let visit = rt.invoke(completed.clone()).unwrap();
    assert_eq!(visit["sharedResources"], json!([]));
    assert_eq!(
        call(&mut rt, "operation.get", json!({"operationId":receipt}))["result"],
        visit
    );
    let scoped = call(&mut rt, "state.window", json!({"profileId":another["id"]}));
    assert!(!scoped.to_string().contains("forgotten.test"));
    assert_eq!(scoped["tabs"], json!([]));

    call(&mut rt, "history.clear", json!({"profileId":profile["id"]}));
    assert_eq!(
        call(&mut rt, "operation.get", json!({"operationId":receipt})),
        json!({"state":"Unknown"})
    );
    assert_eq!(rt.invoke(completed).unwrap_err().kind, "Retired");
    event["title"] = json!("Late notification");
    event["eventSequence"] = json!(3);
    let mut forged = event.clone();
    forged["profileId"] = another["id"].clone();
    assert!(rt.invoke(request("session.event", forged)).is_err());
    let result = call(&mut rt, "session.event", event.clone());
    assert_eq!(result["title"], "Late notification");
    assert_eq!(
        call(&mut rt, "history.list", json!({"profileId":profile["id"]})),
        json!([])
    );
    event["eventSequence"] = json!(4);
    assert!(rt.invoke(request("session.begin", event)).is_err());
    assert_eq!(rt.invoke(open.clone()).unwrap(), other_tab);
    call(&mut rt, "profile.delete", json!({"id":profile["id"]}));
    assert_eq!(rt.invoke(open).unwrap_err().kind, "Retired");
    assert_eq!(rt.invoke(create).unwrap(), another);
}

#[test]
fn no_automatic_routes_across_private_boundaries() {
    let (mut rt, normal, _) = setup();
    let private = call(
        &mut rt,
        "profile.create",
        json!({"name":"Private","engineId":WEBKIT,"isEphemeral":true}),
    );
    let rule = |profile: &Value, host: &str| {
        json!({"enableRouting":true,"value":{
        "id":Uuid::new_v4(),"profileID":profile["id"],"priority":42,
        "pattern":{"host":{"_0":host,"includeSubdomains":false}},
        "isEnabled":true,"wasExplicitlyApproved":true,"createdAt":1,"updatedAt":1}})
    };
    call(&mut rt, "rule.save", rule(&normal, "work.test"));
    call(&mut rt, "rule.save", rule(&private, "private.test"));
    let address = json!({"receiverId":normal["id"],"url":"https://work.test/path"});
    let opened = call(&mut rt, "route.open", address.clone());
    assert_eq!(opened["tab"]["profileID"], normal["id"]);
    assert_eq!(opened["tab"]["url"], address["url"]);
    let other = json!({"receiverId":private["id"],"url":"https://work.test/path"});
    assert!(rt.invoke(request("route.open", other)).is_err());
    for (current, host) in [(&normal, "private.test"), (&private, "work.test")] {
        let outcome = call(
            &mut rt,
            "route.resolve",
            json!({"url":format!("https://{host}/"),
            "currentProfileId":current["id"]}),
        );
        assert_eq!(outcome["resolved"]["profileID"], current["id"]);
        assert_eq!(outcome["resolved"]["matchedRuleID"], Value::Null);
    }
    let external = call(
        &mut rt,
        "route.resolve",
        json!({"url":"https://work.test/","rules":[]}),
    );
    assert_eq!(external["resolved"]["profileID"], normal["id"]);
    assert!(
        !call(
            &mut rt,
            "route.resolve",
            json!({"url":"https://private.test/"})
        )
        .to_string()
        .contains(private["id"].as_str().unwrap())
    );
}

#[test]
fn policy_authority_uses_stored_grants_and_its_own_clock() {
    let (mut rt, profile, _) = setup();
    let subject = json!({"user":{"_0":"reader"}});
    let resource = json!({"profile":{"_0":profile["id"]}});
    let mut grant = json!({"id":Uuid::new_v4(),"profileID":profile["id"],"decision":"allow","scope":"*",
        "subject":subject,"resource":resource,"grantedBy":subject,"createdAt":0});
    let mut check = json!({"profileId":profile["id"],"subject":subject,"resource":resource,
        "scope":"tabs.read","grants":[grant],"at":1});
    assert!(call(&mut rt, "policy.evaluate", check.clone())["allowed"].is_null());
    grant["expiresAt"] = json!(100);
    call(&mut rt, "permission.save", json!({"value":grant}));
    assert!(call(&mut rt, "policy.evaluate", check.clone())["allowed"].is_null());
    grant["expiresAt"] = Value::Null;
    call(&mut rt, "permission.save", json!({"value":grant}));
    assert!(call(&mut rt, "policy.evaluate", check.clone())["allowed"].is_object());
    check["scope"] = json!("future.scope");
    assert!(call(&mut rt, "policy.evaluate", check)["allowed"].is_null());
}

#[test]
fn choices_are_ordered_single_use_and_never_authorize_new_profiles() {
    let (mut rt, profile, _) = setup();
    let receiver = &profile["id"];
    let pending = |url: &str| json!({"url":url,"receiverId":receiver});
    let first = call(
        &mut rt,
        "route.open",
        pending("https://work.test/secret?a=1"),
    );
    let second = call(&mut rt, "route.request", pending("https://personal.test/"));
    assert!(!first.to_string().contains("secret"));
    assert_eq!(first["pending"]["origin"], "https://work.test");
    assert_eq!(
        call(&mut rt, "route.pending", json!({"receiverId":receiver})),
        first["pending"]
    );
    let choose = |choice: &Value, id: &Value| {
        json!({"receiverId":receiver,"id":choice["pending"]["id"],
        "profileId":id,"url":"https://untrusted.test","engineId":WEBKIT})
    };
    assert!(
        rt.invoke(request("route.choose", choose(&second, receiver)))
            .is_err()
    );
    let new = call(
        &mut rt,
        "profile.create",
        json!({"name":"New","engineId":WEBKIT}),
    );
    assert!(
        rt.invoke(request("route.choose", choose(&first, &new["id"])))
            .is_err()
    );
    let result = call(&mut rt, "route.choose", choose(&first, receiver));
    assert_eq!(result["tab"]["url"], "https://work.test/secret?a=1");
    assert!(
        rt.invoke(request("route.choose", choose(&first, receiver)))
            .is_err()
    );
    call(&mut rt, "route.cancel", choose(&second, receiver));
    assert!(
        rt.invoke(request("route.choose", choose(&second, receiver)))
            .is_err()
    );
    let third = call(&mut rt, "route.request", pending("https://work.test/"));
    call(&mut rt, "profile.delete", json!({"id":new["id"]}));
    assert!(
        rt.invoke(request("route.choose", choose(&third, &new["id"])))
            .is_err()
    );
    assert_eq!(
        call(&mut rt, "state.window", json!({"profileId":receiver}))["tabs"]
            .as_array()
            .unwrap()
            .len(),
        2
    );
}

fn media_context(rt: &mut Runtime, profile: &Value, tab: &Value) -> Value {
    let mut context = call(
        rt,
        "session.bind",
        json!({"profileId":profile["id"],"tabId":tab["id"],"engineId":WEBKIT}),
    );
    context["navigationId"] = json!(Uuid::new_v4());
    context["eventSequence"] = json!(1);
    call(rt, "session.begin", context.clone());
    context["eventSequence"] = json!(2);
    context["url"] = json!("https://camera.test:9443/live?secret=abc");
    context["loadingState"] = json!("interactive");
    call(rt, "session.event", context.clone());
    context["origin"] = json!("https://camera.test:9443");
    context["scopes"] = json!(["media.camera"]);
    context
}

#[test]
fn live_media_grants_are_scoped_rechecked_and_consumed_once() {
    let (mut rt, profile, tab) = setup();
    let mut context = media_context(&mut rt, &profile, &tab);
    let mut spoof = context.clone();
    spoof["origin"] = json!("https://camera.test");
    assert!(rt.invoke(request("session.media.request", spoof)).is_err());
    let prompt = call(&mut rt, "session.media.request", context.clone());
    context["promptId"] = prompt["promptId"].clone();
    context["approved"] = json!(true);
    let mut resolve = request("session.media.resolve", context.clone());
    let key = Uuid::new_v4();
    resolve.meta.idempotency_key = Some(key);
    let issued = rt.invoke(resolve.clone()).unwrap();
    assert_eq!(
        call(&mut rt, "operation.get", json!({"operationId":key})),
        json!({"state":"Unknown"})
    );
    assert!(rt.invoke(resolve).is_err());
    context["grantRef"] = issued["grantRef"].clone();
    let mut altered = context.clone();
    altered["scopes"] = json!(["media.microphone"]);
    assert!(
        rt.invoke(request("session.media.consume", altered))
            .is_err()
    );
    let mut consume = request("session.media.consume", context.clone());
    consume.meta.idempotency_key = Some(key);
    assert_eq!(rt.invoke(consume.clone()).unwrap()["allowed"], true);
    assert!(rt.invoke(consume).is_err());
    let audit = call(
        &mut rt,
        "audit.list",
        json!({"query":{"profileID":profile["id"]}}),
    );
    assert_eq!(audit.as_array().unwrap().len(), 2);
    for confidential in [
        "secret",
        "camera.test",
        issued["grantRef"].as_str().unwrap(),
    ] {
        assert!(!audit.to_string().contains(confidential));
    }
    let second = call(&mut rt, "session.media.request", context.clone());
    context["promptId"] = second["promptId"].clone();
    let deny = json!({"id":Uuid::new_v4(),"profileID":profile["id"],"scope":"media.camera",
        "subject":{"user":{"_0":"local-owner"}},"decision":"deny","grantedBy":{"user":{"_0":"local-owner"}},
        "resource":{"host":{"_0":"https://camera.test:9443"}},"createdAt":0});
    call(&mut rt, "permission.save", json!({"value":deny}));
    assert_eq!(
        call(&mut rt, "session.media.resolve", context)["denied"],
        true
    );
}

#[test]
fn detached_surfaces_cannot_approve_or_request_media() {
    let (mut rt, profile, tab) = setup();
    let mut context = media_context(&mut rt, &profile, &tab);
    let prompt = call(&mut rt, "session.media.request", context.clone());
    let detached = call(&mut rt, "surface.detach", context.clone());
    assert_eq!(detached["attached"], false);
    context["surfaceGeneration"] = detached["surfaceGeneration"].clone();
    assert!(
        rt.invoke(request("session.media.request", context.clone()))
            .is_err()
    );
    let acquired = call(&mut rt, "surface.acquire", context.clone());
    assert_eq!(acquired["attached"], true);
    context["surfaceGeneration"] = acquired["surfaceGeneration"].clone();
    context["promptId"] = prompt["promptId"].clone();
    context["approved"] = json!(true);
    assert!(
        rt.invoke(request("session.media.resolve", context.clone()))
            .is_err()
    );
    assert_ne!(
        call(&mut rt, "session.media.request", context)["promptId"],
        prompt["promptId"]
    );
}

#[test]
fn tab_changes_and_navigation_retire_unanswered_prompts() {
    let (mut rt, profile, tab) = setup();
    let mut context = media_context(&mut rt, &profile, &tab);
    let prompt = call(&mut rt, "session.media.request", context.clone());
    context["promptId"] = prompt["promptId"].clone();
    context["approved"] = json!(true);
    let other = call(&mut rt, "tab.open", json!({"profileId":profile["id"]}));
    call(&mut rt, "tab.close", json!({"tabId":other["id"]}));
    assert!(
        rt.invoke(request("session.media.resolve", context.clone()))
            .is_err()
    );
    let prompt = call(&mut rt, "session.media.request", context.clone());
    context["promptId"] = prompt["promptId"].clone();
    let mut next = context.clone();
    next["navigationId"] = json!(Uuid::new_v4());
    next["eventSequence"] = json!(3);
    call(&mut rt, "session.begin", next.clone());
    assert!(
        rt.invoke(request("session.media.resolve", context))
            .is_err()
    );
    assert!(rt.invoke(request("session.media.request", next)).is_err());
}

#[test]
fn state_only_connections_must_not_claim_an_engine_is_available() {
    let mut rt = Runtime::open(None).unwrap();
    hello(&mut rt);
    let profile = call(
        &mut rt,
        "profile.create",
        json!({"name":"Offline","engineId":WEBKIT}),
    );
    let open = json!({"profileId":profile["id"],"requireAvailable":true});
    assert_eq!(
        rt.invoke(request("tab.open", open)).unwrap_err().kind,
        "Unavailable"
    );
    let state = call(&mut rt, "state.snapshot", json!({}));
    assert_eq!(state["windows"], json!([]));
    assert_eq!(state["tabs"], json!([]));
    let tab = call(&mut rt, "tab.open", json!({"profileId":profile["id"]}));
    assert!(tab["id"].is_string());
}

#[test]
fn an_empty_engine_registry_cannot_authorize_new_live_work() {
    let (mut rt, profile, tab) = setup();
    let open = json!({"profileId":profile["id"],"requireAvailable":true});
    let bind = json!({"tabId":tab["id"],"profileId":profile["id"],"engineId":WEBKIT});
    let switch = json!({"tabId":tab["id"],"targetEngineId":CHROMIUM});
    let old = call(&mut rt, "session.bind", bind.clone());
    call(&mut rt, "engine.registerAll", json!({"values":[]}));
    let before = call(&mut rt, "state.snapshot", json!({}));
    assert_eq!(before["engines"], json!([]));
    for (method, params) in [
        ("tab.open", open.clone()),
        ("session.bind", bind.clone()),
        ("switch.prepare", switch),
    ] {
        assert_eq!(
            rt.invoke(request(method, params)).unwrap_err().kind,
            "Unavailable",
            "{method}"
        );
    }
    assert_eq!(call(&mut rt, "state.snapshot", json!({})), before);
    call(&mut rt, "engine.register", json!({"value":engine(WEBKIT)}));
    let fresh = call(&mut rt, "session.bind", bind);
    assert_ne!(fresh["sessionId"], old["sessionId"]);
    assert!(call(&mut rt, "tab.open", open)["id"].is_string());
}

#[test]
fn provider_update_revokes_surfaces_prompts_and_pending_switches() {
    let (mut rt, profile, tab) = setup();
    let mut event = media_context(&mut rt, &profile, &tab);
    event["eventSequence"] = json!(3);
    event["loadingState"] = json!("complete");
    event["replaySafety"] = json!("safeGET");
    call(&mut rt, "session.event", event.clone());
    let plan = call(
        &mut rt,
        "switch.prepare",
        json!({"tabId":tab["id"],"targetEngineId":CHROMIUM}),
    );
    let prompt = call(&mut rt, "session.media.request", event.clone());
    call(&mut rt, "engine.register", json!({"value":engine(WEBKIT)}));
    let mut next = engine(WEBKIT);
    next["version"] = json!("2");
    call(&mut rt, "engine.register", json!({"value":next}));
    event["promptId"] = prompt["promptId"].clone();
    event["approved"] = json!(true);
    event["eventSequence"] = json!(4);
    for method in ["session.media.resolve", "session.event"] {
        assert_eq!(
            rt.invoke(request(method, event.clone())).unwrap_err().kind,
            "StaleContext"
        );
    }
    assert_eq!(
        rt.invoke(request("switch.commit", json!({"plan":plan})))
            .unwrap_err()
            .kind,
        "StaleEngineSwitch"
    );
    let fresh = media_context(&mut rt, &profile, &tab);
    assert_ne!(fresh["sessionId"], event["sessionId"]);
    assert!(call(&mut rt, "session.media.request", fresh)["promptId"].is_string());
}

#[test]
fn crash_blocks_late_completions_until_a_fresh_document_begins() {
    let (mut rt, profile, tab) = setup();
    let mut event = media_context(&mut rt, &profile, &tab);
    event["eventSequence"] = json!(3);
    event["loadingState"] = json!("crashed");
    call(&mut rt, "session.event", event.clone());
    event["loadingState"] = json!("complete");
    event["eventSequence"] = json!(4);
    assert_eq!(
        rt.invoke(request("session.event", event.clone()))
            .unwrap_err()
            .kind,
        "StaleContext"
    );
    assert_eq!(
        call(&mut rt, "state.snapshot", json!({}))["history"],
        json!([])
    );
    event["navigationId"] = json!(Uuid::new_v4());
    call(&mut rt, "session.begin", event.clone());
    event["eventSequence"] = json!(5);
    call(&mut rt, "session.event", event);
    assert_eq!(
        call(&mut rt, "state.snapshot", json!({}))["history"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn recovering_one_host_revokes_its_requests_and_only_its_unfinished_downloads() {
    let (mut rt, primary, tab) = setup();
    let other = call(
        &mut rt,
        "profile.create",
        json!({"name":"Other","engineId":WEBKIT}),
    );
    let mut event = media_context(&mut rt, &primary, &tab);
    let prompt = call(&mut rt, "session.media.request", event.clone());
    let interrupted = Uuid::new_v4();
    let completed = Uuid::new_v4();
    let unrelated = Uuid::new_v4();
    for (id, state, owner) in [
        (interrupted, "downloading", &primary),
        (completed, "completed", &primary),
        (unrelated, "paused", &other),
    ] {
        call(
            &mut rt,
            "download.save",
            json!({"value":{
                "id":id,"profileID":owner["id"],"state":state,"receivedBytes":4,
                "sourceURL":"https://example.test/attachment","createdAt":1,"updatedAt":2
            }}),
        );
    }
    assert_eq!(
        rt.invoke(request("runtime.recover", json!({})))
            .unwrap_err()
            .kind,
        "Busy"
    );
    let params = json!({"profileId":primary["id"]});
    assert_eq!(
        call(&mut rt, "runtime.recover", params.clone())["interruptedDownloads"],
        1
    );
    assert_eq!(
        call(&mut rt, "runtime.recover", params)["interruptedDownloads"],
        0
    );
    event["promptId"] = prompt["promptId"].clone();
    event["approved"] = json!(true);
    assert_eq!(
        rt.invoke(request("session.media.resolve", event))
            .unwrap_err()
            .kind,
        "StaleContext"
    );
    for (id, state) in [
        (interrupted, "failed"),
        (completed, "completed"),
        (unrelated, "paused"),
    ] {
        assert_eq!(
            call(&mut rt, "download.get", json!({"id":id}))["state"],
            state
        );
    }
    assert_eq!(
        call(&mut rt, "runtime.recover", json!({}))["interruptedDownloads"],
        1
    );
}

#[test]
fn agent_presentation_is_per_host_switchable_and_private_profiles_cannot_access_it() {
    let (mut rt, work, _) = setup();
    let home = call(
        &mut rt,
        "profile.create",
        json!({"name":"Home","engineId":WEBKIT}),
    );
    let private = call(
        &mut rt,
        "profile.create",
        json!({"name":"Private","engineId":WEBKIT,"isEphemeral":true}),
    );
    let mut show = |profile: &Value, mut options: Value| {
        options["profileId"] = profile["id"].clone();
        call(&mut rt, "harness.visibility", options)
    };
    assert_eq!(show(&work, json!({})), json!({"shared":true,"hidden":[]}));
    show(&work, json!({"item":"p-project","hidden":true}));
    assert_eq!(show(&home, json!({}))["hidden"], json!(["p-project"]));
    assert_eq!(show(&work, json!({"shared":false}))["shared"], false);
    show(&work, json!({"item":"p-project","hidden":false}));
    show(&work, json!({"item":"s-thread","hidden":true}));
    assert_eq!(show(&home, json!({}))["hidden"], json!(["p-project"]));
    assert_eq!(
        show(&home, json!({"peer":"1234567890abcdef"}))["hidden"],
        json!([])
    );
    assert_eq!(
        show(&home, json!({"shared":true}))["hidden"],
        json!(["p-project"])
    );
    assert_eq!(
        show(&work, json!({"shared":false}))["hidden"],
        json!(["s-thread"])
    );
    assert_eq!(show(&work, json!({"provider":"grok"}))["hidden"], json!([]));
    assert_eq!(
        show(
            &home,
            json!({"provider":"grok","item":"s-other","hidden":true})
        )["hidden"],
        json!(["s-other"])
    );
    assert_eq!(
        show(&work, json!({"provider":"grok"}))["hidden"],
        json!(["s-other"])
    );
    assert_eq!(
        show(&work, json!({"provider":"codex"}))["hidden"],
        json!(["s-thread"])
    );
    for method in [
        "harness.setup",
        "harness.configure",
        "harness.visibility",
        "harness.start",
        "harness.poll",
        "harness.project",
    ] {
        let error = rt
            .invoke(request(method, json!({"profileId":private["id"]})))
            .unwrap_err();
        assert_eq!(error.kind, "Denied");
    }
    let mut action = request(
        "harness.start",
        json!({"profileId":work["id"],"request":{"provider":"codex","action":{"kind":"list"}}}),
    );
    action.meta.idempotency_key = Some(Uuid::new_v4());
    assert_eq!(rt.invoke(action).unwrap_err().kind, "Denied");
    assert!(rt.invoke(request("harness.start",json!({"profileId":work["id"],"request":{"provider":"codex","action":{"kind":"send","project":"p-test","text":"one","cwd":"/tmp"}}}))).is_err());
    assert_eq!(
        rt.invoke(request(
            "sync.files.start",
            json!({"query":{"harness":{"provider":"codex","action":{"kind":"list"}}}})
        ))
        .unwrap_err()
        .kind,
        "Denied"
    );
}

#[test]
fn provider_management_requires_local_consent_and_disable_is_global() {
    let (mut rt, work, _) = setup();
    let home = call(
        &mut rt,
        "profile.create",
        json!({"name":"Home","engineId":WEBKIT}),
    );
    for operation in ["login", "install", "update"] {
        let args = json!({"profileId":work["id"],"provider":"grok","operation":operation});
        assert_eq!(
            rt.invoke(request("harness.setup", args)).unwrap_err().kind,
            "Denied"
        );
        let injected = json!({"profileId":work["id"],"request":{"provider":"grok","action":{"kind":operation}}});
        assert!(rt.invoke(request("harness.start", injected)).is_err());
    }
    let mut args = json!({"profileId":work["id"],"provider":"grok","options":{"enabled":false}});
    assert_eq!(
        rt.invoke(request("harness.configure", args.clone()))
            .unwrap_err()
            .kind,
        "Denied"
    );
    args["confirmed"] = json!(true);
    for key in ["key", "peer"] {
        let mut remote = args.clone();
        remote[key] = json!("1234567890abcdef");
        assert_eq!(
            rt.invoke(request("harness.configure", remote.clone()))
                .unwrap_err()
                .kind,
            "Denied"
        );
        remote["operation"] = json!("check");
        assert_eq!(
            rt.invoke(request("harness.setup", remote))
                .unwrap_err()
                .kind,
            "Denied"
        );
    }
    let mut path = args.clone();
    path["options"]["executable"] = json!("grok --arg");
    assert!(rt.invoke(request("harness.configure", path)).is_err());
    call(&mut rt, "harness.configure", args);
    let status = call(
        &mut rt,
        "harness.setup",
        json!({"profileId":work["id"],"provider":"grok","operation":"check"}),
    );
    assert!(
        rt.invoke(request(
            "harness.poll",
            json!({"profileId":home["id"],"ticket":status["ticket"]})
        ))
        .is_err()
    );
    let mut poll = |profile: &Value, job: &Value| {
        for _ in 0..200 {
            let reply = call(
                &mut rt,
                "harness.poll",
                json!({"profileId":profile["id"],"ticket":job["ticket"]}),
            );
            if !reply["result"].is_null() {
                return reply["result"].clone();
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
        panic!("provider call timed out");
    };
    let item = poll(&work, &status);
    assert_eq!(item["enabled"], false);
    assert!(item["signedIn"].is_null() && item["version"].is_null());
    let list = call(
        &mut rt,
        "harness.start",
        json!({"profileId":home["id"],"request":{"provider":"grok","action":{"kind":"list"}}}),
    );
    let reply = call(
        &mut rt,
        "harness.poll",
        json!({"profileId":home["id"],"ticket":list["ticket"]}),
    );
    assert_eq!(reply["result"]["error"], "disabled");
}

#[test]
fn reordering_preserves_the_selected_tab_and_rejects_stale_or_foreign_drops() {
    let (mut rt, profile, first) = setup();
    let next = call(&mut rt, "tab.open", json!({"profileId":profile["id"]}));
    let last = call(&mut rt, "tab.open", json!({"profileId":profile["id"]}));
    let original = json!([first["id"], next["id"], last["id"]]);
    let moved = json!([next["id"], first["id"], last["id"]]);
    let drop = json!({"tabId":next["id"],"beforeTabId":first["id"],"expectedOrder":original});
    let window = call(&mut rt, "tab.reorder", drop.clone());
    assert_eq!(window["tabIDs"], moved);
    assert_eq!(window["selectedTabID"], last["id"]);
    assert!(rt.invoke(request("tab.reorder", drop)).is_err());
    let other = call(
        &mut rt,
        "profile.create",
        json!({"name":"Other","engineId":WEBKIT}),
    );
    let foreign = call(&mut rt, "tab.open", json!({"profileId":other["id"]}));
    for params in [
        json!({"tabId":foreign["id"],"expectedOrder":moved}),
        json!({"tabId":next["id"],"beforeTabId":foreign["id"],"expectedOrder":moved}),
        json!({"tabId":next["id"]}),
    ] {
        assert!(rt.invoke(request("tab.reorder", params)).is_err());
    }
    let saved = call(&mut rt, "window.get", json!({"id":window["id"]}));
    assert_eq!(saved["tabIDs"], moved);
    let appended = call(
        &mut rt,
        "tab.reorder",
        json!({"tabId":next["id"],"expectedOrder":moved}),
    );
    assert_eq!(
        appended["tabIDs"],
        json!([first["id"], last["id"], next["id"]])
    );
    assert_eq!(appended["selectedTabID"], last["id"]);
    assert_eq!(call(&mut rt, "tab.get", json!({"id":next["id"]})), next);
}
