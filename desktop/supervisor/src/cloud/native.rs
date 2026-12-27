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

pub(super) fn key(settings: &Settings) -> Result<String> {
    helper("read", &settings.account.ok_or(ACCOUNT)?.to_string())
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
                "選択したすべての同期先と通常プロフィールのデータを暗号化して統合します。ほかの端末に参加するときは先にキーを入力してください。同期を開始しますか？",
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
            let key = helper("pair", "")?;
            call("sync.identity", json!({"key":key}))?;
            settings.approved.clear();
            new_key = Some(key);
        }
        Action::Show => {
            helper(
                "confirm",
                "同期キーを表示しますか？ このキーを他人に見せないでください。",
            )?;
            helper("show", &key(&settings)?)?;
            return Ok(settings);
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
        Action::Sync => return Err(ERROR),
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
