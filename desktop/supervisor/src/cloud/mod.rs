//! The browser host can request a native prompt, never provide credentials,
//! paths or import/export frames. All provider I/O runs outside the mailbox.
mod files;
mod native;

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
    fn load(file: &Path) -> Result<Self> {
        if file.is_symlink() {
            return Err(CONFIG);
        }
        match fs::read(file) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| CONFIG),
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

enum Action {
    Sync,
    Pick,
    Enable,
    Disable,
    Pair,
    Show,
    Remove(Uuid),
    Select(&'static str, &'static str),
    Approve(Uuid, String),
    Reset(Uuid),
}

enum Message {
    Call(&'static str, Value, SyncSender<Result<Value>>),
    Config(Settings),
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
            next: Instant::now(),
        }
    }

    fn home(&self, owner: Uuid) -> Option<&Value> {
        self.report.library["homes"]
            .as_array()?
            .iter()
            .find(|v| v["profileId"] == json!(owner))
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
            "hasKey":self.settings.account.is_some(),"folders":folders,"groups":groups,"sections":sections,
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
        if self.invalid || self.incoming.is_some() {
            return Err(Fault::unavailable());
        }
        let action = match method {
            "cloud.folder" => Action::Pick,
            "cloud.enable" if !self.settings.enabled && !self.settings.folders.is_empty() => {
                Action::Enable
            }
            "cloud.disable" if self.settings.enabled => Action::Disable,
            "cloud.now" if self.settings.enabled => Action::Sync,
            "cloud.pair" if !self.settings.enabled => Action::Pair,
            "cloud.show" if self.settings.account.is_some() => Action::Show,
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
            let result = if matches!(action, Action::Sync) {
                native::key(&settings)
                    .and_then(|key| files::cycle(&settings, &key, &mut call))
                    .map(Message::Complete)
            } else {
                native::edit(action, settings, &file, &mut call).map(Message::Config)
            };
            let _ = tx.send(result.unwrap_or_else(Message::Error));
        });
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
                let result = browser.sync_call(method, p).map_err(|_| ERROR);
                let changed = result.as_ref().is_ok_and(|v| v["changed"] == true);
                let _ = reply.send(result);
                return changed;
            }
            Message::Config(settings) => {
                self.settings = settings;
                self.report = Default::default();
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
                self.report = report;
            }
            Message::Error(reason) => self.status = reason,
        }
        self.incoming = None;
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
        let file = fs::read_dir(left.path())
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .file_name();
        let first = fs::read_to_string(right.path().join(&file)).unwrap();
        assert!(first.starts_with("GCS1.") && !first.contains(&key));
        assert!(replica(&mut a, &options, &key).errors.is_empty());
        assert_eq!(fs::read_to_string(left.path().join(&file)).unwrap(), first);
        let unrelated = b.sync_call("sync.key", json!({})).unwrap()["key"]
            .as_str()
            .unwrap()
            .to_owned();
        assert_eq!(replica(&mut b, &options, &unrelated).errors.len(), 2);
        assert!(b.profile(origin).is_err());
        fs::write(left.path().join(&file), "damaged").unwrap();
        let report = replica(&mut b, &options, &key);
        assert_eq!(
            report.errors.keys().collect::<Vec<_>>(),
            [&options.folders[0].id]
        );
        assert_eq!(b.profile(origin).unwrap().name, "個人");
        assert_eq!(
            fs::read_to_string(left.path().join(&file)).unwrap(),
            "damaged"
        );
        assert_eq!(fs::read_dir(left.path()).unwrap().count(), 1);
        assert_eq!(fs::read_dir(right.path()).unwrap().count(), 2);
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
