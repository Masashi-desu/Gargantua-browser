//! The browser host can request a native prompt, never provide credentials,
//! paths or import/export frames. All provider I/O runs outside the mailbox.
mod files;
mod native;
mod pairing;

pub(crate) use native::provider_key;

use crate::core::Browser;
use gargantua_contracts::{Fault, Result as CoreResult};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::mpsc::{self, Receiver, SyncSender, TryRecvError},
    time::{Duration, Instant},
};
use uuid::Uuid;

type Result<T> = std::result::Result<T, &'static str>;
const SECTIONS: [(&str, &str); 6] = [
    ("tabs", "開いているタブ"),
    ("favorites", "お気に入り"),
    ("bookmarks", "ブックマーク"),
    ("history", "閲覧履歴"),
    ("settings", "ブラウザ設定"),
    ("home", "カスタムホーム"),
];
const CONFIG: &str = "同期設定を保存できません";
const ERROR: &str = "同期データとキーを確認してください";
const DISCONNECTED: &str = "同期を中断しました";
const IDLE: &str = "同期はオフです";

#[derive(Clone, Deserialize, Serialize)]
struct Folder {
    id: Uuid,
    path: PathBuf,
}
#[derive(Clone, Deserialize, Serialize)]
struct Settings {
    enabled: bool,
    device: Uuid,
    #[serde(rename = "registrationID")]
    account: Option<Uuid>,
    sections: BTreeSet<String>,
    folders: Vec<Folder>,
    approved: BTreeMap<Uuid, String>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            enabled: false,
            device: Uuid::new_v4(),
            account: None,
            folders: vec![],
            sections: SECTIONS
                .iter()
                .filter(|(k, _)| *k != "home")
                .map(|(k, _)| k.to_string())
                .collect(),
            approved: BTreeMap::new(),
        }
    }
}
impl Settings {
    fn name(&self) -> String {
        format!(
            "{} {}",
            if cfg!(windows) { "Windows" } else { "Linux" },
            &self.device.to_string()[..4]
        )
    }
    fn load(file: &Path) -> Result<Self> {
        if file.is_symlink() {
            return Err(CONFIG);
        }
        match fs::read(file) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Ok(bytes) => {
                let mut settings: Self = serde_json::from_slice(&bytes).map_err(|_| CONFIG)?;
                if settings.account.is_none() {
                    settings.enabled = false;
                    settings.approved.clear();
                }
                Ok(settings)
            }
            _ => Err(CONFIG),
        }
    }
    fn store(&self, file: &Path) -> Result<()> {
        let mut tmp =
            tempfile::NamedTempFile::new_in(file.parent().ok_or(CONFIG)?).map_err(|_| CONFIG)?;
        serde_json::to_writer(&mut tmp, self).map_err(|_| CONFIG)?;
        tmp.as_file().sync_all().map_err(|_| CONFIG)?;
        tmp.persist(file).map_err(|_| CONFIG)?;
        Ok(())
    }
}

// Only this subset is sent to the native CEF shell. Absolute paths, IP
// addresses and all credentials stay in the supervisor or Rust runtime.
#[derive(Default, Serialize, Deserialize)]
struct Devices {
    enabled: bool,
    code: String,
    peers: Vec<Peer>,
    grants: Vec<Grant>,
}

impl Devices {
    fn from_core(value: Value) -> Result<Self> {
        let mut devices: Self = serde_json::from_value(value).map_err(|_| ERROR)?;
        devices.peers.retain(|peer| !peer.desktop);
        Ok(devices)
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Peer {
    id: String,
    name: String,
    #[serde(skip_serializing)]
    desktop: bool,
}

#[derive(Serialize, Deserialize)]
struct Grant {
    id: Uuid,
    peer: String,
    name: String,
    home: bool,
    writable: bool,
    trusted: bool,
}

enum DeviceAction {
    Configure(bool),
    Share {
        peer: Peer,
        home: bool,
        writable: bool,
    },
    Trust(Peer),
    Forget(Peer),
    Revoke(Uuid),
}

enum Action {
    Devices(DeviceAction),
    Sync,
    Pick,
    Enable,
    Disable,
    Pair,
    Show,
    ShowQr,
    ViewLinks,
    EditLink(pairing::Edit),
    Remove(Uuid),
    Select(&'static str, &'static str),
    Approve(Uuid, String),
    Reset(Uuid),
}

enum Message {
    Call(&'static str, Value, SyncSender<Result<Value>>),
    Config(Settings),
    Links(pairing::Links, Option<Devices>, &'static str),
    Devices(Devices),
    Complete(files::Report),
    Error(&'static str),
}

pub struct Cloud {
    file: PathBuf,
    settings: Settings,
    invalid: bool,
    report: files::Report,
    status: &'static str,
    incoming: Option<Receiver<Message>>,
    stopping: bool,
    syncing: bool,
    next: Instant,
}
impl Cloud {
    pub fn open(home: &Path) -> Self {
        let file = home.join("CloudSync.json");
        let data = Settings::load(&file);
        let invalid = data.is_err();
        let settings = data.unwrap_or_default();
        let status = if invalid {
            "同期設定を読み込めません"
        } else if settings.enabled {
            "準備中"
        } else {
            IDLE
        };
        Self {
            file,
            settings,
            invalid,
            status,
            report: Default::default(),
            incoming: None,
            stopping: false,
            syncing: false,
            next: Instant::now(),
        }
    }

    fn home(&self, owner: Uuid) -> Option<&Value> {
        self.report.library["homes"]
            .as_array()?
            .iter()
            .find(|v| v["profileId"] == json!(owner))
    }
    fn can_share_files(&self) -> bool {
        self.settings.enabled && self.report.links.client.is_none()
    }

    /// This is the only state visible to CEF. Even another regular profile
    /// must not receive this window's tab URLs or custom content.
    pub fn window(&self, owner: Uuid) -> Value {
        let groups = self.report.library["groups"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|g| g["profileId"] == json!(owner))
            .collect::<Vec<_>>();
        let folders = self
            .settings
            .folders
            .iter()
            .map(|f| {
                json!({"id":f.id,
            "name":f.path.file_name().and_then(|n|n.to_str()).unwrap_or("フォルダ"),
            "issue":self.report.errors.get(&f.id)})
            })
            .collect::<Vec<_>>();
        let sections = SECTIONS
            .iter()
            .map(|(key, label)| {
                json!({"id":key,"name":label,
            "selected":self.settings.sections.contains(*key)})
            })
            .collect::<Vec<_>>();
        let retired = self.report.library["retiredProfiles"]
            .as_array()
            .is_some_and(|list| list.contains(&json!(owner)));
        json!({"enabled":self.settings.enabled,"busy":self.incoming.is_some(),
            "devices":self.report.devices, "deviceIssue":self.report.device_issue, "canShareFiles":self.can_share_files(),
            "links":self.report.links,"canJoin":self.report.links.can_join(),"canEditLinks":self.syncing,"hasKey":self.settings.account.is_some(),"folders":folders,"groups":groups,"sections":sections,
            "home":self.home(owner),"approved":self.report.homes.contains_key(&owner),
            "status":if retired {"別の端末で削除されたため、このプロフィールは同期しません"} else {self.status}})
    }

    pub fn request(&mut self, owner: Uuid, method: &str, p: &Value) -> CoreResult<Value> {
        if method == "cloud.assets" {
            let version = self
                .settings
                .approved
                .get(&owner)
                .ok_or_else(Fault::denied)?;
            if p["version"] != *version || !self.settings.enabled {
                return Err(Fault::denied());
            }
            return self
                .report
                .homes
                .get(&owner)
                .cloned()
                .ok_or_else(Fault::denied);
        }
        // A slow or disconnected folder must not block local revocation.
        // Replacing the receiver makes the old sync worker fail closed on
        // its next core call. Never interrupt a settings edit or dialog.
        let local_edit = matches!(
            method,
            "cloud.removeKey" | "cloud.approveDevice" | "cloud.rejectDevice" | "cloud.cancelCode"
        );
        if self.invalid || (self.incoming.is_some() && !(self.syncing && local_edit)) {
            return Err(Fault::unavailable());
        }
        let action = match method {
            "cloud.devices" if self.can_share_files() => {
                Action::Devices(DeviceAction::Configure(!self.report.devices.enabled))
            }
            "cloud.share"
            | "cloud.shareHome"
            | "cloud.shareWritable"
            | "cloud.shareWritableHome"
            | "cloud.trust"
            | "cloud.forget"
                if self.can_share_files() && self.report.devices.enabled =>
            {
                let peer = self
                    .report
                    .devices
                    .peers
                    .iter()
                    .find(|d| p["id"] == d.id)
                    .cloned()
                    .ok_or_else(Fault::denied)?;
                Action::Devices(match method {
                    "cloud.trust" => DeviceAction::Trust(peer),
                    "cloud.forget" => DeviceAction::Forget(peer),
                    _ => DeviceAction::Share {
                        peer,
                        home: matches!(method, "cloud.shareHome" | "cloud.shareWritableHome"),
                        writable: matches!(
                            method,
                            "cloud.shareWritable" | "cloud.shareWritableHome"
                        ),
                    },
                })
            }
            "cloud.revoke" if self.settings.enabled => {
                let grant = self
                    .report
                    .devices
                    .grants
                    .iter()
                    .find(|g| p["id"] == json!(g.id))
                    .ok_or_else(Fault::denied)?;
                Action::Devices(DeviceAction::Revoke(grant.id))
            }
            "cloud.folder" => Action::Pick,
            "cloud.enable" if !self.settings.enabled && !self.settings.folders.is_empty() => {
                Action::Enable
            }
            "cloud.disable" if self.settings.enabled => Action::Disable,
            "cloud.now" if self.settings.enabled => Action::Sync,
            "cloud.pair" if !self.settings.enabled && self.report.links.can_join() => Action::Pair,
            "cloud.show" | "cloud.showQR"
                if self.settings.enabled
                    && self.settings.account.is_some()
                    && self.report.links.client.is_none() =>
            {
                if method == "cloud.show" {
                    Action::Show
                } else {
                    Action::ShowQr
                }
            }
            "cloud.viewLinks" if self.settings.account.is_some() => Action::ViewLinks,
            "cloud.approveDevice"
            | "cloud.rejectDevice"
            | "cloud.removeKey"
            | "cloud.cancelCode"
                if self.settings.account.is_some() =>
            {
                Action::EditLink(self.report.links.edit(method, p)?)
            }
            "cloud.remove" => {
                let folder = self
                    .settings
                    .folders
                    .iter()
                    .find(|f| p["id"] == json!(f.id))
                    .ok_or_else(Fault::denied)?;
                Action::Remove(folder.id)
            }
            "cloud.select" => {
                let (k, title) = SECTIONS
                    .into_iter()
                    .find(|(key, _)| p["id"] == *key)
                    .ok_or_else(Fault::denied)?;
                Action::Select(k, title)
            }
            "cloud.approve" => {
                let version = self
                    .home(owner)
                    .and_then(|h| h["version"].as_str())
                    .filter(|v| p["version"] == *v)
                    .ok_or_else(Fault::denied)?;
                Action::Approve(owner, version.to_owned())
            }
            "cloud.reset" => Action::Reset(owner),
            _ => return Err(Fault::denied()),
        };
        self.launch(action);
        Ok(json!({}))
    }

    fn launch(&mut self, action: Action) {
        let previous_status = self.status;
        self.syncing = matches!(action, Action::Sync);
        self.status = if matches!(action, Action::Sync) {
            "同期中"
        } else {
            "設定を確認中"
        };
        let (tx, rx) = mpsc::sync_channel(2);
        self.incoming = Some(rx);
        let settings = self.settings.clone();
        let file = self.file.clone();
        std::thread::spawn(move || {
            let mut call = |method, params| {
                let (send, receive) = mpsc::sync_channel(1);
                tx.send(Message::Call(method, params, send))
                    .map_err(|_| DISCONNECTED)?;
                receive
                    .recv_timeout(Duration::from_secs(45))
                    .map_err(|_| DISCONNECTED)?
            };
            let result = if let Action::Devices(edit) = action {
                native::devices(edit, &settings, &mut call).map(Message::Devices)
            } else if matches!(action, Action::Sync) {
                native::key(&settings)
                    .and_then(|key| files::cycle(&settings, &key, &mut call))
                    .map(Message::Complete)
            } else if let Action::EditLink(edit) = action {
                edit.apply(&settings, &mut call).map(|links| {
                    let devices = if settings.enabled {
                        native::key(&settings)
                            .and_then(|secret| call("sync.files.state", json!({"key":secret})))
                            .and_then(Devices::from_core)
                            .unwrap_or_default()
                    } else {
                        Devices::default()
                    };
                    Message::Links(links, Some(devices), "端末の登録を更新しました")
                })
            } else if matches!(action, Action::Show | Action::ShowQr | Action::ViewLinks) {
                native::key(&settings)
                    .and_then(|secret| {
                        if !matches!(action, Action::ViewLinks) {
                            native::show(&secret, matches!(action, Action::ShowQr), &mut call)?;
                        }
                        pairing::Links::get(&secret, &mut call)
                    })
                    .map(|links| Message::Links(links, None, previous_status))
            } else {
                native::edit(action, settings, &file, &mut call).map(Message::Config)
            };
            let _ = tx.send(result.unwrap_or_else(Message::Error));
        });
    }

    // This path never waits for a destination, keyring or pending prompt.
    pub fn stop_sharing(&mut self, browser: &mut Browser) -> CoreResult<Value> {
        browser.sync_call("sync.files.reset", json!({}))?;
        self.stopping = self.incoming.is_some();
        self.report.devices.grants.clear();
        self.status = "すべての共有許可を取り消しました";
        self.next = Instant::now();
        Ok(json!({}))
    }

    pub fn changed(&mut self) {
        self.next = self.next.min(Instant::now() + Duration::from_secs(6));
    }

    pub fn tick(&mut self, browser: &mut Browser) -> bool {
        let Some(rx) = &self.incoming else {
            if self.settings.enabled && self.next <= Instant::now() {
                self.launch(Action::Sync);
            }
            return false;
        };
        let message = match rx.try_recv() {
            Ok(message) => message,
            Err(TryRecvError::Empty) => return false,
            Err(TryRecvError::Disconnected) => Message::Error(DISCONNECTED),
        };
        self.next = Instant::now() + Duration::from_secs(90);
        match message {
            Message::Call(method, p, reply) => {
                if self.stopping && matches!(method, "sync.files.grant" | "sync.files.trust") {
                    let _ = reply.send(Err("共有を停止しました"));
                    return false;
                }
                let result = browser.sync_call(method, p).map_err(|e| match e.kind {
                    "ConfirmHome" => {
                        "ホームを共有する場合は「ホームフォルダ全体…」から許可してください"
                    }
                    "PeerBind" => "LAN・VPN と TCP 54182 番ポートを確認してください",
                    "Denied" if method == "sync.files.grant" => {
                        "この場所を共有できません。範囲と権限を確認してください"
                    }
                    _ => ERROR,
                });
                let mut changed = result.as_ref().is_ok_and(|v| v["changed"] == true);
                if self.syncing
                    && matches!(method, "sync.pair.status" | "sync.pair.receive")
                    && let Ok(value) = &result
                    && let Ok(links) = pairing::Links::parse(value.clone())
                {
                    // Publish the local list before touching network folders.
                    self.report.links = links;
                    changed = true;
                }
                let _ = reply.send(result);
                return changed;
            }
            Message::Devices(state) => {
                self.report.devices = state;
                self.status = "共有設定を変更しました";
                self.next = Instant::now();
            }
            Message::Links(links, devices, status) => {
                self.report.links = links;
                if let Some(devices) = devices {
                    self.report.devices = devices;
                }
                self.status = status;
                self.next = Instant::now();
            }
            Message::Config(settings) => {
                if !settings.enabled {
                    let _ = browser.sync_call("sync.files.reset", json!({}));
                }
                let same_key = self.settings.account == settings.account;
                self.settings = settings;
                let links = std::mem::take(&mut self.report.links);
                let devices = std::mem::take(&mut self.report.devices);
                self.report = Default::default();
                if same_key {
                    self.report.links = links;
                }
                if self.settings.enabled {
                    self.report.devices = devices;
                }
                self.status = if self.settings.enabled {
                    "準備中"
                } else {
                    IDLE
                };
                self.next = Instant::now();
            }
            Message::Complete(report) => {
                self.status = if report.errors.is_empty() {
                    "同期済み"
                } else {
                    "同期先を確認してください"
                };
                if let Some(reason) = report.links.client.as_ref().and_then(|c| c.stop_reason()) {
                    let _ = browser.sync_call("sync.files.reset", json!({}));
                    self.settings.enabled = false;
                    let _ = self.settings.store(&self.file);
                    self.status = reason;
                    self.report = files::Report {
                        links: report.links,
                        ..Default::default()
                    };
                } else {
                    self.report = report;
                }
            }
            Message::Error(reason) => self.status = reason,
        }
        self.incoming = None;
        self.syncing = false;
        if self.report.links.waiting() {
            self.next = self.next.min(Instant::now() + Duration::from_secs(5));
        }
        if self.stopping {
            self.report.devices.grants.clear();
            self.stopping = false;
            self.next = Instant::now();
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn replica(browser: &mut Browser, settings: &Settings, key: &str) -> files::Report {
        files::cycle(settings, key, &mut |method, p| {
            browser.sync_call(method, p).map_err(|_| ERROR)
        })
        .unwrap()
    }

    #[test]
    fn native_menu_exposes_only_confirmations_and_drops_revoked_device_ids() {
        let root = tempfile::tempdir().unwrap();
        let options = Settings {
            enabled: true,
            folders: vec![Folder {
                id: Uuid::new_v4(),
                path: root.path().to_owned(),
            }],
            ..Settings::default()
        };
        let mut pc = Browser::open(None).unwrap();
        let mut phone = Browser::open(None).unwrap();
        let pc_secret = pc.sync_call("sync.key", json!({})).unwrap()["key"]
            .as_str()
            .unwrap()
            .to_owned();
        let owner = pc.first().unwrap();
        let _ = replica(&mut pc, &options, &pc_secret);
        let qr = pc
            .sync_call("sync.key.qr", json!({"key":pc_secret}))
            .unwrap();
        let joined = phone
            .sync_call(
                "sync.key.join",
                json!({"code":qr["code"],"deviceName":"Phone"}),
            )
            .unwrap();
        let mobile = joined["key"].as_str().unwrap();
        let waiting = replica(&mut phone, &options, mobile);
        assert!(waiting.links.waiting());
        assert_eq!(fs::read_dir(root.path()).unwrap().count(), 1);
        let mut cloud = Cloud::open(root.path());
        cloud.settings.enabled = true;
        cloud.report = waiting;
        assert_eq!(cloud.window(owner)["canShareFiles"], false);
        assert!(cloud.request(owner, "cloud.devices", &json!({})).is_err());
        cloud.report = replica(&mut pc, &options, &pc_secret);
        let visible = cloud.window(owner);
        assert_eq!(visible["canShareFiles"], true);
        let display = &visible["links"];
        let pending = &display["pending"];
        assert_eq!(pending["code"], joined["code"]);
        for secret in [
            "GPR2.",
            "GCS1.",
            mobile,
            &pc_secret,
            qr["code"].as_str().unwrap(),
        ] {
            assert!(!visible.to_string().contains(secret));
        }
        assert!(display.get("posts").is_none() && display.get("prefix").is_none());
        assert!(
            cloud
                .report
                .links
                .edit("cloud.approveDevice", &json!({"id":Uuid::new_v4()}))
                .is_err()
        );
        pc.sync_call(
            "sync.pair.approve",
            json!({"key":pc_secret,"device":pending["id"],
            "code":pending["code"]}),
        )
        .unwrap();
        cloud.report = replica(&mut pc, &options, &pc_secret);
        assert_eq!(cloud.window(owner)["links"]["devices"][0]["name"], "Phone");
        let ready = replica(&mut phone, &options, mobile);
        assert!(ready.links.client.unwrap().status == pairing::Status::Approved);
        let request = json!({"id":pending["id"]});
        assert!(cloud.report.links.edit("cloud.removeKey", &request).is_ok());
        // Local key deletion has no folder dependency, including when the
        // window is closed and the cloud provider is offline.
        let removed = pc
            .sync_call(
                "sync.pair.revoke",
                json!({"key":pc_secret,"device":pending["id"],
            "code":pending["code"]}),
            )
            .unwrap();
        cloud.report.links = pairing::Links::parse(removed).unwrap();
        assert!(
            cloud
                .report
                .links
                .edit("cloud.removeKey", &request)
                .is_err()
        );
        let _ = replica(&mut pc, &options, &pc_secret);
        let end = replica(&mut phone, &options, mobile);
        assert!(end.links.client.unwrap().status == pairing::Status::Revoked);
    }

    #[test]
    fn share_menu_only_contains_mobile_recipients_and_no_connection_details() {
        let state = Devices::from_core(json!({
            "enabled":true, "code":"1234", "grants":[], "routes":[{"address":"10.0.0.1"}],
            "peers":[
                {"name":"PC","id":"a","desktop":true,"routes":[{"address":"10.0.0.2"}]},
                {"name":"Phone","id":"b","desktop":false,"routes":[]}
            ]
        }))
        .unwrap();
        assert_eq!(
            json!(state),
            json!({
                "enabled":true, "code":"1234", "grants":[],
                "peers":[{"name":"Phone","id":"b"}]
            })
        );
    }

    fn enroll(pc: &mut Browser, phone: &mut Browser, key: &str) -> (String, Value) {
        let qr = pc.sync_call("sync.key.qr", json!({"key":key})).unwrap();
        let client = phone
            .sync_call(
                "sync.key.join",
                json!({"code":qr["code"],"deviceName":"Phone"}),
            )
            .unwrap();
        let secret = client["key"].as_str().unwrap();
        let status = phone
            .sync_call("sync.pair.status", json!({"key":secret}))
            .unwrap();
        let mut request = status["client"]["request"].clone();
        request["key"] = json!(key);
        let received = pc.sync_call("sync.pair.receive", request).unwrap();
        let id = &received["pending"]["id"];
        let confirmed = pc
            .sync_call(
                "sync.pair.approve",
                json!({"key":key,"device":id,"code":client["code"]}),
            )
            .unwrap();
        let mut post = confirmed["posts"][0].clone();
        post["key"] = json!(secret);
        phone.sync_call("sync.pair.check", post).unwrap();
        (secret.to_owned(), json!({"key":key,"link":id}))
    }

    #[test]
    fn damaged_file_announcement_does_not_block_browser_sync() {
        let root = tempfile::tempdir().unwrap();
        let options = Settings {
            enabled: true,
            folders: vec![Folder {
                id: Uuid::new_v4(),
                path: root.path().to_owned(),
            }],
            ..Settings::default()
        };
        let mut pc = Browser::open(None).unwrap();
        let key = pc.sync_call("sync.key", json!({})).unwrap()["key"]
            .as_str()
            .unwrap()
            .to_owned();
        let mut phone = Browser::open(None).unwrap();
        let (_, params) = enroll(&mut pc, &mut phone, &key);
        let identity = pc.sync_call("sync.identity", params).unwrap();
        let regular = root.path().join(identity["fileName"].as_str().unwrap());
        let card = regular.with_extension("gfd");
        assert!(!replica(&mut pc, &options, &key).devices.enabled);
        assert!(!card.exists());
        pc.sync_call(
            "sync.files.configure",
            json!({"key":key, "deviceName":"Work PC", "enabled":true}),
        )
        .unwrap();
        let ready = replica(&mut pc, &options, &key);
        assert!(ready.devices.enabled && !ready.device_issue);
        let saved = fs::read_to_string(&card).unwrap();
        assert!(saved.starts_with("GCS1.") && !saved.contains(&key));
        fs::write(&card, "damaged").unwrap();
        let report = replica(&mut pc, &options, &key);
        assert!(report.device_issue && report.errors.is_empty());
        assert!(fs::read_to_string(regular).unwrap().starts_with("GCS1."));
        assert_eq!(fs::read_to_string(card).unwrap(), "damaged");
    }

    #[test]
    fn mirrors_are_independent_and_a_damaged_file_is_never_replaced() {
        let left = tempfile::tempdir().unwrap();
        let right = tempfile::tempdir().unwrap();
        let folders: Vec<_> = [left.path(), right.path()]
            .into_iter()
            .map(|path| Folder {
                id: Uuid::new_v4(),
                path: path.to_owned(),
            })
            .collect();
        let options = Settings {
            enabled: true,
            folders,
            ..Settings::default()
        };
        let mut a = Browser::open(None).unwrap();
        let mut b = Browser::open(None).unwrap();
        let origin = a.first().unwrap();
        let key = a.sync_call("sync.key", json!({})).unwrap()["key"]
            .as_str()
            .unwrap()
            .to_owned();
        assert!(replica(&mut a, &options, &key).errors.is_empty());
        assert_eq!(fs::read_dir(left.path()).unwrap().count(), 0);
        let (client, params) = enroll(&mut a, &mut b, &key);
        assert!(replica(&mut a, &options, &key).errors.is_empty());
        let identity = a.sync_call("sync.identity", params).unwrap();
        let file = identity["fileName"].as_str().unwrap().to_owned();
        let first = fs::read_to_string(right.path().join(&file)).unwrap();
        assert!(first.starts_with("GCS1.") && !first.contains(&key));
        assert!(replica(&mut a, &options, &key).errors.is_empty());
        assert_eq!(fs::read_to_string(left.path().join(&file)).unwrap(), first);
        let unrelated = b.sync_call("sync.key", json!({})).unwrap()["key"]
            .as_str()
            .unwrap()
            .to_owned();
        assert!(replica(&mut b, &options, &unrelated).errors.is_empty());
        assert!(b.profile(origin).is_err());
        fs::write(left.path().join(&file), "damaged").unwrap();
        let report = replica(&mut b, &options, &client);
        assert_eq!(
            report.errors.keys().collect::<Vec<_>>(),
            [&options.folders[0].id]
        );
        assert_eq!(b.profile(origin).unwrap().name, "個人");
        assert_eq!(
            fs::read_to_string(left.path().join(&file)).unwrap(),
            "damaged"
        );
        assert_eq!(fs::read_dir(left.path()).unwrap().count(), 2);
        assert_eq!(fs::read_dir(right.path()).unwrap().count(), 3);
    }

    #[test]
    fn host_receives_no_secrets_or_data_belonging_to_another_profile() {
        let root = tempfile::tempdir().unwrap();
        let mut cloud = Cloud::open(root.path());
        let (owner, other, account) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        cloud.settings.account = Some(account);
        cloud.settings.enabled = true;
        cloud.settings.sections.insert("home".into());
        cloud.settings.folders.push(Folder {
            id: Uuid::new_v4(),
            path: root.path().join("private-path").join("Display"),
        });
        cloud.report.library = json!({
            "groups":[{"profileId":owner,"deviceName":"My device"},{"profileId":other,"deviceName":"Secret"}],
            "homes":[{"profileId":owner,"version":"abc"},{"profileId":other,"version":"secret"}]
        });
        cloud
            .report
            .homes
            .insert(owner, json!({"files":{"a":"first"}}));
        cloud
            .report
            .homes
            .insert(other, json!({"files":{"a":"private"}}));
        let state = cloud.window(owner);
        assert_eq!(state["folders"][0]["name"], "Display");
        for forbidden in [
            account.to_string(),
            other.to_string(),
            "private-path".into(),
            "Secret".into(),
            "files".into(),
        ] {
            assert!(!state.to_string().contains(&forbidden));
        }
        let args = json!({"version":"abc"});
        assert!(cloud.request(owner, "cloud.assets", &args).is_err());
        cloud.settings.approved.insert(owner, "abc".into());
        assert_eq!(
            cloud.request(owner, "cloud.assets", &args).unwrap()["files"]["a"],
            "first"
        );
        assert!(cloud.request(other, "cloud.assets", &args).is_err());
        assert!(
            cloud
                .request(owner, "cloud.assets", &json!({"version":"old"}))
                .is_err()
        );
        assert!(
            cloud
                .request(owner, "cloud.select", &json!({"id":"unknown"}))
                .is_err()
        );
        assert!(cloud.request(owner, "sync.export", &json!({})).is_err());
        cloud.settings.enabled = false;
        assert!(cloud.request(owner, "cloud.assets", &args).is_err());
    }
}
