use super::*;
use crate::{ROLES, protocol::BoxRect};
use tauri::{
    LogicalPosition, LogicalSize, Rect, WebviewUrl, Window,
    menu::{Menu, MenuItem, PredefinedMenuItem, Submenu, WINDOW_SUBMENU_ID},
    webview::{NewWindowResponse, WebviewBuilder},
    window::WindowBuilder,
};

fn message(e: impl std::fmt::Display) -> String {
    e.to_string()
}

const BROWSER_COMMANDS: &[(&str, &str, &str)] = &[
    ("newTab", "新しいタブ", "CmdOrCtrl+T"),
    ("closeTab", "タブを閉じる", "CmdOrCtrl+W"),
    ("previousTab", "前のタブ", "Ctrl+Shift+Tab"),
    ("nextTab", "次のタブ", "Ctrl+Tab"),
    ("address", "アドレスを選択", "CmdOrCtrl+L"),
    ("reload", "再読み込み", "CmdOrCtrl+R"),
    ("directory", "フォルダを開く", "CmdOrCtrl+O"),
    ("back", "戻る", "Alt+Left"),
    ("forward", "進む", "Alt+Right"),
    (
        "parent",
        "親フォルダ",
        if cfg!(target_os = "macos") {
            "Cmd+Up"
        } else {
            "Alt+Up"
        },
    ),
    ("bookmark", "ブックマークを切り替え", "CmdOrCtrl+D"),
    (
        "activity",
        "履歴",
        if cfg!(target_os = "macos") {
            "Cmd+Y"
        } else {
            "Ctrl+H"
        },
    ),
    ("downloads", "ダウンロード", "CmdOrCtrl+J"),
    #[cfg(not(target_os = "macos"))]
    ("newProfile", "新しいプロフィール", "Ctrl+N"),
    #[cfg(not(target_os = "macos"))]
    ("incoming", "リンクの振り分け", "Ctrl+Shift+O"),
    #[cfg(not(target_os = "macos"))]
    ("sync", "クラウド同期", "Ctrl+Shift+S"),
    #[cfg(not(target_os = "macos"))]
    ("favorite", "お気に入りを切り替え", "Ctrl+Shift+D"),
    #[cfg(not(target_os = "macos"))]
    ("fullscreen", "全画面表示", "F11"),
    #[cfg(target_os = "macos")]
    ("developerTools", "開発者ツール", "Cmd+Alt+I"),
    ("agent", "エージェント", "CmdOrCtrl+Shift+J"),
    ("settings", "設定", "CmdOrCtrl+Comma"),
    ("profile", "プロフィール", "CmdOrCtrl+Shift+P"),
    ("private", "プライベートブラウズ", "CmdOrCtrl+Shift+N"),
    #[cfg(not(target_os = "macos"))]
    ("quitWindow", "ウインドウを閉じる", "Ctrl+Q"),
];

const TAB_KEYS: [&str; 9] = [
    "tab1", "tab2", "tab3", "tab4", "tab5", "tab6", "tab7", "tab8", "tab9",
];

const DESIGN_COMMANDS: &[(&str, &str, Option<&str>)] = &[
    ("draft", "編集用フォルダを開く", None),
    ("importDraft", "編集用フォルダから読み込む", None),
    (
        "review",
        "適用待ちのデザインを確認",
        Some("CmdOrCtrl+Alt+P"),
    ),
    ("rollback", "直前のデザインを確認", None),
    ("reset", "標準に戻す…", Some("CmdOrCtrl+Alt+R")),
];

/// The CEF child has its own native event target. Match the same accelerators
/// used by the Tauri menu. Never forward text or arbitrary page keystrokes.
#[cfg(not(target_os = "macos"))]
pub(super) fn shortcut(key: u32, ctrl: bool, shift: bool, alt: bool) -> Option<&'static str> {
    if !ctrl && !alt {
        return (key == 0x7a && !shift).then_some("fullscreen");
    }
    if ctrl && !shift && !alt && (0x31..=0x39).contains(&key) {
        return Some(TAB_KEYS[key as usize - 0x31]);
    }
    let mut combo = String::new();
    if ctrl {
        combo.push_str("Ctrl+");
    }
    if shift {
        combo.push_str("Shift+");
    }
    if alt {
        combo.push_str("Alt+");
    }
    match key {
        0x41..=0x5a => combo.push(key as u8 as char),
        9 => combo.push_str("Tab"),
        0x25 => combo.push_str("Left"),
        0x26 => combo.push_str("Up"),
        0x27 => combo.push_str("Right"),
        0xbc => combo.push_str("Comma"),
        _ => return None,
    }
    BROWSER_COMMANDS
        .iter()
        .map(|&(id, _, s)| (id, s))
        .chain(
            DESIGN_COMMANDS
                .iter()
                .filter_map(|&(id, _, s)| Some((id, s?))),
        )
        .find_map(|(id, s)| (s.trim_start_matches("CmdOr") == combo).then_some(id))
}

pub(super) fn menu(app: &AppHandle) -> tauri::Result<Menu<tauri::Wry>> {
    let menu = Menu::new(app)?;
    #[cfg(target_os = "macos")]
    menu.append(&Submenu::with_items(
        app,
        "Gargantua",
        true,
        &[
            &PredefinedMenuItem::about(app, Some("Gargantua について"), None)?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::services(app, Some("サービス"))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::hide(app, Some("Gargantua を隠す"))?,
            &PredefinedMenuItem::hide_others(app, Some("ほかを隠す"))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::quit(app, Some("Gargantua を終了"))?,
        ],
    )?)?;
    let tabs = Submenu::new(app, "ブラウザ", true)?;
    for &(key, label, shortcut) in BROWSER_COMMANDS {
        tabs.append(&MenuItem::with_id(app, key, label, true, Some(shortcut))?)?;
    }
    let numbered = Submenu::new(app, "タブを選択", true)?;
    for (index, id) in TAB_KEYS.iter().enumerate() {
        let n = index + 1;
        let text = if n == 9 {
            "最後のタブ".into()
        } else {
            format!("{n} 番目のタブ")
        };
        numbered.append(&MenuItem::with_id(
            app,
            *id,
            text,
            true,
            Some(format!("CmdOrCtrl+{n}")),
        )?)?;
    }
    tabs.append(&numbered)?;
    menu.append(&tabs)?;
    menu.append(&Submenu::with_items(
        app,
        "編集",
        true,
        &[
            &PredefinedMenuItem::undo(app, Some("取り消す"))?,
            &PredefinedMenuItem::redo(app, Some("やり直す"))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::cut(app, Some("切り取り"))?,
            &PredefinedMenuItem::copy(app, Some("コピー"))?,
            &PredefinedMenuItem::paste(app, Some("貼り付け"))?,
            &PredefinedMenuItem::select_all(app, Some("すべて選択"))?,
        ],
    )?)?;
    let design = Submenu::new(app, "デザイン", true)?;
    for &(key, label, shortcut) in DESIGN_COMMANDS {
        design.append(&MenuItem::with_id(app, key, label, true, shortcut)?)?;
    }
    menu.append(&design)?;
    let windows = Submenu::with_id_and_items(
        app,
        WINDOW_SUBMENU_ID,
        "ウインドウ",
        true,
        &[
            &PredefinedMenuItem::minimize(app, Some("最小化"))?,
            &PredefinedMenuItem::maximize(app, Some("拡大"))?,
            #[cfg(target_os = "macos")]
            &PredefinedMenuItem::fullscreen(app, Some("フルスクリーン"))?,
        ],
    )?;
    menu.append(&windows)?;
    Ok(menu)
}

pub(super) fn command(app: &AppHandle, key: &str) {
    if key.starts_with("profile-") {
        profile_menu::choose(app, key);
        return;
    }
    if key.starts_with("file-") {
        file_menu::choose(app, key);
        return;
    }
    if key == "fullscreen" {
        let m = model(app);
        if m.state.page_fullscreen {
            let event = json!({"kind":"leaveFullscreen","profile":m.state.profile,"selected":m.state.selected});
            drop(m);
            emit(app, event, 0);
            return;
        }
        drop(m);
        if let Some(window) = app.get_window("gargantua")
            && let Ok(active) = window.is_fullscreen()
        {
            let _ = window.set_fullscreen(!active);
        }
        return;
    }
    if key == "quitWindow" {
        request_close(app);
        return;
    }
    let m = model(app);
    if key == "reset" {
        drop(m);
        report(review::reset(app));
        return;
    }
    if m.state.native() || m.review.is_some() {
        return;
    }
    if (key == "incoming"
        && m.state
            .profile_menu
            .as_ref()
            .is_some_and(|menu| !menu.request.is_empty()))
        || (m.state.private
            && matches!(key, "profile" | "newProfile")
            && m.state.profile_menu.is_some())
    {
        drop(m);
        report(profile_menu::show(app));
        return;
    }
    if m.state.private
        && matches!(
            key,
            "activity" | "downloads" | "sync" | "favorite" | "bookmark"
        )
    {
        return;
    }
    let mut event = json!({"kind":key,"selected":m.state.selected,"profile":m.state.profile});
    if let Some(at) = m.state.tabs.iter().position(|t| t.id == m.state.selected) {
        let count = m.state.tabs.len();
        let tab = match key {
            "closeTab" => Some(("close", at)),
            "previousTab" => Some(("select", (at + count - 1) % count)),
            "nextTab" => Some(("select", (at + 1) % count)),
            "tab9" => Some(("select", count - 1)),
            _ => TAB_KEYS
                .iter()
                .position(|&id| id == key)
                .filter(|&i| i < count)
                .map(|i| ("select", i)),
        };
        if let Some((kind, index)) = tab {
            event["kind"] = json!(kind);
            event["id"] = json!(m.state.tabs[index].id);
            drop(m);
            emit(app, event, 0);
            return;
        }
    }
    if (key == "parent" && m.state.mode != "directory")
        || (key == "back" && !m.state.can_back)
        || (key == "forward" && !m.state.can_forward)
    {
        return;
    }
    let can_agent = m.state.can_agent && !m.state.private;
    let epoch = m.epoch;
    drop(m);
    match key {
        "agent" if !can_agent => {}
        "newTab" | "address" | "reload" | "directory" | "agent" | "profile" | "private"
        | "settings" | "newProfile" | "incoming" | "activity" | "downloads" | "developerTools"
        | "back" | "forward" | "parent" | "bookmark" | "favorite" | "sync" => {
            perform(app, event.take())
        }
        "importDraft" | "draft" | "review" | "rollback" => report(review::edit(
            app,
            &Action {
                kind: key.into(),
                epoch,
                ..Action::default()
            },
        )),
        _ => {}
    }
}

fn local(url: &tauri::Url) -> bool {
    let origin = if cfg!(windows) {
        url.scheme() == "http" && url.host_str() == Some("tauri.localhost")
    } else {
        url.scheme() == "tauri" && url.host_str() == Some("localhost")
    };
    origin
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && matches!(url.path(), "/" | "/index.html")
        && url.query().is_none()
        && url.fragment().is_none()
}

fn child(window: &Window, name: &str, bounds: BoxRect) -> Result<Webview> {
    let builder = WebviewBuilder::new(name, WebviewUrl::App("index.html".into()))
        .incognito(true)
        .devtools(false)
        .focused(false)
        .zoom_hotkeys_enabled(false)
        .disable_drag_drop_handler()
        .on_navigation(local)
        .on_new_window(|_, _| NewWindowResponse::Deny);
    #[cfg(not(target_os = "macos"))]
    let builder = builder.data_directory(window.state::<Bridge>().contexts.join(name));
    let builder = if name == "shell" {
        builder.auto_resize()
    } else {
        builder
    };
    window
        .add_child(
            builder,
            LogicalPosition::new(bounds.x, bounds.y),
            LogicalSize::new(bounds.width, bounds.height),
        )
        .map_err(message)
}

fn native_parent(window: &Window) -> Result<usize> {
    #[cfg(target_os = "macos")]
    {
        window.ns_window().map(|p| p as usize).map_err(message)
    }
    #[cfg(windows)]
    {
        window.hwnd().map(|hwnd| hwnd.0 as usize).map_err(message)
    }
    #[cfg(target_os = "linux")]
    {
        use gtk::prelude::*;
        window
            .default_vbox()
            .map_err(message)?
            .children()
            .into_iter()
            .find_map(|w| w.downcast::<gtk::Fixed>().ok())
            .map(|fixed| fixed.as_ptr() as usize)
            .ok_or_else(|| "GTKコンテナを取得できません".into())
    }
}

// GTK ignores accelerators owned by hidden menu items. Reuse the native
// browser's allowlist on the toplevel, including when the native entry or
// an internal WebKit view has focus. Leave editing and IME keys alone.
#[cfg(target_os = "linux")]
fn gtk_shortcuts(window: &Window) -> Result<()> {
    use gtk::{
        gdk::{ModifierType as Mod, keys::constants as key},
        glib::Propagation,
        prelude::*,
    };
    window
        .gtk_window()
        .map_err(message)?
        .connect_key_press_event(|_, event| {
            let state = event.state();
            if state.intersects(Mod::SUPER_MASK | Mod::META_MASK | Mod::MOD5_MASK) {
                return Propagation::Proceed;
            }
            let code = match event.keyval() {
                key::F11 => 0x7a,
                key::Left => 0x25,
                key::Right => 0x27,
                key::Tab | key::ISO_Left_Tab => 9,
                key::comma => 0xbc,
                key => match key.to_unicode() {
                    Some(ch) if ch.is_ascii_alphanumeric() => ch.to_ascii_uppercase() as u32,
                    _ => return Propagation::Proceed,
                },
            };
            if gargantua_ui_shortcut(
                code,
                state.contains(Mod::CONTROL_MASK),
                state.contains(Mod::SHIFT_MASK),
                state.contains(Mod::MOD1_MASK),
            ) {
                Propagation::Stop
            } else {
                Propagation::Proceed
            }
        });
    Ok(())
}

// add_child creates sibling views, not Tauri's single WindowContent view
// with its resize handler. Keep the edges above every native child,
// including X11/CEF, without shrinking the page or exposing resize IPC.
#[cfg(target_os = "linux")]
fn gtk_resize_edges(window: &Window) -> Result<()> {
    use gtk::{
        Align::{End, Fill, Start},
        gdk::{Cursor, WindowEdge::*, WindowState},
        glib::Propagation,
        prelude::*,
    };

    let top = window.gtk_window().map_err(message)?;
    let content = window.default_vbox().map_err(message)?;
    let overlay = gtk::Overlay::new();
    top.remove(&content);
    overlay.add(&content);
    top.add(&overlay);
    overlay.show();
    for (edge, horizontal, vertical, cursor) in [
        (North, Fill, Start, "n-resize"),
        (South, Fill, End, "s-resize"),
        (West, Start, Fill, "w-resize"),
        (East, End, Fill, "e-resize"),
        (NorthWest, Start, Start, "nw-resize"),
        (NorthEast, End, Start, "ne-resize"),
        (SouthWest, Start, End, "sw-resize"),
        (SouthEast, End, End, "se-resize"),
    ] {
        let handle = gtk::EventBox::new();
        let size = if horizontal == Fill || vertical == Fill {
            5
        } else {
            8
        };
        handle.set_visible_window(false);
        handle.set_halign(horizontal);
        handle.set_valign(vertical);
        handle.set_size_request(size, size);
        handle.connect_enter_notify_event(move |_, event| {
            if let Some(window) = event.window() {
                window.set_cursor(Cursor::from_name(&window.display(), cursor).as_ref());
            }
            Propagation::Proceed
        });
        handle.connect_button_press_event(move |widget, event| {
            if event.button() == 1
                && let Some(window) = widget
                    .toplevel()
                    .and_then(|w| w.downcast::<gtk::Window>().ok())
            {
                let (x, y) = event.root();
                window.begin_resize_drag(edge, 1, x as i32, y as i32, event.time());
                return Propagation::Stop;
            }
            Propagation::Proceed
        });
        overlay.add_overlay(&handle);
        handle.set_no_show_all(true);
        handle.show();
        top.connect_window_state_event(move |_, event| {
            handle.set_visible(
                !event
                    .new_window_state()
                    .intersects(WindowState::FULLSCREEN | WindowState::MAXIMIZED),
            );
            Propagation::Proceed
        });
    }
    Ok(())
}

pub(super) fn open(app: &AppHandle, hidden: bool) -> Result<usize> {
    // Use the full content view. AppKit retains its three standard buttons,
    // including the green button's native full-screen and tiling menu.
    #[cfg(target_os = "macos")]
    let builder = WindowBuilder::from_config(
        app,
        &tauri::utils::config::WindowConfig {
            label: "gargantua".into(),
            title_bar_style: tauri::TitleBarStyle::Overlay,
            hidden_title: true,
            // Tao reapplies this inset in drawRect, after AppKit has laid out
            // the buttons. The native title-bar metrics changed in macOS 26.
            // Both insets center the controls in the same 48-point strip.
            traffic_light_position: Some(tauri::utils::config::LogicalPosition {
                x: 14.,
                y: if objc2::available!(macos = 26.0) {
                    26.
                } else {
                    22.
                },
            }),
            ..Default::default()
        },
    )
    .map_err(message)?;
    #[cfg(not(target_os = "macos"))]
    let builder = WindowBuilder::new(app, "gargantua").decorations(false);
    let window = builder
        .title("Gargantua")
        .inner_size(1200., 800.)
        .min_inner_size(720., 490.)
        .visible(false)
        .build()
        .map_err(message)?;
    // Keep the same native menu accessible from the permanent menu button
    // without taking another row of the viewport.
    #[cfg(not(target_os = "macos"))]
    window.hide_menu().map_err(message)?;
    #[cfg(target_os = "linux")]
    gtk_shortcuts(&window)?;
    let size = room(&window)?;
    child(
        &window,
        "shell",
        BoxRect {
            x: 0.,
            y: 0.,
            width: size.width,
            height: size.height,
        },
    )?;
    #[cfg(target_os = "linux")]
    gtk_resize_edges(&window)?;
    // Ask the runtime to install its Win32 edge resize handler after
    // creating the child. A bare WindowBuilder has no WindowContent view.
    #[cfg(windows)]
    window.set_decorations(false).map_err(message)?;
    let ptr = native_parent(&window)?;
    if !hidden {
        window.show().map_err(message)?;
    }
    Ok(ptr)
}

pub(super) fn refresh_one(app: &AppHandle, name: &str) {
    if let Some(view) = app.get_webview(name) {
        // This is constant. All data travel through the typed commands.
        let _ = view.eval("window.gargantuaRefresh?.()");
    }
}

pub(super) fn refresh(app: &AppHandle) {
    let m = model(app);
    let internal = m.state.internal();
    let preview = m.review.is_some();
    drop(m);
    if preview {
        refresh_one(app, "review");
        refresh_one(app, "sample");
    } else {
        refresh_one(app, "shell");
        if let Some(role) = internal {
            refresh_one(app, role.name())
        }
    }
}

/// Discard all conversation, file and settings DOMs when the owner changes.
/// The shell holds no storage. Reload also drops focus, drag and input state.
pub(super) fn clear(app: &AppHandle) -> Result<()> {
    for name in ["agent", "directory", "settings", "review", "sample"] {
        if let Some(view) = app.get_webview(name) {
            view.close().map_err(message)?
        }
    }
    if let Some(shell) = app.get_webview("shell") {
        shell.reload().map_err(message)?
    }
    Ok(())
}

fn position(app: &AppHandle, window: &Window, name: &str, b: BoxRect) -> Result<()> {
    if let Some(view) = app.get_webview(name) {
        view.set_bounds(Rect {
            position: LogicalPosition::new(b.x, b.y).into(),
            size: LogicalSize::new(b.width, b.height).into(),
        })
        .map_err(message)?;
        view.show().map_err(message)?;
    } else {
        child(window, name, b)?;
    }
    Ok(())
}

const REVIEW_HEIGHT: f64 = 48.;

// WindowEvent::Resized is dispatched before Tauri resizes auto-sized
// children. Reading shell.size() here can be one frame behind forever
// after a single resize. The hidden menu uses no client space.
fn room(window: &Window) -> Result<LogicalSize<f64>> {
    Ok(window
        .inner_size()
        .map_err(message)?
        .to_logical(window.scale_factor().map_err(message)?))
}

fn preview_size(app: &AppHandle, window: &Window) -> Result<()> {
    let room = room(window)?;
    if room.width < 400. || room.height < 200. {
        return Ok(());
    }
    position(
        app,
        window,
        "review",
        BoxRect {
            x: 0.,
            y: 0.,
            width: room.width,
            height: REVIEW_HEIGHT,
        },
    )?;
    position(
        app,
        window,
        "sample",
        BoxRect {
            x: 0.,
            y: REVIEW_HEIGHT,
            width: room.width,
            height: room.height - REVIEW_HEIGHT,
        },
    )
}

pub(super) fn resize(app: &AppHandle) -> Result<()> {
    let (preview, fullscreen) = {
        let m = model(app);
        (m.review.is_some(), m.state.page_fullscreen)
    };
    if fullscreen && !preview {
        return arrange(app);
    }
    if let Some(window) = app.get_window("gargantua") {
        if preview {
            preview_size(app, &window)?;
            refresh_one(app, "review");
            refresh_one(app, "sample");
        } else {
            refresh_one(app, "shell")
        }
    }
    Ok(())
}

pub(super) fn title(app: &AppHandle) {
    let m = model(app);
    let text = if m.review.is_some() {
        "デザインの確認 — Gargantua".to_owned()
    } else if m.state.private {
        "プライベート — Gargantua".to_owned()
    } else if m.pending.is_some() {
        "適用待ちのデザインがあります — Gargantua".to_owned()
    } else if let Some(tab) = m
        .state
        .tabs
        .iter()
        .find(|t| t.id == m.state.selected && !m.state.native())
    {
        let title: String = tab
            .title
            .chars()
            .filter(|c| !c.is_control())
            .take(86)
            .collect();
        format!("Gargantua · {} — {title}", m.state.profile_name)
    } else {
        "Gargantua".to_owned()
    };
    drop(m);
    if let Some(window) = app.get_window("gargantua") {
        let _ = window.set_title(&text);
    }
}

pub(super) fn arrange(app: &AppHandle) -> Result<()> {
    let Some(window) = app.get_window("gargantua") else {
        return Ok(());
    };
    let m = model(app);
    let preview = m.review.is_some();
    let native = m.state.native();
    let internal = m.state.internal();
    let mode = m.state.mode.clone();
    let geometry = m.layout.clone();
    let profile = m.state.profile.clone();
    let fullscreen = m.state.page_fullscreen && m.state.mode == "browser" && !preview;
    let previous = m.window_was_fullscreen;
    drop(m);
    // A web page can enter fullscreen while the user has already maximized
    // the host with F11. Restore exactly the prior host state on exit.
    if fullscreen && previous.is_none() {
        let was_fullscreen = window.is_fullscreen().map_err(message)?;
        model(app).window_was_fullscreen = Some(was_fullscreen);
        if !was_fullscreen {
            window.set_fullscreen(true).map_err(message)?;
        }
    } else if !fullscreen && let Some(was_fullscreen) = previous {
        model(app).window_was_fullscreen = None;
        if !was_fullscreen {
            window.set_fullscreen(false).map_err(message)?;
        }
    }
    title(app);
    // The AppKit profile picker leaves room for the native title.
    // Do not let the departing profile's toolbar show through that band.
    #[cfg(target_os = "macos")]
    if let Some(shell) = app.get_webview("shell") {
        if native { shell.hide() } else { shell.show() }.map_err(message)?;
    }
    for role in &ROLES[1..] {
        if (preview || internal != Some(*role) || geometry.is_none())
            && let Some(view) = app.get_webview(role.name())
        {
            view.hide().map_err(message)?;
        }
    }
    if preview {
        emit(app, json!({"kind":"geometry","mode":"preview"}), 0);
        preview_size(app, &window)?;
        return Ok(());
    }
    for name in ["review", "sample"] {
        if let Some(view) = app.get_webview(name) {
            view.hide().map_err(message)?
        }
    }
    if fullscreen {
        let scale = window.scale_factor().map_err(message)?;
        let room = room(&window)?;
        let content = BoxRect {
            x: 0.,
            y: 0.,
            width: room.width,
            height: room.height,
        };
        emit(
            app,
            json!({"kind":"geometry","mode":"browser","content":content,"scale":scale}),
            0,
        );
    } else if native {
        emit(app, json!({"kind":"geometry","mode":"native"}), 0);
    } else if let Some(bounds) = geometry {
        emit(
            app,
            json!({"kind":"geometry","mode":mode,
            "content":bounds.content,"address":bounds.address,"scale":window.scale_factor().unwrap_or(1.),
            "separate":bounds.separate, "addressColor":bounds.address_color,
            "darkAddress":bounds.dark_address(),
            "profile":profile,"launcher":bounds.launcher}),
            0,
        );
        if let Some(role) = internal {
            position(app, &window, role.name(), bounds.content)?
        }
    } else {
        emit(app, json!({"kind":"geometry","mode":"waiting"}), 0);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(not(target_os = "macos"))]
    #[test]
    fn browser_keys_only_invoke_listed_shortcuts() {
        assert_eq!(shortcut(0xbc, true, false, false), Some("settings"));
        assert_eq!(shortcut(0x39, true, false, false), Some("tab9"));
        assert_eq!(shortcut(0x52, true, false, true), Some("reset"));
        assert_eq!(shortcut(0x56, true, false, false), None);
        assert_eq!(shortcut(0x52, false, false, false), None);
    }
    #[test]
    fn ui_navigation_is_restricted_to_the_bundled_document() {
        let origin = if cfg!(windows) {
            "http://tauri.localhost"
        } else {
            "tauri://localhost"
        };
        for suffix in ["/", "/index.html"] {
            assert!(local(&format!("{origin}{suffix}").parse().unwrap()))
        }
        for suffix in ["/assets/a", "/?payload", "/#target", ".example.org/"] {
            assert!(!local(&format!("{origin}{suffix}").parse().unwrap()))
        }
        assert!(!local(&"https://example.org/".parse().unwrap()));
    }
}
