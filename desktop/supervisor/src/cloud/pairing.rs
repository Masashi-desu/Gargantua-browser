//! The UI sees display names, confirmation codes and opaque device IDs.
//! Requests, invitation prefixes and encrypted posts never reach CEF.
use super::*;

type Call<'a> = dyn FnMut(&'static str, Value) -> Result<Value> + 'a;

#[derive(Deserialize, Serialize, Default)]
pub(super) struct Links {
    devices: Vec<Linked>,
    pending: Option<Linked>,
    #[serde(skip_serializing)]
    prefix: Option<String>,
    expires: Option<u64>,
    pub client: Option<Client>,
    #[serde(skip_serializing)]
    posts: Vec<Post>,
}

#[derive(Clone, Deserialize, Serialize)]
struct Linked {
    id: Uuid,
    #[serde(skip_serializing)]
    replacing: Option<Uuid>,
    name: String,
    code: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "lowercase")]
pub(super) enum Status {
    Pending,
    Approved,
    Rejected,
    Revoked,
    Expired,
}

#[derive(Deserialize, Serialize)]
pub(super) struct Client {
    code: String,
    pub status: Status,
    #[serde(skip_serializing)]
    request: Post,
}

impl Client {
    pub fn stop_reason(&self) -> Option<&'static str> {
        match self.status {
            Status::Rejected => Some("管理 PC で登録申請が拒否されました"),
            Status::Revoked => Some("管理 PC でこの端末の同期キーが削除されました"),
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Post {
    file_name: String,
    payload: String,
}

pub(super) struct Edit {
    prompt: String,
    method: &'static str,
    params: Value,
}

impl Edit {
    pub fn apply(self, settings: &Settings, call: &mut Call<'_>) -> Result<Links> {
        native::confirm(&self.prompt)?;
        let mut params = self.params;
        params["key"] = json!(native::key(settings)?);
        Links::parse(call(self.method, params)?)
    }
}

impl Links {
    pub fn parse(value: Value) -> Result<Self> {
        serde_json::from_value(value).map_err(|_| ERROR)
    }

    pub fn get(key: &str, call: &mut Call<'_>) -> Result<Self> {
        Self::parse(call("sync.pair.status", json!({"key":key}))?)
    }

    pub fn waiting(&self) -> bool {
        self.expires.is_some()
            || self
                .client
                .as_ref()
                .is_some_and(|c| c.status == Status::Pending)
    }

    pub fn can_join(&self) -> bool {
        self.devices.is_empty() && self.expires.is_none() && self.pending.is_none()
    }

    pub fn channels(&self) -> Vec<Option<Uuid>> {
        if let Some(client) = &self.client {
            return if client.status == Status::Approved {
                vec![None]
            } else {
                vec![]
            };
        }
        self.devices.iter().map(|link| Some(link.id)).collect()
    }

    // Rebind every menu selection to the exact code currently shown. The
    // core checks it again after the native confirmation dialog returns.
    pub fn edit(&self, method: &str, p: &Value) -> CoreResult<Edit> {
        let (action, prompt, params) = match method {
            "cloud.removeKey" => {
                let device = self
                    .devices
                    .iter()
                    .find(|d| p["id"] == json!(d.id))
                    .ok_or_else(Fault::denied)?;
                (
                    "sync.pair.revoke",
                    format!(
                        "「{}」({}) のキーを削除しますか？ この PC との同期とファイル共有をすぐに停止します。取得済みのデータは相手に残ります。再登録には新しい QRコードが必要です。",
                        device.name, device.code
                    ),
                    json!({"device":device.id,"code":device.code}),
                )
            }
            "cloud.approveDevice" | "cloud.rejectDevice" => {
                let device = self
                    .pending
                    .as_ref()
                    .filter(|d| p["id"] == json!(d.id))
                    .ok_or_else(Fault::denied)?;
                let params =
                    json!({"device":device.id,"code":device.code,"replacing":device.replacing});
                if method == "cloud.approveDevice" {
                    let warning = if device.replacing.is_some() {
                        " この端末の以前のキーとファイル共有の許可を取り消して再登録します。"
                    } else {
                        ""
                    };
                    (
                        "sync.pair.approve",
                        format!(
                            "「{}」の確認コード {} が一致していますか？ 一致した場合のみ承認してください。{}",
                            device.name,
                            device.code.to_uppercase(),
                            warning
                        ),
                        params,
                    )
                } else {
                    (
                        "sync.pair.cancel",
                        format!(
                            "「{}」の登録申請を拒否して、この登録コードを無効にしますか？",
                            device.name
                        ),
                        params,
                    )
                }
            }
            "cloud.cancelCode" if self.prefix.is_some() => (
                "sync.pair.cancel",
                "現在の登録コードを無効にしますか？".into(),
                json!({"prefix":self.prefix}),
            ),
            _ => return Err(Fault::denied()),
        };
        Ok(Edit {
            prompt,
            method: action,
            params,
        })
    }

    pub fn exchange(&mut self, root: &Path, key: &str, call: &mut Call<'_>) -> Result<bool> {
        if !files::safe_dir(root) {
            return Err(files::PROVIDER);
        }
        if let Some(client) = &self.client {
            if client.stop_reason().is_some() {
                return Ok(false);
            }
            let post = &client.request;
            match post.existing(root)? {
                Some(payload) if payload != post.payload => {
                    *self = Self::parse(call(
                        "sync.pair.check",
                        json!({"key":key,"fileName":post.file_name,"payload":payload}),
                    )?)?;
                }
                None if client.status == Status::Pending => post.save(root, None)?,
                _ => (),
            }
            return Ok(self
                .client
                .as_ref()
                .is_some_and(|c| c.status == Status::Approved));
        }
        if let Some(prefix) = &self.prefix {
            for name in files::files(root, prefix, ".gfd")? {
                if let Ok(payload) = files::load(&root.join(&name))
                    && payload.starts_with("GPR2.")
                    && let Ok(next) = call(
                        "sync.pair.receive",
                        json!({"key":key,"fileName":name,"payload":payload}),
                    )
                {
                    *self = Self::parse(next)?;
                    break;
                }
            }
        }
        let mut result = Ok(true);
        for post in &self.posts {
            if let Err(reason) = post.publish(root) {
                result = Err(reason);
            }
        }
        result
    }
}

impl Post {
    fn existing(&self, root: &Path) -> Result<Option<String>> {
        if !files::valid_name(&self.file_name, ".gfd") {
            return Err(ERROR);
        }
        let path = root.join(&self.file_name);
        if path.try_exists().map_err(|_| files::PROVIDER)? {
            files::load(&path).map(Some)
        } else {
            Ok(None)
        }
    }

    fn save(&self, root: &Path, prior: Option<&str>) -> Result<()> {
        files::save(&root.join(&self.file_name), &self.payload, prior)
    }

    fn publish(&self, root: &Path) -> Result<()> {
        let old = self.existing(root)?;
        if old.as_ref() != Some(&self.payload) {
            self.save(root, old.as_deref())?;
        }
        Ok(())
    }
}
