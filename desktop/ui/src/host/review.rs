//! A trusted toolbar and an inert sibling webview. No action to a browser,
//! conversation or file is permitted while reviewing a design.
use super::*;
use crate::protocol::Choice;
use crate::store::Preview;
use base64::{Engine as _, engine::general_purpose::STANDARD};

pub(super) struct Review {
    pub preview: Preview,
    pub design: Design,
    pub role: Role,
    pub settings_page: Option<&'static str>,
    pub appearance: Appearance,
    pub valid: Option<bool>,
}

// Only the host's available controls affect this example. Never copy the
// actual page, profile, directory or conversation into a preview.
pub(super) fn sample(
    role: Role,
    engines: &[Choice],
    agent: bool,
    settings_page: Option<&str>,
) -> Value {
    match role {
        Role::Shell => {
            let icon = STANDARD.encode(include_bytes!("../../../assets/titlebar.png"));
            json!({"profileName":"サンプル","profileAvatar":{"colorHex":"#3D8B63"},"mode":"browser","selected":"1","canAgent":agent,
            "tabs":[{"id":"1","title":"Gargantua","kind":"browser","favicon":icon},
            {"id":"2","title":"エージェント","kind":"agent"},{"id":"3","title":"資料","kind":"directory"},
            {"id":"4","title":"設定","kind":"settings"}],"engine":engines.first().map(|e| &e.id),"engines":engines})
        }
        Role::Agent => {
            json!({"items":[{"id":"project","title":"旅行","kind":"project"},{"id":"1","title":"旅行のしおり","kind":"conversation"},{"id":"2","title":"資料の整理","kind":"conversation"}],
            "provider":"sample","providers":[{"id":"sample","title":"サンプル"}],"canChooseProvider":true,
            "canLoadMore":true,"canLoadEarlier":true,
            "session":"1","title":"旅行のしおり","status":"待機中","canSend":true,
            "model":"","models":[{"id":"","title":"既定のモデル"},{"id":"example","title":"サンプルモデル"}],
            "messages":[{"role":"user","text":"しおりの見出しを考えてください。"},
            {"role":"assistant","text":"「海沿いの街を歩く」はいかがですか。"}]})
        }
        Role::Directory => json!({"crumbs":[{"id":"1","name":"ホーム"},{"id":"2","name":"資料"}],
            "canParent":true,"title":"資料","summary":"3項目","items":[{"id":"1","name":"写真","folder":true},
            {"id":"2","name":"しおり.pdf","detail":"1.6 MB"},{"id":"3","name":"メモ.txt","detail":"241 B"}]}),
        Role::Settings => settings_sample(settings_page),
    }
}

fn settings_sample(screen: Option<&str>) -> Value {
    let mut prefs = match screen {
        Some("settingsDesign") => {
            json!({"page":"design","title":"デザイン","profileLabel":"サンプル"})
        }
        Some("settingsPage") => {
            let list = json!({"id":"bookmarks","title":"ブックマークバー","icon":"bookmarks","items":[
                {"title":"Gargantua","detail":"https://example.org/","controls":[{"title":"開く","kind":"link"}]},
                {"title":"旅行のしおり","detail":"https://example.com/","controls":[{"title":"編集","kind":"action"}]}]});
            #[cfg(target_os = "macos")]
            let groups = json!([
                {"id":"bookmarkView","role":"viewControls","items":[{"controls":[
                    {"id":"0","kind":"select","role":"displayMode","title":"表示形式","value":"list",
                     "options":[{"id":"list","title":"一覧"},{"id":"settings","title":"設定"}]},
                    {"id":"1","kind":"link","title":"ブックマークを追加"},
                    {"id":"2","kind":"link","title":"フォルダを作成"}
                ]}]},
                list
            ]);
            #[cfg(not(target_os = "macos"))]
            let groups = json!([list,{"id":"folders","title":"フォルダ","items":[{"title":"資料","detail":"3 項目"}]}]);
            json!({"page":"bookmarks","title":"ブックマーク","profileLabel":"サンプル","groups":groups})
        }
        _ => json!({}),
    };
    prefs["sections"] = json!([
        {"id":"profile","title":"プロフィール"},{"id":"design","title":"デザイン"},
        {"id":"profiles","title":"プロフィールの管理"},
        {"id":"browser","title":"閲覧エンジン"},{"id":"routing","title":"URL の振り分け"},
        {"id":"bookmarks","title":"ブックマーク"},{"id":"activity","title":"履歴"},
        {"id":"files","title":"ローカルファイル"},{"id":"sync","title":"クラウド同期"},
        {"id":"providers","title":"エージェントハーネス"}
    ]);
    json!({"profileName":"サンプル","profileAvatar":{"colorHex":"#3D8B63"},"profile":"サンプルプロフィール","preferences":prefs})
}

fn open_draft(path: PathBuf) -> Result<()> {
    use std::process::{Command, Stdio};
    #[cfg(windows)]
    let mut cmd = Command::new("explorer.exe");
    #[cfg(target_os = "macos")]
    let mut cmd = Command::new("/usr/bin/open");
    #[cfg(target_os = "linux")]
    let mut cmd = Command::new("xdg-open");
    let mut child = cmd
        .arg(path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| e.to_string())?;
    std::thread::spawn(move || {
        let _ = child.wait();
    });
    Ok(())
}

fn show(
    app: &AppHandle,
    profile: &Profile,
    p: Preview,
    appearance: Option<Appearance>,
) -> Result<()> {
    let design = profile.load(&p.hash)?;
    let mut m = model(app);
    m.review = Some(Review {
        preview: p,
        design,
        role: Role::Shell,
        settings_page: None,
        appearance: appearance.unwrap_or(m.appearance),
        valid: None,
    });
    m.epoch += 1;
    drop(m);
    if let Err(e) = window::arrange(app) {
        restore(app)?;
        return Err(e);
    }
    window::refresh(app);
    Ok(())
}

fn restore(app: &AppHandle) -> Result<()> {
    let mut m = model(app);
    m.pending = None;
    m.review = None;
    m.reload();
    drop(m);
    window::arrange(app)?;
    window::refresh(app);
    Ok(())
}

pub(super) fn reset(app: &AppHandle) -> Result<()> {
    let (profile, name) = {
        let m = model(app);
        (m.profile.clone(), m.state.profile_name.clone())
    };
    let Some(profile) = profile else {
        return Err("通常プロフィールで利用できます".into());
    };
    if ask(
        "標準のデザインに戻しますか？",
        &format!("「{name}」の4画面を標準に戻します。編集用のファイルは残ります。"),
    ) {
        profile.reset()?;
        restore(app)?;
    }
    Ok(())
}

pub(super) fn edit(app: &AppHandle, a: &Action) -> Result<()> {
    let m = model(app);
    let profile = m.profile.clone().ok_or("通常プロフィールで利用できます")?;
    let revision = m.revision.clone();
    drop(m);
    let design = match a.kind.as_str() {
        "appearance" => {
            let appearance = Appearance::parse(&a.id)?;
            profile.set_appearance(appearance)?;
            model(app).appearance = appearance;
            window::refresh(app);
            return Ok(());
        }
        "reset" => return reset(app),
        "draft" => return open_draft(profile.draft()?),
        "export" => {
            let Some(path) = pick(FileAction::Export) else {
                return Ok(());
            };
            return profile.current()?.1.export(&path);
        }
        "import" => {
            let Some(path) = pick(FileAction::Import) else {
                return Ok(());
            };
            Design::import(&path)?
        }
        "palette" | "clearPalette" => {
            let mut design = profile.current()?.1;
            crate::palette::recolor(
                &mut design,
                (a.kind == "palette").then_some(a.value.as_str()),
            )?;
            design
        }
        "preview" => profile.read_draft()?,
        "rollback" => profile.load(&profile.revision()?.previous)?,
        "review" => {
            let p = profile.pending()?.ok_or("適用待ちのデザインはありません")?;
            return show(app, &profile, p, None);
        }
        _ => return Err("未対応の操作です".into()),
    };
    if model(app).epoch != a.epoch {
        return Err("画面が切り替わりました".into());
    }
    let preview = profile.preview(&revision, &design)?;
    let appearance = if a.kind == "palette" {
        Appearance::parse(&a.id).ok()
    } else {
        None
    };
    show(app, &profile, preview, appearance)
}

pub(super) fn action(app: &AppHandle, kind: &str, token: &str) -> Result<()> {
    let mut m = model(app);
    let profile = m.profile.clone().ok_or("通常プロフィールが必要です")?;
    let name = m.state.profile_name.clone();
    let review = m
        .review
        .as_mut()
        .filter(|r| r.preview.token == token)
        .ok_or("プレビューが終了しました")?;
    if !matches!(kind, "apply" | "cancel") {
        // The preview owns its mode. Changing it never writes either the
        // active profile preference or the two CSS palettes.
        if let Ok(appearance) = Appearance::parse(kind) {
            review.appearance = appearance;
        } else {
            (review.role, review.settings_page) = match kind {
                "settingsDesign" => (Role::Settings, Some("settingsDesign")),
                "settingsPage" => (Role::Settings, Some("settingsPage")),
                _ => (Role::parse(kind)?, None),
            };
        }
        if review.role == Role::Shell {
            review.valid = None;
        }
        m.epoch += 1;
        drop(m);
        window::refresh(app);
        return Ok(());
    }
    let hash = review.preview.hash.clone();
    let valid = review.valid == Some(true);
    drop(m);
    match kind {
        "cancel" => {
            let result = profile.cancel(token);
            restore(app)?;
            result
        }
        "apply" if valid => {
            if !ask(
                "デザインを適用しますか？",
                &format!(
                    "通常プロフィール「{name}」の外枠、エージェント、フォルダ、設定を変更します。配布元と表示内容を確認してください。"
                ),
            ) {
                return Ok(());
            }
            if !model(app)
                .review
                .as_ref()
                .is_some_and(|r| r.preview.token == token)
            {
                return Err("プレビューが失効しました".into());
            }
            profile.request(token)?;
            profile.confirm(token, &hash)?;
            restore(app)
        }
        _ => Err("外枠の表示領域を確認してください".into()),
    }
}

/// CLI and MCP can stage a preview and ask for a review. They cannot take
/// over the window or force the user to click through a prompt.
pub(super) fn poll(app: &AppHandle) {
    let m = model(app);
    let Some(profile) = m.profile.clone() else {
        return;
    };
    let Ok(rev) = profile.revision() else { return };
    let pending = profile.pending().ok().flatten();
    if m.revision != rev.id
        || m.review
            .as_ref()
            .is_some_and(|r| !pending.as_ref().is_some_and(|p| p.token == r.preview.token))
    {
        drop(m);
        report(restore(app));
        return;
    }
    let token = pending.filter(|p| p.requested).map(|p| p.token);
    if m.pending != token {
        drop(m);
        model(app).pending = token;
        window::title(app);
        window::refresh_one(app, "settings");
        window::refresh_one(app, "shell");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn sample_does_not_advertise_an_unavailable_browser_engine() {
        let choice = |id: &str, title: &str| Choice {
            id: id.into(),
            title: title.into(),
        };
        let chromium = [choice("org.gargantua.engine.chromium", "Chromium")];
        let one = sample(Role::Shell, &chromium, false, None);
        assert_eq!(one["engines"], json!(chromium));
        assert_eq!(one["engine"], chromium[0].id);
        assert_eq!(one["canAgent"], false);
        let both = [
            choice("org.gargantua.engine.webkit", "WebKit"),
            chromium[0].clone(),
        ];
        assert_eq!(
            sample(Role::Shell, &both, true, None)["engines"],
            json!(both)
        );
    }
}
