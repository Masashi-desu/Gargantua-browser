//! The document can request a menu for a visible item. Only a native
//! selection on that menu can request an operation outside this browser.
use super::*;
use tauri::menu::{ContextMenu, Menu, MenuItem};

pub(super) struct Popup {
    _menu: Menu<tauri::Wry>,
    action: Action,
    prefix: String,
    file: bool,
}

pub(super) fn show(app: &AppHandle, action: Action) -> Result<()> {
    let m = model(app);
    let group = if action.kind == "entryMenu" {
        "items"
    } else {
        "crumbs"
    };
    let item = m.state.directory[group]
        .as_array()
        .and_then(|items| items.iter().find(|i| i["id"] == action.id))
        .ok_or("項目が見つかりません")?;
    let name: String = item["name"]
        .as_str()
        .unwrap_or_default()
        .chars()
        .filter(|c| !c.is_control())
        .take(100)
        .collect();
    let file = item["file"] == true;
    drop(m);

    let window = app
        .get_window("gargantua")
        .ok_or("ウインドウがありません")?;
    let prefix = format!("file-{}-", uuid::Uuid::new_v4());
    let menu = Menu::new(app).map_err(|e| e.to_string())?;
    let reveal = if cfg!(target_os = "macos") {
        "Finder で表示"
    } else if cfg!(windows) {
        "エクスプローラーで表示"
    } else {
        "ファイルマネージャーで表示"
    };
    for (key, label) in [
        ("name", name.replace('&', "&&").as_str()),
        ("visit", "開く"),
        ("launch", "既定のアプリで開く"),
        ("reveal", reveal),
        ("copy", "パスをコピー"),
    ] {
        if key == "launch" && !file {
            continue;
        }
        let item = MenuItem::with_id(
            app,
            format!("{prefix}{key}"),
            label,
            key != "name",
            None::<&str>,
        )
        .map_err(|e| e.to_string())?;
        menu.append(&item).map_err(|e| e.to_string())?;
    }
    model(app).file_menu = Some(Popup {
        _menu: menu.clone(),
        action,
        prefix,
        file,
    });
    menu.popup(window).map_err(|e| e.to_string())
}

pub(super) fn choose(app: &AppHandle, key: &str) {
    let mut m = model(app);
    let Some(menu) = m.file_menu.as_ref() else {
        return;
    };
    let Some(operation) = key.strip_prefix(&menu.prefix) else {
        return;
    };
    if !matches!(operation, "visit" | "copy" | "reveal" | "launch")
        || (operation == "launch" && !menu.file)
        || m.review.is_some()
        || m.epoch != menu.action.epoch
        || m.state.authorize(Role::Directory, &menu.action).is_err()
    {
        return;
    }
    let mut event = menu.action.event(&m.state);
    event["kind"] = json!(if menu.action.kind == "entryMenu" {
        "entry"
    } else {
        "crumb"
    });
    event["operation"] = json!(operation);
    m.file_menu = None;
    drop(m);
    emit(app, event, 0)
}
