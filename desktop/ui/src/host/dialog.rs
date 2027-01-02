//! Native prompts are never part of a user-editable document. On Linux GTK
//! already runs on the host's main thread. Starting another GTK event loop
//! on a worker and blocking the main context there would deadlock it.
use std::path::PathBuf;

pub(super) enum FileAction {
    #[cfg(not(target_os = "macos"))]
    Folder,
    Import,
    Export,
}

#[cfg(not(target_os = "linux"))]
pub(super) fn pick(action: FileAction) -> Option<PathBuf> {
    let picker = rfd::FileDialog::new();
    match action {
        #[cfg(windows)]
        FileAction::Folder => picker.set_title("フォルダを開く").pick_folder(),
        FileAction::Import => picker.add_filter("ZIP / CSS", &["zip", "css"]).pick_file(),
        FileAction::Export => picker
            .add_filter("ZIP / CSS", &["zip", "css"])
            .set_file_name("Gargantua.zip")
            .save_file(),
    }
}

#[cfg(not(target_os = "linux"))]
pub(super) fn alert(message: impl AsRef<str>) {
    rfd::MessageDialog::new()
        .set_title("Gargantua")
        .set_description(message.as_ref())
        .set_level(rfd::MessageLevel::Warning)
        .show();
}

#[cfg(not(target_os = "linux"))]
pub(super) fn ask(title: &str, description: &str) -> bool {
    let dialog = rfd::MessageDialog::new()
        .set_title(title)
        .set_description(description)
        .set_buttons(rfd::MessageButtons::OkCancel);
    #[cfg(windows)]
    let dialog = {
        use tauri::Manager;
        let Some(window) = super::APP.get().and_then(|app| app.get_window("gargantua")) else {
            return false;
        };
        dialog.set_parent(&window)
    };
    dialog.show() == rfd::MessageDialogResult::Ok
}

#[cfg(target_os = "linux")]
use gtk::prelude::*;

#[cfg(target_os = "linux")]
fn parent() -> Option<gtk::ApplicationWindow> {
    use tauri::Manager;
    super::APP.get()?.get_window("gargantua")?.gtk_window().ok()
}

#[cfg(target_os = "linux")]
pub(super) fn pick(action: FileAction) -> Option<PathBuf> {
    use gtk::{FileChooserAction as Choice, ResponseType as Response};
    let (title, mode, ok) = match action {
        FileAction::Folder => ("フォルダを開く", Choice::SelectFolder, "開く"),
        FileAction::Import => ("デザインを読み込む", Choice::Open, "読み込む"),
        FileAction::Export => ("デザインを書き出す", Choice::Save, "保存"),
    };
    let dialog = gtk::FileChooserDialog::with_buttons(
        Some(title),
        parent().as_ref(),
        mode,
        &[("キャンセル", Response::Cancel), (ok, Response::Accept)],
    );
    dialog.set_modal(true);
    if mode == Choice::SelectFolder {
        // The initial "Recent" pseudo-folder has no selection. GTK can
        // leave Open disabled there even after Ctrl+L and a valid path.
        dialog.set_current_folder(gtk::glib::home_dir());
    } else {
        let filter = gtk::FileFilter::new();
        filter.add_pattern("*.zip");
        filter.add_pattern("*.ZIP");
        filter.add_pattern("*.css");
        filter.add_pattern("*.CSS");
        filter.set_name(Some("ZIP / CSS"));
        dialog.add_filter(filter);
    }
    if mode == Choice::Save {
        dialog.set_current_name("Gargantua.zip");
        dialog.set_do_overwrite_confirmation(true);
    }
    let result = if dialog.run() == Response::Accept {
        dialog.filename()
    } else {
        None
    };
    dialog.close();
    result
}

#[cfg(target_os = "linux")]
pub(super) fn alert(message: impl AsRef<str>) {
    let dialog = gtk::MessageDialog::new(
        parent().as_ref(),
        gtk::DialogFlags::MODAL,
        gtk::MessageType::Warning,
        gtk::ButtonsType::Close,
        message.as_ref(),
    );
    dialog.set_title("Gargantua");
    dialog.run();
    dialog.close();
}

#[cfg(target_os = "linux")]
pub(super) fn ask(title: &str, description: &str) -> bool {
    use gtk::ResponseType as Response;
    let dialog = gtk::Dialog::with_buttons(
        Some(title),
        parent().as_ref(),
        gtk::DialogFlags::MODAL,
        &[("キャンセル", Response::Cancel), ("OK", Response::Ok)],
    );
    dialog.set_default_response(Response::Cancel);
    let text = gtk::Label::new(Some(description));
    text.set_selectable(true);
    text.set_line_wrap(true);
    text.set_line_wrap_mode(gtk::pango::WrapMode::WordChar);
    text.set_xalign(0.);
    text.set_max_width_chars(60);
    text.set_margin(16);
    let scroll = gtk::ScrolledWindow::new(None::<&gtk::Adjustment>, None::<&gtk::Adjustment>);
    scroll.set_min_content_width(440);
    scroll.set_min_content_height(90);
    scroll.set_max_content_height(360);
    scroll.set_propagate_natural_height(true);
    scroll.add(&text);
    dialog.content_area().pack_start(&scroll, true, true, 0);
    dialog.show_all();
    let approved = dialog.run() == Response::Ok;
    dialog.close();
    approved
}
