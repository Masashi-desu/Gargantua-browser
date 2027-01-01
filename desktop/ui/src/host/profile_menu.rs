//! Choosing a profile for an external link crosses a profile boundary.
//! Neither the prompt nor a valid response can be created by a webview.
use super::*;
use crate::protocol::ProfileMenu;
use tauri::menu::{ContextMenu, Menu, MenuItem};

pub(super) struct Popup {
    _menu: Menu<tauri::Wry>,
    prefix: String,
    prompt: ProfileMenu,
}

fn label(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .replace('&', "&&")
}

pub(super) fn show(app: &AppHandle) -> Result<()> {
    let prompt = {
        let m = model(app);
        if m.review.is_some() || m.state.native() {
            return Ok(());
        }
        let Some(menu) = m.state.profile_menu.clone() else {
            return Ok(());
        };
        menu
    };
    let window = app
        .get_window("gargantua")
        .ok_or("ウインドウがありません")?;
    let prefix = format!("profile-{}-", uuid::Uuid::new_v4());
    let menu = Menu::new(app).map_err(|e| e.to_string())?;
    let add = |key: &str, title: &str| -> Result<()> {
        let item = MenuItem::with_id(
            app,
            format!("{prefix}{key}"),
            label(title),
            key != "title",
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        menu.append(&item).map_err(|e| e.to_string())
    };
    if prompt.request.is_empty() {
        add("title", "通常のプロフィールを開く")?;
    } else {
        add("title", &format!("{} を開くプロフィール", prompt.origin))?;
    }
    for choice in &prompt.choices {
        add(&choice.id, &choice.title)?;
    }
    add("cancel", "キャンセル")?;
    let mut m = model(app);
    if m.state.profile_menu.as_ref() != Some(&prompt) || m.review.is_some() {
        return Ok(());
    }
    m.announce_profile_menu = false;
    m.profile_menu = Some(Popup {
        _menu: menu.clone(),
        prefix,
        prompt,
    });
    drop(m);
    menu.popup(window).map_err(|e| e.to_string())
}

pub(super) fn choose(app: &AppHandle, key: &str) {
    let mut m = model(app);
    let Some(menu) = m.profile_menu.as_ref() else {
        return;
    };
    let Some(id) = key.strip_prefix(&menu.prefix) else {
        return;
    };
    if m.review.is_some() || m.state.profile_menu.as_ref() != Some(&menu.prompt) {
        return;
    }
    let target = if id == "cancel" {
        if menu.prompt.request.is_empty() {
            return;
        }
        ""
    } else if menu.prompt.choices.iter().any(|choice| choice.id == id) {
        id
    } else {
        return;
    };
    let event = json!({"kind":"chooseProfile", "request":menu.prompt.request, "id":target,
        "profile":m.state.profile,"selected":m.state.selected});
    m.profile_menu = None;
    drop(m);
    emit(app, event, 0);
}
