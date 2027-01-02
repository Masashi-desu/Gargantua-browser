//! One Tauri event loop per desktop host. No Tauri webview ever navigates to
//! a user page. Browser sessions and OS prompts stay in the native host.
mod dialog;
mod file_menu;
mod profile_menu;
mod review;
use dialog::{FileAction, alert, ask, pick};
mod window;
use crate::{
    Appearance, Design, Profile, Result, Role, layout,
    protocol::{Action, Geometry, Snapshot},
};
use serde_json::{Value, json};
use std::{
    ffi::{CStr, CString, c_char},
    path::PathBuf,
    sync::{
        Condvar, Mutex, MutexGuard, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tauri::{AppHandle, Manager, RunEvent, Webview, WindowEvent};

type Callback = extern "C" fn(*const c_char, usize);
type Pump = Option<extern "C" fn()>;
static APP: OnceLock<AppHandle> = OnceLock::new();

#[derive(Default)]
struct Model {
    state: Snapshot,
    epoch: u64,
    tabs_hidden: bool,
    profile: Option<Profile>,
    revision: String,
    design: Design,
    appearance: Appearance,
    layout: Option<Geometry>,
    window_was_fullscreen: Option<bool>,
    review: Option<review::Review>,
    warning: String,
    pending: Option<String>,
    file_menu: Option<file_menu::Popup>,
    profile_menu: Option<profile_menu::Popup>,
    announce_profile_menu: bool,
}

struct Bridge {
    callback: Callback,
    home: PathBuf,
    #[cfg(not(target_os = "macos"))]
    contexts: PathBuf,
    model: Mutex<Model>,
    closing: AtomicBool,
    finished: AtomicBool,
    tick_pending: AtomicBool,
    timer: Timer,
}

fn model(app: &AppHandle) -> MutexGuard<'_, Model> {
    app.state::<Bridge>()
        .inner()
        .model
        .lock()
        .unwrap_or_else(|p| p.into_inner())
}

fn emit(app: &AppHandle, event: Value, handle: usize) {
    let callback = app.state::<Bridge>().callback;
    if let Ok(json) = CString::new(event.to_string()) {
        callback(json.as_ptr(), handle)
    }
}

fn perform(app: &AppHandle, event: Value) {
    #[cfg(not(target_os = "macos"))]
    if event["kind"] == "directory" {
        let folder = pick(FileAction::Folder);
        if let Some(path) = folder.as_deref().and_then(|p| p.to_str()) {
            let mut event = event;
            event["value"] = json!(path);
            emit(app, event, 0);
        }
        return;
    }
    emit(app, event, 0);
}

fn report(result: Result<()>) {
    if let Err(e) = result {
        alert(e)
    }
}

// The first document is already navigating to the bundled shell. Reloading
// it before WebView2 commits that navigation can leave the window blank.
// Always discard the old DOM when switching away from an actual owner.
#[derive(Debug, PartialEq, Eq)]
enum ProfileChange {
    Unchanged,
    Initial,
    Replace,
}

fn profile_change(current: &Snapshot, next: &Snapshot) -> ProfileChange {
    if current.profile == next.profile && current.private == next.private {
        ProfileChange::Unchanged
    } else if current.profile.is_empty() && !current.private && current.mode.is_empty() {
        ProfileChange::Initial
    } else {
        ProfileChange::Replace
    }
}

fn publish(app: &AppHandle, mut state: Snapshot) -> Result<()> {
    let mut m = model(app);
    state.track_views(&m.state);
    if m.state == state {
        return Ok(());
    }
    let profile = profile_change(&m.state, &state);
    let new_profile = profile != ProfileChange::Unchanged;
    let changed = m.state.changed_context(&state);
    // Ctrl+N can start in the native address field or the embedded browser.
    // Give the settings webview keyboard focus only when opening the editor.
    let focus_editor = state.settings["focusEditor"] == true
        && (m.state.settings["focusEditor"] != true || m.state.selected != state.selected)
        && state.internal() == Some(Role::Settings)
        && m.review.is_none();
    let menu_changed = m.state.profile_menu != state.profile_menu;
    if menu_changed || new_profile {
        m.profile_menu = None;
    }
    if menu_changed {
        m.announce_profile_menu = state
            .profile_menu
            .as_ref()
            .is_some_and(|p| !p.request.is_empty());
    }
    m.state = state;
    if changed {
        m.file_menu = None;
        m.epoch += 1
    }
    if new_profile {
        m.layout = None;
        m.review = None;
        m.pending = None;
        m.warning.clear();
        m.profile = None;
        if let Some(id) = m.state.profile_id() {
            match Profile::create(&app.state::<Bridge>().home, id) {
                Ok(p) => m.profile = Some(p),
                Err(e) => m.warning = e,
            }
        }
        m.reload();
    }
    drop(m);
    if profile == ProfileChange::Replace {
        window::clear(app)?
    }
    if changed {
        window::arrange(app)?
    } else {
        window::title(app);
    }
    if focus_editor && let Some(view) = app.get_webview("settings") {
        let _ = view.set_focus();
    }
    window::refresh(app);
    Ok(())
}

impl Model {
    fn reload(&mut self) {
        self.tabs_hidden = false;
        self.revision = "default".into();
        self.design = Design::default();
        self.appearance = self
            .profile
            .as_ref()
            .map(Profile::appearance)
            .unwrap_or_default();
        self.layout = None;
        if let Some(p) = self.profile.as_ref() {
            match p.current() {
                Ok((rev, design)) => {
                    self.revision = rev.id;
                    self.design = design;
                    self.warning.clear();
                }
                Err(e) => {
                    self.warning = format!("デザインを読み取れないため標準で表示しています。{e}");
                    if let Ok(rev) = p.revision() {
                        self.revision = rev.id;
                        if let Ok(previous) = p.load(&rev.previous) {
                            self.design = previous
                        }
                    }
                }
            }
        }
        self.epoch += 1;
    }
}

// The renderer uses host capabilities for behavior. The platform name
// remains available to user CSS solely as a styling hook.
fn view_features(sample: bool, private: bool) -> Value {
    json!({
        "nativeCaption":cfg!(target_os = "macos") && !sample,
        "trackMoveClicks":cfg!(target_os = "linux"),
        "launcherColors":cfg!(target_os = "macos") && !sample && !private
    })
}

#[tauri::command]
fn present(view: Webview) -> Result<Value> {
    let m = model(view.app_handle());
    let sample = view.label() == "sample";
    let (role, design, data, appearance) = if sample || view.label() == "review" {
        let r = m.review.as_ref().ok_or("プレビューは終了しました")?;
        if !sample {
            return Ok(
                json!({"role":"review","epoch":m.epoch,"name":m.state.profile_name,
                "screen":r.settings_page.unwrap_or(r.role.name()),"valid":r.valid,"token":r.preview.token,"appearance":r.appearance,
                "platform":std::env::consts::OS,"features":view_features(false,m.state.private),"windowControls":m.state.window_controls}),
            );
        }
        (
            r.role,
            &r.design,
            review::sample(r.role, &m.state.engines, m.state.can_agent, r.settings_page),
            r.appearance,
        )
    } else {
        let role = Role::parse(view.label())?;
        if m.review.is_some() || (role != Role::Shell && m.state.internal() != Some(role)) {
            return Err("この画面は非表示です".into());
        }
        let mut data = m.state.data(role);
        if role == Role::Shell {
            data["tabsHidden"] = json!(m.tabs_hidden);
        }
        if matches!(role, Role::Settings | Role::Shell) {
            data["pending"] = json!(m.pending.is_some());
        }
        if role != Role::Shell {
            // Keep the identifiers of other kinds and their content private.
            let views = m.state.tabs.iter().filter(|tab| tab.kind == role.name());
            let current = views
                .clone()
                .find(|tab| tab.id == m.state.selected)
                .ok_or("タブが変更されました")?;
            data["tab"] = json!(current.id);
            data["view"] = json!(current.view);
            data["openViews"] = json!(views.map(|tab| tab.view).collect::<Vec<_>>());
        }
        if role == Role::Settings && !m.state.private {
            data["hasColors"] = json!(crate::palette::has_colors(&m.design));
            data["warning"] = json!(m.warning);
            data["revision"] = json!(m.revision);
        }
        (role, &m.design, data, m.appearance)
    };
    let screen = design.screen(role);
    Ok(
        json!({"role":role,"platform":std::env::consts::OS,"features":view_features(sample,m.state.private),"data":data,"sample":sample,"appearance":appearance,
        "epoch":m.epoch, "windowControls":m.state.window_controls, "layout":layout::parse(&screen.html,role)?,"css":screen.css,
        "palette":design.palette,"version":if sample {"sample"}else{&m.revision}}),
    )
}

#[tauri::command]
async fn measure(view: Webview, epoch: u64, geometry: Geometry) -> Result<()> {
    let sample = view.label() == "sample";
    if !sample && view.label() != "shell" {
        return Err("計測対象外です".into());
    }
    let app = view.app_handle().clone();
    let size = view
        .size()
        .map_err(|e| e.to_string())?
        .to_logical::<f64>(view.window().scale_factor().map_err(|e| e.to_string())?);
    if (size.width - geometry.viewport.width).abs() > 2.
        || (size.height - geometry.viewport.height).abs() > 2.
    {
        return Err("resize".into());
    }
    view.run_on_main_thread(move || {
        let mut m = model(&app);
        let valid = geometry.valid(size.width, size.height, m.state.window_controls);
        if m.epoch != epoch {
            return;
        }
        if sample {
            if let Some(r) = &mut m.review
                && r.role == Role::Shell
            {
                r.valid = Some(valid);
                drop(m);
                window::refresh_one(&app, "review");
            }
            return;
        }
        if m.review.is_some() || m.state.native() {
            return;
        }
        if geometry.tabs_hidden != m.tabs_hidden {
            return;
        }
        if !valid {
            if m.tabs_hidden {
                // A custom layout must keep the restore control reachable.
                m.tabs_hidden = false;
                m.epoch += 1;
                drop(m);
                window::refresh_one(&app, "shell");
                return;
            }
            if m.design == Design::default() {
                return;
            }
            m.design = Design::default();
            m.warning = "表示領域を確保できないため、一時的に標準で表示しています。".into();
            m.layout = None;
            m.epoch += 1;
            drop(m);
            window::refresh(&app);
            return;
        }
        // A pending link can add a status line and move the native address
        // field. Complete that layout before entering a native menu loop.
        let announce = std::mem::take(&mut m.announce_profile_menu);
        let changed = m.layout.as_ref() != Some(&geometry);
        if changed {
            m.layout = Some(geometry);
        }
        drop(m);
        if changed {
            report(window::arrange(&app));
        }
        if announce {
            report(profile_menu::show(&app));
        }
    })
    .map_err(|e| e.to_string())
}

fn dispatch(app: &AppHandle, role: Role, a: Action) -> Result<()> {
    if role == Role::Directory && matches!(a.kind.as_str(), "entryMenu" | "crumbMenu") {
        return file_menu::show(app, a);
    }
    let mut m = model(app);
    if role == Role::Shell && a.kind == "toggleTabs" {
        if m.layout
            .as_ref()
            .and_then(|g| g.tab_toggle.as_ref())
            .is_none()
        {
            return Err("タブ一覧の切り替えボタンがありません".into());
        }
        m.tabs_hidden = !m.tabs_hidden;
        drop(m);
        window::refresh_one(app, "shell");
        return Ok(());
    }
    if role == Role::Shell && a.kind == "reorder" {
        let action = m.state.tab_move(&a).ok_or("タブの順序が変わりました")?;
        let event = action.event(&m.state);
        drop(m);
        perform(app, event);
        return Ok(());
    }
    if role == Role::Shell
        && a.kind == "profile"
        && m.state.private
        && m.state.profile_menu.is_some()
    {
        drop(m);
        return profile_menu::show(app);
    }
    let event = a.event(&m.state);
    let custom_agent = role == Role::Agent && m.design != Design::default();
    let prompt = if role == Role::Settings {
        m.state
            .settings_prompt(&a, crate::palette::custom_settings(&m.design))?
    } else {
        None
    };
    drop(m);
    if role == Role::Settings
        && !matches!(
            a.kind.as_str(),
            "toggleHidden" | "section" | "overview" | "setting" | "close"
        )
    {
        return review::edit(app, &a);
    }
    if let Some(message) = prompt {
        if !ask("この操作を実行しますか？", &message) {
            window::refresh_one(app, "settings");
            return Ok(());
        }
        let m = model(app);
        if m.epoch != a.epoch || m.review.is_some() {
            return Err("設定画面が変更されました".into());
        }
        m.state.authorize(role, &a)?;
    }
    if custom_agent && a.kind == "send" {
        if !ask("エージェントへ送信しますか？", &a.value) {
            return Ok(());
        }
        let m = model(app);
        if m.epoch != a.epoch || m.review.is_some() {
            return Err("会話が変更されました".into());
        }
        m.state.authorize(role, &a)?;
    }
    perform(app, event);
    Ok(())
}

async fn enqueue(view: Webview, role: Role, action: Action) -> Result<()> {
    if view.label() != role.name() {
        return Err("送信元が不正です".into());
    }
    let app = view.app_handle().clone();
    // A tab switch or a folder refresh can invalidate a click while it is
    // in flight. Resolve the IPC with the actual result, without putting a
    // modal error on top of the new tab for a stale action.
    let (reply, mut result) = tauri::async_runtime::channel(1);
    view.run_on_main_thread(move || {
        let check = {
            let m = model(&app);
            if m.review.is_some() || m.epoch != action.epoch {
                Err("画面が切り替わりました".to_owned())
            } else {
                m.state.authorize(role, &action)
            }
        };
        let response = check.and_then(|()| {
            let result = dispatch(&app, role, action);
            if let Err(error) = &result {
                alert(error)
            }
            result
        });
        let _ = reply.try_send(response);
    })
    .map_err(|e| e.to_string())?;
    result.recv().await.ok_or("画面を終了しました")?
}

// Only the bundled frame and the trusted preview bar dispatch these.
// No target labels, paths, arbitrary commands or renderer-supplied geometry.
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
enum WindowAction {
    Drag,
    Zoom,
    #[cfg(not(target_os = "macos"))]
    Minimize,
    #[cfg(not(target_os = "macos"))]
    Close,
    #[cfg(not(target_os = "macos"))]
    Menu,
}

#[tauri::command]
fn window_action(view: Webview, epoch: u64, kind: WindowAction) -> Result<()> {
    let app = view.app_handle();
    {
        let m = model(app);
        let owner = if m.review.is_some() {
            "review"
        } else {
            "shell"
        };
        if view.label() != owner
            || epoch != m.epoch
            || (m.state.page_fullscreen && owner == "shell")
        {
            return Err("ウインドウ操作の対象が変わりました".into());
        }
    }
    let window = view.window();
    match kind {
        WindowAction::Drag => window.start_dragging(),
        WindowAction::Zoom => {
            if window.is_fullscreen().unwrap_or(false) {
                window.set_fullscreen(false)
            } else if window.is_maximized().unwrap_or(false) {
                window.unmaximize()
            } else {
                window.maximize()
            }
        }
        #[cfg(not(target_os = "macos"))]
        WindowAction::Minimize => window.minimize(),
        #[cfg(not(target_os = "macos"))]
        WindowAction::Close => {
            request_close(app);
            Ok(())
        }
        #[cfg(not(target_os = "macos"))]
        WindowAction::Menu => window.popup_menu(&window.menu().ok_or("メニューを開けません")?),
    }
    .map_err(|e| e.to_string())
}

#[tauri::command]
async fn shell_action(view: Webview, action: Action) -> Result<()> {
    enqueue(view, Role::Shell, action).await
}
#[tauri::command]
async fn agent_action(view: Webview, action: Action) -> Result<()> {
    enqueue(view, Role::Agent, action).await
}
#[tauri::command]
async fn directory_action(view: Webview, action: Action) -> Result<()> {
    enqueue(view, Role::Directory, action).await
}
#[tauri::command]
async fn settings_action(view: Webview, action: Action) -> Result<()> {
    enqueue(view, Role::Settings, action).await
}
#[tauri::command]
async fn review_action(view: Webview, kind: String, token: String) -> Result<()> {
    if view.label() != "review" {
        return Err("確認用の画面が必要です".into());
    }
    let app = view.app_handle().clone();
    view.run_on_main_thread(move || report(review::action(&app, &kind, &token)))
        .map_err(|e| e.to_string())
}

fn request_close(app: &AppHandle) {
    if !app.state::<Bridge>().closing.swap(true, Ordering::AcqRel) {
        emit(app, json!({"kind":"shutdown"}), 0);
    }
}

// CEF may request work on any thread. Keep one deadline, not a queue of
// callbacks. Even without a request, CEF's external pump needs a periodic
// call. The Mac host already owns its CEF timer and only polls for designs.
struct Timer {
    deadline: Mutex<Instant>,
    wake: Condvar,
    interval: Duration,
}

impl Timer {
    fn new(pump: bool) -> Self {
        Self {
            deadline: Mutex::new(Instant::now()),
            wake: Condvar::new(),
            interval: Duration::from_millis(if pump { 33 } else { 900 }),
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn schedule(&self, delay_ms: i64) {
        let mut deadline = self.deadline.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        let requested = now + Duration::from_millis(delay_ms.clamp(0, 33) as u64);
        // Never postpone an immediate request or our maximum wake interval.
        if requested < *deadline {
            *deadline = requested;
            self.wake.notify_one();
        }
    }

    fn wait(&self) {
        let mut deadline = self.deadline.lock().unwrap_or_else(|e| e.into_inner());
        loop {
            let now = Instant::now();
            let Some(delay) = deadline
                .checked_duration_since(now)
                .filter(|d| !d.is_zero())
            else {
                *deadline = now + self.interval;
                return;
            };
            deadline = self
                .wake
                .wait_timeout(deadline, delay)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
    }
}

#[cfg(not(target_os = "macos"))]
#[unsafe(no_mangle)]
pub extern "C" fn gargantua_ui_schedule(delay_ms: i64) {
    if let Some(app) = APP.get() {
        app.state::<Bridge>().timer.schedule(delay_ms);
    }
}

fn start_timer(app: &AppHandle, pump: Pump) {
    let app = app.clone();
    std::thread::spawn(move || {
        let mut last = Instant::now();
        let bridge = app.state::<Bridge>();
        while !bridge.finished.load(Ordering::Acquire) {
            bridge.timer.wait();
            if bridge.tick_pending.swap(true, Ordering::AcqRel) {
                continue;
            }
            let check = last.elapsed() >= Duration::from_millis(800);
            if check {
                last = Instant::now()
            }
            let handle = app.clone();
            if app
                .run_on_main_thread(move || {
                    let state = handle.state::<Bridge>();
                    if !state.finished.load(Ordering::Acquire) {
                        if let Some(work) = pump {
                            work();
                        }
                        if check && !state.closing.load(Ordering::Acquire) {
                            review::poll(&handle)
                        }
                    }
                    state.tick_pending.store(false, Ordering::Release);
                })
                .is_err()
            {
                break;
            }
        }
    });
}

fn run(
    home: PathBuf,
    callback: Callback,
    pump: Pump,
    hidden: bool,
) -> std::result::Result<i32, tauri::Error> {
    // WebKitGTK registers local URI schemes per WebContext. Give every
    // ephemeral view its own context key. WebView2 also needs a writable,
    // process-local directory, including on read-only installations.
    #[cfg(not(target_os = "macos"))]
    let contexts = tempfile::Builder::new().prefix("GargantuaUI-").tempdir()?;
    let app = tauri::Builder::default()
        .manage(Bridge {
            callback,
            home,
            #[cfg(not(target_os = "macos"))]
            contexts: contexts.path().to_path_buf(),
            model: Mutex::new(Model::default()),
            closing: AtomicBool::new(false),
            finished: AtomicBool::new(false),
            tick_pending: AtomicBool::new(false),
            timer: Timer::new(pump.is_some()),
        })
        .invoke_handler(tauri::generate_handler![
            present,
            measure,
            window_action,
            shell_action,
            agent_action,
            directory_action,
            settings_action,
            review_action
        ])
        .menu(window::menu)
        .on_menu_event(|app, event| window::command(app, event.id().as_ref()))
        .setup(move |app| {
            APP.set(app.handle().clone())
                .map_err(|_| "UI already initialized")?;
            #[cfg(target_os = "macos")]
            if hidden {
                app.set_activation_policy(tauri::ActivationPolicy::Prohibited);
            }
            let pointer = window::open(app.handle(), hidden)?;
            emit(app.handle(), json!({"kind":"ready"}), pointer);
            start_timer(app.handle(), pump);
            Ok(())
        })
        .build(tauri::generate_context!())?;
    Ok(app.run_return(|app, event| {
        let closing = app.state::<Bridge>().finished.load(Ordering::Acquire);
        match event {
            RunEvent::WindowEvent {
                event: WindowEvent::CloseRequested { api, .. },
                ..
            } if !closing => {
                api.prevent_close();
                request_close(app);
            }
            RunEvent::ExitRequested { api, .. } if !closing => {
                api.prevent_exit();
                request_close(app);
            }
            RunEvent::WindowEvent {
                event: WindowEvent::Resized(_) | WindowEvent::ScaleFactorChanged { .. },
                ..
            } => {
                if !closing {
                    let _ = window::resize(app);
                }
            }
            #[cfg(target_os = "macos")]
            RunEvent::Opened { urls } => {
                for url in urls {
                    emit(app, json!({"kind":"url","value":url.as_str()}), 0)
                }
            }
            RunEvent::Exit => app
                .state::<Bridge>()
                .finished
                .store(true, Ordering::Release),
            _ => {}
        }
    }))
}

/// # Safety
/// The OS host calls once, on its main thread, with a NUL-terminated UTF-8
/// data root. Both callbacks remain valid until the event loop returns.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gargantua_ui_run(
    home: *const c_char,
    callback: Callback,
    pump: Pump,
    hidden: bool,
) -> i32 {
    if home.is_null() {
        return 70;
    }
    let Ok(path) = unsafe { CStr::from_ptr(home) }.to_str() else {
        return 70;
    };
    match run(PathBuf::from(path), callback, pump, hidden) {
        Ok(status) => status,
        Err(e) => {
            eprintln!("Gargantua desktop UI: {e}");
            70
        }
    }
}

/// # Safety
/// The JSON bytes are owned by the native host until this call returns.
/// Never pass a document or message supplied by a renderer as a snapshot.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gargantua_ui_publish(data: *const c_char) -> bool {
    let Some(app) = APP.get() else { return false };
    if data.is_null() {
        return false;
    }
    let bytes = unsafe { CStr::from_ptr(data) }.to_bytes();
    // The native file preview is limited to 16 MiB before base64 encoding.
    if bytes.len() > 24 * 1024 * 1024 {
        return false;
    }
    let Ok(snapshot) = serde_json::from_slice::<Snapshot>(bytes) else {
        return false;
    };
    if bytes.len() > 16 * 1024 * 1024
        && (snapshot.mode != "directory" || !snapshot.directory["raster"].is_string())
    {
        return false;
    }
    app.run_on_main_thread(move || report(publish(app, snapshot)))
        .is_ok()
}

/// Called after live sessions have shut down, or with false to veto a close.
#[unsafe(no_mangle)]
pub extern "C" fn gargantua_ui_finish(allow: bool) {
    if let Some(app) = APP.get() {
        let state = app.state::<Bridge>();
        if allow {
            state.finished.store(true, Ordering::Release);
            app.exit(0);
        } else {
            state.closing.store(false, Ordering::Release)
        }
    }
}

/// # Safety
/// The desktop host owns the NUL-terminated prompt until the dialog returns.
/// This entry point is never exposed to a webview.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn gargantua_ui_confirm(prompt: *const c_char) -> bool {
    if prompt.is_null() || APP.get().is_none() {
        return false;
    }
    unsafe { CStr::from_ptr(prompt) }
        .to_str()
        .is_ok_and(|text| ask("Gargantua", text))
}

/// Called only from the browser host's native key handler, never by a webview.
#[cfg(not(target_os = "macos"))]
#[unsafe(no_mangle)]
pub extern "C" fn gargantua_ui_shortcut(key: u32, ctrl: bool, shift: bool, alt: bool) -> bool {
    let Some(id) = window::shortcut(key, ctrl, shift, alt) else {
        return false;
    };
    let Some(app) = APP.get() else { return false };
    app.run_on_main_thread(move || window::command(app, id))
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_first_owner_keeps_the_initial_navigation_but_switches_reset_the_dom() {
        let empty = Snapshot::default();
        let mut current = Snapshot {
            profile: uuid::Uuid::new_v4().to_string(),
            mode: "browser".into(),
            ..Snapshot::default()
        };
        let mut next = current.clone();
        assert_eq!(profile_change(&empty, &current), ProfileChange::Initial);
        next.selected = "another-tab".into();
        assert_eq!(profile_change(&current, &next), ProfileChange::Unchanged);
        next.profile = uuid::Uuid::new_v4().to_string();
        assert_eq!(profile_change(&current, &next), ProfileChange::Replace);
        next = current.clone();
        next.private = true;
        assert_eq!(profile_change(&empty, &next), ProfileChange::Initial);
        assert_eq!(profile_change(&current, &next), ProfileChange::Replace);
        assert_eq!(profile_change(&next, &current), ProfileChange::Replace);
        current.profile.clear();
        current.mode = "native".into();
        assert_eq!(profile_change(&next, &current), ProfileChange::Replace);
        assert_eq!(profile_change(&current, &next), ProfileChange::Replace);
    }
}
