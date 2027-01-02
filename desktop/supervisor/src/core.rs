//! One authority across all windows. Each child owns one authenticated pipe.
//! All entity checks execute on the supervisor thread, immediately before dispatch.
use gargantua_contracts::*;
use gargantua_domain::{NativeAddress, native_address, web_url};
use gargantua_runtime::{Runtime, now_ms};
use serde_json::{Value, json};
use std::path::Path;
use uuid::Uuid;

pub fn cef_version() -> String {
    let manifest: Value = serde_json::from_str(include_str!("../../cef.version.json"))
        .expect("invalid desktop engine manifest");
    manifest["cefVersion"]
        .as_str()
        .expect("missing cefVersion")
        .into()
}

fn id(v: &Value) -> Result<Uuid> {
    serde_json::from_value::<Uuid>(v.clone()).map_err(Into::into)
}
fn text(v: &Value) -> Result<&str> {
    v.as_str()
        .filter(|s| !s.is_empty() && !s.contains('\0'))
        .ok_or_else(|| Fault::invalid("Missing field."))
}

// Only the display color and the currently selected PNG belong in the common UI.
fn profile_avatar(appearance: &Value, remaining: &mut usize) -> Value {
    let avatar = &appearance["avatar"];
    let mut badge = json!({"colorHex":avatar["colorHex"].as_str().unwrap_or("#3D8B63")});
    if avatar["kind"] == "image"
        && let Some(image) = avatar["imageData"].as_str()
        && image.len() <= 2_000_000
        && image.len() <= *remaining
        && image.starts_with("iVBORw0KGgo")
    {
        *remaining -= image.len();
        badge["imageData"] = json!(image);
    }
    badge
}
fn allowed(condition: bool) -> Result<()> {
    if condition {
        Ok(())
    } else {
        Err(Fault::denied())
    }
}

pub enum Effect {
    None,
    Show(Uuid),
    RefreshProfiles,
    Close,
    Delete,
}
pub struct Reply {
    pub data: Value,
    pub effect: Effect,
}
impl Reply {
    fn value(data: Value) -> Self {
        Self {
            data,
            effect: Effect::None,
        }
    }
    fn effect(effect: Effect) -> Self {
        Self {
            data: json!({}),
            effect,
        }
    }
}

pub struct Browser {
    runtime: Runtime,
}

impl Browser {
    pub fn open(path: Option<&Path>) -> Result<Self> {
        let mut browser = Self {
            runtime: Runtime::open(path)?,
        };
        browser
            .runtime
            .set_provider_key_prompt(crate::cloud::provider_key);
        browser.call(
            "system.hello",
            json!({"minVersion": VERSION, "maxVersion":VERSION,
            "nonce": Uuid::new_v4(), "requiredFeatures":["browser.v1","profiles.private",
                "surface.generations","operations","route.choices","media.one-use","recovery.v1","sync.v1","sync.pair.v2"]}),
        )?;
        browser.call("runtime.recover", json!({}))?;
        browser.call("engine.register", json!({"value":{
            "id":CHROMIUM, "displayName":"Chromium (CEF)", "version":cef_version(),
            "capabilities":["surface.native","storage.profile-persistent","storage.ephemeral","downloads"]
        }}))?;
        if browser.profiles()?.is_empty() {
            browser.create("個人", false, Uuid::new_v4())?;
        }
        Ok(browser)
    }

    pub(super) fn sync_call(&mut self, method: &str, params: Value) -> Result<Value> {
        allowed(method.starts_with("sync."))?;
        self.call(method, params)
    }
    fn call(&mut self, method: &str, params: Value) -> Result<Value> {
        self.run(method, params, None)
    }

    fn run(&mut self, method: &str, params: Value, key: Option<Uuid>) -> Result<Value> {
        let request_id = Uuid::new_v4();
        self.runtime.invoke(Request {
            id: request_id,
            jsonrpc: "2.0".into(),
            method: method.into(),
            params,
            meta: Metadata {
                protocol_version: VERSION,
                request_id,
                trace_id: request_id,
                deadline_unix_ms: now_ms() + 30_000,
                idempotency_key: key,
            },
        })
    }

    pub fn profiles(&mut self) -> Result<Vec<Profile>> {
        let mut rows: Vec<Profile> = serde_json::from_value(self.call("profile.list", json!({}))?)?;
        rows.sort_by(|a, b| a.created_at.total_cmp(&b.created_at).then(a.id.cmp(&b.id)));
        Ok(rows)
    }
    pub fn profile(&mut self, owner: Uuid) -> Result<Profile> {
        let p = self.call("profile.get", json!({"id":owner}))?;
        if p.is_null() {
            return Err(Fault::stale());
        }
        serde_json::from_value(p).map_err(Into::into)
    }
    pub fn first(&mut self) -> Result<Uuid> {
        self.profiles()?
            .into_iter()
            .find(|p| !p.is_ephemeral)
            .map(|p| p.id)
            .ok_or_else(Fault::stale)
    }
    fn create(&mut self, name: &str, private: bool, key: Uuid) -> Result<Uuid> {
        let name = name.trim();
        allowed(
            !name.is_empty() && name.chars().count() <= 80 && !name.chars().any(char::is_control),
        )?;
        let profile = self.run(
            "profile.create",
            json!({
                "name":name, "engineId":CHROMIUM, "isEphemeral":private
            }),
            Some(key),
        )?;
        id(&profile["id"])
    }
    pub fn delete(&mut self, owner: Uuid) -> Result<()> {
        allowed(
            self.profiles()?
                .iter()
                .any(|p| p.id != owner && !p.is_ephemeral),
        )?;
        self.call("profile.delete", json!({"id":owner}))?;
        Ok(())
    }
    pub fn window(&mut self, owner: Uuid) -> Result<Value> {
        let mut state = self.call("state.window", json!({"profileId":owner,"limit":250}))?;
        state["pending"] = self.call("route.pending", json!({"receiverId":owner}))?;
        state["defaultExternal"] = json!(
            self.call("policy.get", json!({}))?["defaultProfile"]["explicitlySelected"]["_0"]
                == json!(owner)
        );
        Ok(state)
    }
    pub fn activate(&mut self, open: crate::activation::Open) -> Result<Uuid> {
        let receiver = match open.profile {
            Some(id) => {
                allowed(!self.profile(id)?.is_ephemeral)?;
                id
            }
            None => self.first()?,
        };
        let Some(url) = open.url else {
            return Ok(receiver);
        };
        web_url(&url)?;
        let target = if open.profile.is_some() {
            receiver
        } else {
            let response = self.call("route.request", json!({"url":url,"receiverId":receiver}))?;
            if response["pending"].is_object() {
                return Ok(receiver);
            }
            let resolved = &response["resolved"];
            allowed(resolved["engineID"].is_null() || resolved["engineID"] == CHROMIUM)?;
            id(&resolved["profileID"])?
        };
        self.open_tab(target, Some(&url), Uuid::new_v4())?;
        Ok(target)
    }
    pub fn release_host(&mut self, owner: Uuid) -> Result<()> {
        self.call("runtime.recover", json!({"profileId":owner}))?;
        Ok(())
    }
    pub fn ensure_tab(&mut self, owner: Uuid) -> Result<()> {
        self.profile(owner)?;
        let state = self.window(owner)?;
        if state["tabs"].as_array().is_none_or(Vec::is_empty) {
            self.open_tab(owner, None, Uuid::new_v4())?;
        }
        Ok(())
    }
    pub fn open_tab(&mut self, owner: Uuid, url: Option<&str>, key: Uuid) -> Result<Value> {
        if let Some(raw) = url {
            web_url(raw)?;
        }
        self.run(
            "tab.open",
            json!({"profileId":owner,"engineId":CHROMIUM,
            "url":url,"requireAvailable":true}),
            Some(key),
        )
    }

    /// A profile switch or a new window is explicit. Web content cannot name
    /// an owner and this gateway has no general-purpose passthrough operation.
    pub fn dispatch(&mut self, owner: Uuid, request: Request) -> Result<Reply> {
        request.validate(now_ms())?;
        let mut p = request.params;
        let key = request.meta.idempotency_key.unwrap_or(request.id);
        let method = request.method.as_str();
        let owner_id = json!(owner);
        if let Some(other) = p.get("profileId") {
            allowed(other == &owner_id)?;
        }
        if let Some(engine) = p.get("engineId") {
            allowed(engine == CHROMIUM)?;
        }
        let result = match method {
            "window.state" => {
                let mut state = self.window(owner)?;
                if state["profile"]["isEphemeral"] == false {
                    // Leave room in the bounded UI snapshot for tabs and file previews.
                    let mut remaining = 6 * 1024 * 1024;
                    state["profileAvatar"] =
                        profile_avatar(&state["profile"]["appearance"], &mut remaining);
                    if p["profileAvatars"] == true {
                        let profiles = self.profiles()?;
                        for row in state["profiles"].as_array_mut().ok_or_else(Fault::stale)? {
                            let target = id(&row["id"])?;
                            if let Some(person) = profiles
                                .iter()
                                .find(|p| p.id == target && !p.is_ephemeral && p.id != owner)
                            {
                                row["avatar"] = profile_avatar(&person.appearance, &mut remaining);
                            }
                        }
                    }
                }
                state
            }
            "profile.create" => {
                let private = p["isEphemeral"] == true;
                if p["activate"] == false {
                    allowed(!private && !self.profile(owner)?.is_ephemeral)?;
                    self.create(text(&p["name"])?, false, key)?;
                    return Ok(Reply::effect(Effect::RefreshProfiles));
                }
                let target = self.create(text(&p["name"])?, private, key)?;
                return Ok(Reply::effect(Effect::Show(target)));
            }
            "profile.show" => {
                let target = self.profile(id(&p["target"])?)?;
                return Ok(Reply::effect(Effect::Show(target.id)));
            }
            "profile.default" => {
                allowed(!self.profile(owner)?.is_ephemeral)?;
                let mut policy: Policy =
                    serde_json::from_value(self.call("policy.get", json!({}))?)?;
                policy.default_profile = if p["enabled"] == true {
                    DefaultProfile::ExplicitlySelected { id: owner }
                } else {
                    allowed(
                        matches!(policy.default_profile,DefaultProfile::ExplicitlySelected{id} if id==owner),
                    )?;
                    DefaultProfile::AlwaysAsk {}
                };
                self.call("policy.save", json!({"value":policy}))?;
                return Ok(Reply::effect(Effect::RefreshProfiles));
            }
            "route.choose" => {
                let choice = self.call(
                    "route.choose",
                    json!({"id":id(&p["id"])?,"receiverId":owner,
                    "profileId":id(&p["target"])?,"engineId":CHROMIUM}),
                )?;
                return Ok(Reply::effect(Effect::Show(id(
                    &choice["tab"]["profileID"],
                )?)));
            }
            "route.cancel" => self.call(
                "route.cancel",
                json!({"id":id(&p["id"])?,"receiverId":owner}),
            )?,
            "profile.rename" => {
                let name = text(&p["name"])?.trim();
                allowed(
                    !name.is_empty()
                        && name.chars().count() <= 80
                        && !name.chars().any(char::is_control),
                )?;
                // A list edit carries the row identity and the original name from
                // the host. Other rename actions are scoped to the owner.
                let mut profile = if let Some(target) = p.get("target") {
                    allowed(!self.profile(owner)?.is_ephemeral)?;
                    let target = self.profile(id(target)?)?;
                    allowed(!target.is_ephemeral && p["originalName"] == target.name)?;
                    target
                } else {
                    self.profile(owner)?
                };
                profile.name = name.into();
                profile.updated_at = now_ms() as f64;
                self.call("profile.update", json!({"value":profile}))?;
                return Ok(Reply::effect(Effect::RefreshProfiles));
            }
            "profile.delete" => {
                allowed(
                    p["confirmedId"] == owner_id
                        && self
                            .profiles()?
                            .iter()
                            .any(|p| p.id != owner && !p.is_ephemeral),
                )?;
                return Ok(Reply::effect(Effect::Delete));
            }
            "window.close" => return Ok(Reply::effect(Effect::Close)),
            "tab.open" => self.open_tab(owner, p["url"].as_str(), key)?,
            "files.openTab" => {
                // The OS picker path stays in its owning host. Only an
                // empty browser tab is created in the shared session.
                allowed(p.as_object().is_some_and(|v| v.is_empty()))?;
                self.open_tab(owner, None, key)?
            }
            "harness.open" => {
                allowed(
                    !self.profile(owner)?.is_ephemeral
                        && p.as_object().is_some_and(|v| v.is_empty()),
                )?;
                self.open_tab(owner, None, key)?
            }
            "harness.setup" | "harness.configure" | "harness.visibility" | "harness.project"
            | "harness.start" | "harness.poll" | "harness.cancel" => {
                allowed(
                    !self.profile(owner)?.is_ephemeral
                        && p.is_object()
                        && p.get("key").is_none()
                        && p.get("apiKey").is_none()
                        && p.get("peer").is_none()
                        && request.meta.idempotency_key.is_none(),
                )?;
                p["profileId"] = owner_id;
                // The native view needs to finish its pending state even on
                // failure. Never relay raw provider errors to a renderer.
                self.call(method, p)
                    .unwrap_or_else(|e| json!({"failure":e.kind}))
            }
            "address.open" => {
                let url = match native_address(text(&p["text"])?)? {
                    NativeAddress::LocalPath(path) => {
                        // The native host owns the view. Never route or persist this input.
                        return Ok(Reply::value(json!({"localPath":path})));
                    }
                    NativeAddress::Url(url) => url,
                };
                web_url(&url)?;
                if self.profile(owner)?.is_ephemeral {
                    return Ok(Reply::value(json!({"url":url})));
                }
                let route = self.call(
                    "route.request",
                    json!({"url":url,"currentProfileId":owner,"receiverId":owner}),
                )?;
                if route["pending"].is_object() {
                    return Ok(Reply::value(json!({"pending":true})));
                }
                let matched = &route["resolved"];
                if matched.is_null() {
                    return Err(Fault::new(
                        "Conflict",
                        "More than one profile matches this URL.",
                    ));
                }
                allowed(matched["engineID"].is_null() || matched["engineID"] == CHROMIUM)?;
                let target = id(&matched["profileID"])?;
                if target != owner {
                    self.open_tab(target, Some(&url), key)?;
                    return Ok(Reply::effect(Effect::Show(target)));
                }
                json!({"url":url})
            }
            "session.media.request"
            | "session.media.resolve"
            | "session.media.consume"
            | "tab.close"
            | "tab.select"
            | "tab.reorder"
            | "session.bind"
            | "session.begin"
            | "session.event"
            | "session.close"
            | "surface.acquire"
            | "surface.detach" => {
                let tab_id = id(&p["tabId"])?;
                let tab = self.call("tab.get", json!({"id":tab_id}))?;
                allowed(tab["profileID"] == owner_id && tab["engineID"] == CHROMIUM)?;
                p["profileId"] = owner_id;
                p["engineId"] = json!(CHROMIUM);
                p.as_object_mut().unwrap().remove("sharedResources");
                if method == "session.event" {
                    web_url(text(&p["url"])?)?;
                    p["transition"] = if p["loadingState"] == "complete" {
                        json!("link")
                    } else {
                        Value::Null
                    };
                }
                let output = self.call(method, p)?;
                if method == "tab.close" && output["selectedTabID"].is_null() {
                    if self.profile(owner)?.is_ephemeral {
                        return Ok(Reply::effect(Effect::Close));
                    }
                    self.ensure_tab(owner)?;
                }
                output
            }
            "bookmark.toggle" | "launcher.toggle" => self.run(
                method,
                json!({
                "profileId":owner,"url":p["url"],"title":p["title"]}),
                Some(key),
            )?,
            "history.clear" => self.call("history.clear", json!({"profileId":owner}))?,
            "rule.add" => {
                allowed(!self.profile(owner)?.is_ephemeral)?;
                let parsed = web_url(text(&p["url"])?)?;
                let host = parsed.host_str().ok_or_else(Fault::denied)?;
                let now = now_ms();
                self.call("rule.save",json!({"enableRouting":true,"value":{"id":Uuid::new_v4(),
                    "pattern":{"host":{"_0":host,"includeSubdomains":false}},
                    "profileID":owner,"engineID":CHROMIUM,"priority":0,
                    "isEnabled":true,"wasExplicitlyApproved":true,"createdAt":now,"updatedAt":now}}))?
            }
            "rule.delete" => {
                let rules = self.call("rule.list", json!({}))?;
                let rule = id(&p["id"])?;
                allowed(
                    rules
                        .as_array()
                        .unwrap()
                        .iter()
                        .any(|r| r["id"] == json!(rule) && r["profileID"] == owner_id),
                )?;
                self.call("rule.delete", json!({"id":rule}))?
            }
            "download.save" => {
                allowed(!self.profile(owner)?.is_ephemeral)?;
                let mut download = p["value"].take();
                let download_id = id(&download["id"])?;
                let existing = self.call("download.get", json!({"id":download_id}))?;
                allowed(existing.is_null() || existing["profileID"] == owner_id)?;
                web_url(text(&download["sourceURL"])?)?;
                download["profileID"] = owner_id;
                download["destinationToken"] = json!(download_id);
                self.call("download.save", json!({"value":download}))?
            }
            _ => return Err(Fault::denied()),
        };
        Ok(Reply::value(result))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn request(method: &str, params: Value) -> Request {
        let id = Uuid::new_v4();
        Request {
            id,
            jsonrpc: "2.0".into(),
            method: method.into(),
            params,
            meta: Metadata {
                protocol_version: VERSION,
                request_id: id,
                trace_id: id,
                deadline_unix_ms: now_ms() + 30000,
                idempotency_key: Some(id),
            },
        }
    }

    #[test]
    fn list_rename_is_scoped_to_the_selected_regular_profile() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let name = browser.profile(owner).unwrap().name;
        let other = browser.create(&name, false, Uuid::new_v4()).unwrap();
        let private = browser.create(&name, true, Uuid::new_v4()).unwrap();
        let rename = |target, next: &str| {
            request(
                "profile.rename",
                json!({"target":target, "originalName":name, "name":next}),
            )
        };
        assert!(browser.dispatch(owner, rename(other, "  ")).is_err());
        assert!(
            browser
                .dispatch(owner, rename(other, &"a".repeat(81)))
                .is_err()
        );
        assert!(browser.dispatch(private, rename(other, "New")).is_err());
        assert!(browser.dispatch(owner, rename(private, "New")).is_err());
        let reply = browser.dispatch(owner, rename(other, "  仕事  ")).unwrap();
        assert!(matches!(reply.effect, Effect::RefreshProfiles));
        assert!(browser.dispatch(owner, rename(other, "Stale")).is_err());
        assert_eq!(browser.profile(other).unwrap().name, "仕事");
        assert_eq!(browser.profile(owner).unwrap().name, name);
        assert_eq!(browser.window(other).unwrap()["tabs"], json!([]));
        browser.dispatch(owner, rename(owner, "自宅")).unwrap();
        assert_eq!(browser.profile(owner).unwrap().name, "自宅");
        browser
            .dispatch(owner, request("profile.rename", json!({"name":"Home"})))
            .unwrap();
        assert_eq!(browser.profile(owner).unwrap().name, "Home");
    }

    #[test]
    fn adding_to_profile_list_keeps_the_current_window() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let add = |name| request("profile.create", json!({"name":name,"activate":false}));
        assert!(browser.dispatch(owner, add("  ")).is_err());
        let reply = browser.dispatch(owner, add("  Lab ")).unwrap();
        assert!(matches!(reply.effect, Effect::RefreshProfiles));
        let profiles = browser.profiles().unwrap();
        assert_eq!(profiles.len(), 2);
        let added = profiles.iter().find(|p| p.id != owner).unwrap();
        assert_eq!(added.name, "Lab");
        assert_eq!(added.preferred_engine, CHROMIUM);
        assert_eq!(browser.window(added.id).unwrap()["tabs"], json!([]));
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        assert!(browser.dispatch(private, add("Denied")).is_err());
        let legacy = request("profile.create", json!({"name":"Open"}));
        assert!(matches!(
            browser.dispatch(owner, legacy).unwrap().effect,
            Effect::Show(_)
        ));
    }

    #[test]
    fn profile_switcher_avatars_are_scoped_to_regular_windows() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let other = browser.create("Lab", false, Uuid::new_v4()).unwrap();
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        let mut state = |id, list| {
            browser
                .dispatch(id, request("window.state", json!({"profileAvatars":list})))
                .unwrap()
                .data
        };
        let ordinary = state(owner, false);
        assert_eq!(ordinary["profileAvatar"]["colorHex"], "#3D8B63");
        assert!(
            ordinary["profiles"]
                .as_array()
                .unwrap()
                .iter()
                .all(|p| p.get("avatar").is_none())
        );
        let chooser = state(owner, true);
        for row in chooser["profiles"].as_array().unwrap() {
            assert_eq!(row["avatar"].is_object(), row["id"] == json!(other));
        }
        let hidden = state(private, true);
        assert!(hidden.get("profileAvatar").is_none());
        assert!(
            hidden["profiles"]
                .as_array()
                .unwrap()
                .iter()
                .all(|p| p.get("avatar").is_none())
        );
    }

    #[test]
    fn local_address_stays_out_of_the_browser_state() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        for profile in [owner, private] {
            let before = browser.window(profile).unwrap();
            let result = browser
                .dispatch(profile, request("address.open", json!({"text":"~/資料 A"})))
                .unwrap();
            assert_eq!(result.data, json!({"localPath":"~/資料 A"}));
            assert!(matches!(result.effect, Effect::None));
            assert_eq!(browser.window(profile).unwrap(), before);
            assert!(
                browser
                    .dispatch(
                        profile,
                        request("address.open", json!({"text":"file://host/share"}))
                    )
                    .is_err()
            );
        }
    }

    #[test]
    fn directory_picker_allocates_a_blank_tab_without_a_path_in_the_core() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        for profile in [owner, private] {
            let page = browser
                .open_tab(profile, Some("https://example.org/"), Uuid::new_v4())
                .unwrap();
            let before = browser.window(profile).unwrap();
            assert!(
                browser
                    .dispatch(profile, request("files.openTab", json!({"path":"/secret"})))
                    .is_err()
            );
            let tab = browser
                .dispatch(profile, request("files.openTab", json!({})))
                .unwrap()
                .data;
            assert_ne!(tab["id"], page["id"]);
            assert!(tab["url"].is_null());
            let after = browser.window(profile).unwrap();
            let tabs = after["tabs"].as_array().unwrap();
            assert_eq!(tabs.len(), before["tabs"].as_array().unwrap().len() + 1);
            assert!(
                tabs.iter()
                    .any(|item| item["id"] == page["id"] && item["url"] == page["url"])
            );
            assert!(!after.to_string().contains("/secret"));
        }
    }

    #[test]
    fn agent_gateway_binds_the_native_owner_and_excludes_private_windows() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        let tab = browser
            .dispatch(owner, request("harness.open", json!({})))
            .unwrap()
            .data;
        assert!(tab["url"].is_null());
        assert!(
            browser
                .dispatch(private, request("harness.open", json!({})))
                .is_err()
        );
        let mut display = request("harness.visibility", json!({"item":"s-test","hidden":true}));
        display.meta.idempotency_key = None;
        assert_eq!(
            browser.dispatch(owner, display.clone()).unwrap().data["hidden"],
            json!(["s-test"])
        );
        assert!(browser.dispatch(private, display.clone()).is_err());
        for p in [
            json!({"key":"x"}),
            json!({"peer":"x"}),
            json!({"profileId":private}),
        ] {
            display.params = p;
            assert!(browser.dispatch(owner, display.clone()).is_err());
        }
    }

    #[test]
    fn host_has_only_its_own_window_and_no_unrestricted_core_api() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let other = browser.create("Lab", false, Uuid::new_v4()).unwrap();
        let tab = browser
            .open_tab(other, Some("https://private.test/"), Uuid::new_v4())
            .unwrap();
        for (method, params) in [
            ("tab.close", json!({"tabId":tab["id"]})),
            ("session.bind", json!({"tabId":tab["id"]})),
            ("session.media.request", json!({"tabId":tab["id"]})),
            ("window.state", json!({"profileId":other})),
            ("state.snapshot", json!({})),
            ("runtime.recover", json!({"profileId":owner})),
            ("profile.delete", json!({"confirmedId":other})),
            ("policy.save", json!({})),
            ("permission.save", json!({"decision":"allow"})),
            ("operation.get", json!({"operationId":Uuid::new_v4()})),
            ("tab.open", json!({"url":"file:///etc/hosts"})),
            ("tab.open", json!({"engineId":WEBKIT})),
        ] {
            assert!(
                browser.dispatch(owner, request(method, params)).is_err(),
                "{method}"
            );
        }
        assert!(
            !browser
                .window(owner)
                .unwrap()
                .to_string()
                .contains("private.test")
        );
        assert_eq!(browser.window(other).unwrap()["tabs"][0], tab);
    }

    #[test]
    fn repeated_star_action_and_external_open_obey_the_original_decision() {
        let mut browser = Browser::open(None).unwrap();
        let owner = browser.first().unwrap();
        let url = "https://example.test/";
        let star = request("bookmark.toggle", json!({"url":url}));
        for _ in 0..2 {
            assert_eq!(
                browser.dispatch(owner, star.clone()).unwrap().data["saved"],
                true
            );
        }
        assert_eq!(
            browser.window(owner).unwrap()["bookmarks"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        let external = || crate::activation::Open {
            profile: None,
            url: Some(url.into()),
        };
        assert_eq!(browser.activate(external()).unwrap(), owner);
        let prompt = browser.window(owner).unwrap()["pending"].clone();
        assert!(prompt["id"].is_string());
        let private = browser.create("Private", true, Uuid::new_v4()).unwrap();
        assert!(
            browser
                .dispatch(private, request("profile.default", json!({"enabled":true})))
                .is_err()
        );
        let choose = |target| request("route.choose", json!({"id":prompt["id"],"target":target}));
        assert!(browser.dispatch(owner, choose(private)).is_err());
        assert!(browser.dispatch(owner, choose(owner)).is_ok());
        assert!(browser.dispatch(owner, choose(owner)).is_err());
        let second = browser.create("Lab", false, Uuid::new_v4()).unwrap();
        browser
            .dispatch(second, request("profile.default", json!({"enabled":true})))
            .unwrap();
        assert_eq!(browser.activate(external()).unwrap(), second);
        assert_eq!(browser.window(second).unwrap()["tabs"][0]["url"], url);
        browser.delete(second).unwrap();
        assert_eq!(browser.activate(external()).unwrap(), owner);
        assert!(browser.window(owner).unwrap()["pending"]["id"].is_string());
    }
}
