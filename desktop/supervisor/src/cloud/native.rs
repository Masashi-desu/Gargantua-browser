use super::*;
use std::{
    io::Write,
    process::{Command, Stdio},
};

const UI: &str = "同期の確認画面を開けません";
const ACCOUNT: &str = "OS の資格情報ストアまたは同期キーを確認してください";

fn helper(action: &str, input: &str) -> Result<String> {
    let exe = std::env::current_exe()
        .map_err(|_| UI)?
        .with_file_name(if cfg!(windows) {
            "gargantua-sync.exe"
        } else {
            "gargantua-sync"
        });
    if !exe.is_file() || exe.is_symlink() {
        return Err(UI);
    }
    let mut command = Command::new(exe);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x08000000); // CREATE_NO_WINDOW (the helper uses native dialogs)
    }
    let mut process = command
        .arg(action)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| UI)?;
    let write = writeln!(process.stdin.take().ok_or(UI)?, "{input}");
    let output = process.wait_with_output().map_err(|_| UI)?;
    write.map_err(|_| UI)?;
    match output.status.code() {
        Some(0) => String::from_utf8(output.stdout).map_err(|_| UI),
        Some(1) => Err("キャンセルしました"),
        _ => Err(ACCOUNT),
    }
}

pub(crate) fn provider_key(provider: &str, path: &Path) -> Option<String> {
    let name = match provider {
        "groq" => "Groq",
        "openrouter" => "OpenRouter",
        "google" => "Google AI Studio (Gemini API)",
        // The core already verified this ID against the active OpenCode catalog.
        id if (1..=128).contains(&id.len())
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b)) =>
        {
            id
        }
        _ => return None,
    };
    let prompt = format!(
        "{name} の利用条件に同意し、本人の API キーを OpenCode に登録します（{}）。",
        path.display()
    );
    helper("provider-key", &prompt).ok()
}

pub(super) fn key(settings: &Settings) -> Result<String> {
    helper("read", &settings.account.ok_or(ACCOUNT)?.to_string())
}

/// The CEF host only requests a dialog. Neither the secret nor the QR
/// pixels go back to that host, its renderer or the settings file.
pub(super) fn confirm(prompt: &str) -> Result<()> {
    helper("confirm", prompt).map(|_| ())
}

pub(super) fn show(
    secret: &str,
    qr: bool,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<()> {
    confirm(
        "端末の登録コードを表示しますか？ 発行から 10 分間、1 台のみ登録できます。申請が届いたらクラウド同期メニューで確認コードを照合してください。",
    )?;
    let data = call("sync.key.qr", json!({"key":secret}))?;
    if qr {
        helper("qr", data["modules"].as_str().ok_or(ERROR)?)?;
    } else {
        helper("show", data["code"].as_str().ok_or(ERROR)?)?;
    }
    Ok(())
}

pub(super) fn edit(
    action: Action,
    mut settings: Settings,
    file: &Path,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<Settings> {
    let mut new_key = None;
    match action {
        Action::Pick => {
            let path = PathBuf::from(helper("folder", "")?);
            let canonical = fs::canonicalize(&path).map_err(|_| CONFIG)?;
            if !files::safe_dir(&path)
                || settings
                    .folders
                    .iter()
                    .any(|f| fs::canonicalize(&f.path).ok().as_ref() == Some(&canonical))
                || file
                    .parent()
                    .and_then(|dir| fs::canonicalize(dir).ok())
                    .is_none_or(|home| canonical.starts_with(&home) || home.starts_with(&canonical))
            {
                return Err("別の専用フォルダを選択してください");
            }
            if settings.enabled {
                helper(
                    "confirm",
                    "このフォルダにも暗号化した閲覧データを同期しますか？",
                )?;
            }
            settings.folders.push(Folder {
                id: Uuid::new_v4(),
                path,
            });
        }
        Action::Enable => {
            helper(
                "confirm",
                "PC で承認した端末と通常プロフィールのデータを暗号化して同期します。別の PC に参加するときは先に登録コードを入力してください。同期を開始しますか？",
            )?;
            if settings.account.is_none() {
                new_key = Some(
                    call("sync.key", json!({}))?["key"]
                        .as_str()
                        .ok_or(ERROR)?
                        .to_owned(),
                );
            } else {
                key(&settings)?;
            }
            settings.enabled = true;
        }
        Action::Disable => {
            settings.enabled = false;
        }
        Action::Pair => {
            if settings.account.is_some()
                && !pairing::Links::get(&key(&settings)?, call)?.can_join()
            {
                return Err("端末を管理している PC のキーは置き換えられません");
            }
            let entry = helper("pair", "")?;
            let key = call(
                "sync.key.join",
                json!({"code":entry,"deviceName":settings.name()}),
            )?["key"]
                .as_str()
                .ok_or(ERROR)?
                .to_owned();
            settings.approved.clear();
            new_key = Some(key);
        }
        Action::Remove(id) => {
            helper(
                "confirm",
                "同期先を外しますか？ 暗号化された既存ファイルはフォルダに残ります。",
            )?;
            settings.folders.retain(|f| f.id != id);
            settings.enabled &= !settings.folders.is_empty();
        }
        Action::Select(id, label) => {
            if !settings.sections.remove(id) {
                helper(
                    "confirm",
                    &format!("「{label}」をすべての同期先に送信し、他の端末からも受信しますか？"),
                )?;
                settings.sections.insert(id.to_string());
            }
        }
        Action::Approve(id, version) => {
            helper(
                "confirm",
                "受信したカスタムホームをこのプロフィールに適用しますか？ 信頼する端末のファイルだけを使用してください。スクリプトと外部接続は無効です。",
            )?;
            settings.approved.insert(id, version);
        }
        Action::Reset(id) => {
            settings.approved.remove(&id);
        }
        Action::Sync
        | Action::Devices(_)
        | Action::Show
        | Action::ShowQr
        | Action::EditLink(_)
        | Action::ViewLinks => return Err(ERROR),
    }
    if let Some(key) = new_key {
        let id = Uuid::new_v4();
        let old = settings.account.replace(id);
        helper("store", &format!("{id}\n{key}"))?;
        if let Err(reason) = settings.store(file) {
            let _ = helper("forget", &id.to_string());
            return Err(reason);
        }
        if let Some(old) = old {
            let _ = helper("forget", &old.to_string());
        }
    } else {
        settings.store(file)?;
    }
    Ok(settings)
}

pub(super) fn devices(
    edit: DeviceAction,
    settings: &Settings,
    call: &mut impl FnMut(&'static str, Value) -> Result<Value>,
) -> Result<Devices> {
    let secret = key(settings)?;
    let mut params = json!({"key":secret,"deviceName":format!("{} {}", if cfg!(windows){"Windows"}else{"Linux"}, &settings.device.to_string()[..4])});
    let method = match edit {
        DeviceAction::Configure(enabled) => {
            if enabled {
                helper(
                    "confirm",
                    "端末名、公開鍵、共有中の LAN・VPN 接続先を暗号化して同期します。相手ごとに利用範囲を選べます。共有機能をオンにしますか？",
                )?;
                call("sync.identity", params.clone())?;
            }
            params["enabled"] = json!(enabled);
            "sync.files.configure"
        }
        DeviceAction::Trust(peer) => {
            helper(
                "confirm",
                &format!(
                    "「{}」を自分の端末として登録しますか？ 確認コード {} を相手の画面と照合してください。ホーム全体の書類を読み取り、追加・上書き・名前変更・移動・ゴミ箱への移動ができます。今後追加されるファイルや個人情報も対象です。ファイル共有では隠し項目・リンク・一部の鍵ファイルなどを除外します。この PC で有効なすべてのハーネス（Codex・Grok Build・OpenCode）で、全プロジェクトと会話の閲覧・送信も許可します。各エージェントは自身の権限でコマンドを実行し、共有範囲外のファイルも変更できます。再起動後も有効です。紛失時はこの端末のアクセスを解除してください。",
                    peer.name, peer.id
                ),
            )?;
            params["peer"] = json!(peer.id);
            params["home"] = json!(true);
            params["writable"] = json!(true);
            params["external"] = json!(true);
            "sync.files.trust"
        }
        DeviceAction::Forget(peer) => {
            params["peer"] = json!(peer.id);
            "sync.files.forget"
        }
        DeviceAction::Share {
            peer,
            home,
            writable,
        } => {
            let access = if writable {
                "読み書き（上書き・名前変更・移動・ゴミ箱への移動を含む）"
            } else {
                "読み取りのみ"
            };
            params["writable"] = json!(writable);
            let scope = if home {
                params["home"] = json!(true);
                "ホームフォルダ全体（書類、デスクトップ、ダウンロードなど）".to_string()
            } else {
                let selected = helper("share-folder", "")?;
                if selected.chars().any(char::is_control) || !Path::new(&selected).is_absolute() {
                    return Err(CONFIG);
                }
                params["path"] = json!(selected);
                format!("フォルダ「{selected}」")
            };
            helper(
                "confirm",
                &format!(
                    "確認コード {} を相手の端末と照合してください。「{}」に{scope}の{access}を許可しますか？ Gargantua を終了するまで、今後追加されるファイルも読み取り・保存できます。隠し項目、AppData、リンク、代表的な鍵ファイルなどを除外しますが、通常の書類の個人情報やパスワードも読めます。",
                    peer.id, peer.name
                ),
            )?;
            params["peer"] = json!(peer.id);
            "sync.files.grant"
        }
        DeviceAction::Revoke(id) => {
            params["id"] = json!(id);
            "sync.files.revoke"
        }
    };
    Devices::from_core(call(method, params)?)
}
