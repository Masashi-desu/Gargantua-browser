//! A trusted toolbar and an isolated sample webview. Gallery interactions
//! stay local and cannot dispatch browser, settings, conversation or file actions.
use super::*;
use crate::protocol::Choice;
use crate::store::Preview;
use base64::{Engine as _, engine::general_purpose::STANDARD};

pub(super) struct Review {
    pub token: String,
    // Only staged candidates have a hash and can be applied or cancelled on disk.
    pub candidate_hash: Option<String>,
    pub design: Design,
    pub role: Role,
    pub settings_page: Option<&'static str>,
    pub appearance: Appearance,
    pub valid: Option<bool>,
}

// Only the host's available controls affect this example. Never copy the
// actual page, profile, directory or conversation into a preview.
fn sample(role: Role, engines: &[Choice], agent: bool, settings_page: Option<&str>) -> Value {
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
            "provider":"sample","providers":[{"id":"sample","title":"サンプル"},{"id":"local","title":"ローカル"}],"canChooseProvider":true,
            "canLoadMore":true,"canLoadEarlier":true,
            "session":"1","title":"旅行のしおり","status":"待機中","canSend":true,
            "canChooseModel":true,"model":"","models":[{"id":"","title":"既定のモデル"},{"id":"example","title":"サンプルモデル","provider":"サンプル"}],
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
            let items = [
                ("Gargantua", "https://example.org/"),
                ("旅行のしおり", "フォルダ"),
                ("資料", "https://example.com/"),
            ];
            let rows = items.iter().enumerate().map(|(index, (title, detail))| {
                let mut controls = vec![
                    json!({"title":"開く","kind":"link"}),
                    json!({"title":"編集","kind":"link"}),
                ];
                if cfg!(target_os = "macos") {
                    controls.push(json!({"title":"上へ","kind":"action","disabled":index == 0}));
                    controls.push(json!({"title":"下へ","kind":"action","disabled":index + 1 == items.len()}));
                }
                controls.push(json!({"title":"削除","kind":"danger"}));
                json!({"title":title,"detail":detail,"controls":controls})
            }).collect::<Vec<_>>();
            let list = json!({"id":"bookmarks","title":"ブックマークバー","icon":"bookmarks","detail":"3 件","items":rows});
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
    let mut sections = vec![
        ("profile", "プロフィール"),
        ("design", "デザイン"),
        ("browser", "閲覧エンジン"),
        ("bookmarks", "ブックマーク"),
        ("profiles", "プロフィールの管理"),
        ("routing", "URL の振り分け"),
        ("files", "ローカルファイル"),
        ("sync", "クラウド同期"),
        ("providers", "エージェントハーネス"),
    ];
    #[cfg(target_os = "macos")]
    sections.extend([
        ("launcher", "ランチャー"),
        ("permissions", "権限"),
        ("extensions", "拡張機能"),
        ("activity", "履歴とダウンロード"),
        ("database", "データベース"),
        ("workspace", "ワークスペース"),
        ("packages", "拡張機能パッケージ"),
        ("editor", "ワークスペースエディタ"),
        ("automation", "Automation"),
    ]);
    #[cfg(not(target_os = "macos"))]
    sections.extend([
        ("favorites", "お気に入り"),
        ("activity", "履歴"),
        ("downloads", "ダウンロード"),
    ]);
    prefs["sections"] = sections
        .into_iter()
        .map(|(id, title)| json!({"id":id,"title":title}))
        .collect();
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

impl Review {
    fn current(model: &Model) -> Self {
        Self {
            token: uuid::Uuid::new_v4().to_string(),
            candidate_hash: None,
            design: model.design.clone(),
            role: Role::Shell,
            settings_page: None,
            appearance: model.appearance,
            valid: None,
        }
    }

    fn select(&mut self, kind: &str) -> Result<()> {
        if let Ok(appearance) = Appearance::parse(kind) {
            self.appearance = appearance;
        } else {
            (self.role, self.settings_page) = match kind {
                "settingsDesign" => (Role::Settings, Some("settingsDesign")),
                "settingsPage" => (Role::Settings, Some("settingsPage")),
                "components" => (Role::Settings, Some("components")),
                _ => (Role::parse(kind)?, None),
            };
        }
        if self.role == Role::Shell {
            self.valid = None;
        }
        Ok(())
    }

    pub fn data(&self, engines: &[Choice], agent: bool) -> Value {
        let mut data = sample(self.role, engines, agent, self.settings_page);
        if self.role == Role::Settings {
            data["hasColors"] = json!(crate::palette::has_colors(&self.design));
        }
        if self.settings_page == Some("components") {
            data["components"] = crate::ROLES
                .into_iter()
                .map(|role| {
                    let mut screen = json!({"role":role, "slots":role.components()});
                    if role != Role::Settings {
                        screen["css"] = json!(self.design.screen(role).css);
                        screen["data"] = sample(role, engines, agent, None);
                    }
                    screen
                })
                .collect();
        }
        data
    }
}

fn show(app: &AppHandle, review: Review) -> Result<()> {
    let mut m = model(app);
    m.review = Some(review);
    m.epoch += 1;
    drop(m);
    if let Err(e) = window::arrange(app) {
        restore(app)?;
        return Err(e);
    }
    window::refresh(app);
    Ok(())
}

fn show_candidate(app: &AppHandle, profile: &Profile, p: Preview) -> Result<()> {
    let design = profile.load(&p.hash)?;
    let review = Review {
        token: p.token,
        candidate_hash: Some(p.hash),
        design,
        role: Role::Shell,
        settings_page: None,
        appearance: model(app).appearance,
        valid: None,
    };
    show(app, review)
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
    if a.kind == "preview" && a.value.is_empty() {
        let review = Review::current(&m);
        drop(m);
        return show(app, review);
    }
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
        "preview" | "clearPalette" => {
            // Use the visible layout even when the host is showing a fallback.
            let mut design = model(app).design.clone();
            crate::palette::recolor(
                &mut design,
                (a.kind == "preview").then_some(a.value.as_str()),
            )?;
            design
        }
        "importDraft" => profile.read_draft()?,
        "rollback" => profile.load(&profile.revision()?.previous)?,
        "review" => {
            let p = profile.pending()?.ok_or("適用待ちのデザインはありません")?;
            return show_candidate(app, &profile, p);
        }
        _ => return Err("未対応の操作です".into()),
    };
    if model(app).epoch != a.epoch {
        return Err("画面が切り替わりました".into());
    }
    let preview = profile.preview(&revision, &design)?;
    show_candidate(app, &profile, preview)
}

pub(super) fn action(app: &AppHandle, kind: &str, token: &str) -> Result<()> {
    let mut m = model(app);
    let profile = m.profile.clone().ok_or("通常プロフィールが必要です")?;
    let name = m.state.profile_name.clone();
    let review = m
        .review
        .as_mut()
        .filter(|r| r.token == token)
        .ok_or("プレビューが終了しました")?;
    if !matches!(kind, "apply" | "cancel") {
        review.select(kind)?;
        m.epoch += 1;
        drop(m);
        window::refresh(app);
        return Ok(());
    }
    let Some(hash) = review.candidate_hash.clone() else {
        if kind != "cancel" {
            return Err("適用中のデザインです".into());
        }
        // Viewing the current design must not replace a pending CLI proposal,
        // reset the tab list or reload any settings from disk.
        m.review = None;
        m.epoch += 1;
        drop(m);
        window::arrange(app)?;
        window::refresh(app);
        return Ok(());
    };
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
            if !model(app).review.as_ref().is_some_and(|r| r.token == token) {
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
        || m.review.as_ref().is_some_and(|r| {
            r.candidate_hash.is_some() && !pending.as_ref().is_some_and(|p| p.token == r.token)
        })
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
    fn current_preview_uses_the_visible_design_without_replacing_drafts_or_proposals() {
        let root = tempfile::tempdir().unwrap();
        let profile = Profile::create(root.path(), uuid::Uuid::new_v4()).unwrap();
        let draft = profile.read_draft().unwrap();
        let mut design = draft.clone();
        design
            .replace("shell/style.css", ".workspace { gap: 11px; }".into())
            .unwrap();
        crate::palette::recolor(&mut design, Some("#112233 #fafafa #080808")).unwrap();
        let applied = profile.preview("default", &design).unwrap();
        profile.request(&applied.token).unwrap();
        profile.confirm(&applied.token, &applied.hash).unwrap();
        let proposal = profile
            .preview(&profile.revision().unwrap().id, &draft)
            .unwrap();
        profile.request(&proposal.token).unwrap();
        let mut model = Model {
            profile: Some(profile.clone()),
            ..Default::default()
        };
        model.reload();

        let mut review = Review::current(&model);
        assert_eq!(review.design, design);
        assert!(review.candidate_hash.is_none());
        review.select("settingsDesign").unwrap();
        assert_eq!(review.data(&[], false)["hasColors"], true);
        review.select("dark").unwrap();
        assert_eq!(model.appearance, Appearance::System);
        assert_eq!(profile.read_draft().unwrap(), draft);
        assert_eq!(profile.pending().unwrap().unwrap().token, proposal.token);
    }

    #[test]
    fn component_samples_cover_the_public_slots_without_changing_shell_validation() {
        let mut review = Review::current(&Model::default());
        review
            .design
            .replace("agent/style.css", ".message { gap: 9px; }".into())
            .unwrap();
        review.valid = Some(false);
        review.select("components").unwrap();
        review.select("light").unwrap();
        assert_eq!(review.role, Role::Settings);
        assert_eq!(review.settings_page, Some("components"));
        assert_eq!(review.valid, Some(false));
        let data = review.data(&[], false);
        let screens = data["components"].as_array().unwrap();
        assert_eq!(screens.len(), crate::ROLES.len());
        for (role, screen) in crate::ROLES.into_iter().zip(screens) {
            assert_eq!(screen["role"], role.name());
            assert_eq!(screen["slots"], json!(role.components()));
            if role != Role::Settings {
                assert_eq!(screen["css"], review.design.screen(role).css);
                assert_eq!(screen["data"], sample(role, &[], false, None));
            }
        }
        assert!(review.select("unknown").is_err());
        review.select("settings").unwrap();
        assert!(review.data(&[], false).get("components").is_none());
        review.select("shell").unwrap();
        assert_eq!(review.valid, None);
    }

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
