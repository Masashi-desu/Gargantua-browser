// No Chromium, network client, or renderer in this process. Only the trusted
// supervisor starts it. Keys use anonymous pipes, never argv or environment.
#include <algorithm>
#include <iostream>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#include <shobjidl.h>
#include <wincred.h>
#include <fcntl.h>
#include <io.h>
#else
#include <gtk/gtk.h>
#include <libsecret/secret.h>
#endif

namespace {
constexpr int kError = 2;
constexpr int kCancel = 1;
// Version 5 with the quiet zone supplied by sync.key.qr.
constexpr int kSide = 45;
constexpr int kDisplayMs = 60000;

template <typename Fill>
void DrawCode(const std::string& modules, int width, int height, Fill fill) {
  const int scale = (std::min)(width, height) / kSide;
  const int left = (width - scale * kSide) / 2, top = (height - scale * kSide) / 2;
  for (int y = 0; y < kSide; ++y) {
    for (int x = 0; x < kSide; ++x) {
      if (modules[y * kSide + x] == '1') fill(left + x * scale, top + y * scale, scale);
    }
  }
}

bool Account(const std::string& id) {
  return id.size() == 36 && std::all_of(id.begin(), id.end(), [](unsigned char c) {
    return (c >= 'a' && c <= 'f') || (c >= '0' && c <= '9') || c == '-';
  });
}
bool Secret(const std::string& key) {
  return key.size() == 51 && (key.substr(0, 3) == "P2-" || key.substr(0, 3) == "M2-") &&
         key.find_first_not_of("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_") == std::string::npos;
}

bool Invitation(const std::string& value) {
  return value.size() == 57 && value.substr(0, 3) == "G2-" &&
         value.find_first_not_of("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_") == std::string::npos;
}

#ifdef _WIN32
std::wstring Wide(const std::string& s) {
  const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.c_str(), -1, nullptr, 0);
  if (n <= 0) return {};
  std::wstring value(n, 0);
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, s.c_str(), -1, value.data(), n);
  value.pop_back();
  return value;
}
std::string UTF8(const wchar_t* s) {
  const int n = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, s, -1, nullptr, 0, nullptr, nullptr);
  if (n <= 0) return {};
  std::string value(n, 0);
  WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, s, -1, value.data(), n, nullptr, nullptr);
  value.pop_back();
  return value;
}

int Credential(const std::string& op, const std::string& account, std::string& key) {
  auto name = Wide("org.gargantua.browser.sync." + account);
  if (op == "read") {
    PCREDENTIALW item = nullptr;
    if (!CredReadW(name.c_str(), CRED_TYPE_GENERIC, 0, &item)) return kError;
    if (item->CredentialBlobSize == 51) {
      key.assign(reinterpret_cast<const char*>(item->CredentialBlob), item->CredentialBlobSize);
    }
    CredFree(item);
    if (!Secret(key)) return kError;
    std::cout << key;
    return 0;
  }
  if (op == "forget") return CredDeleteW(name.c_str(), CRED_TYPE_GENERIC, 0) ? 0 : kError;
  CREDENTIALW item{};
  item.Type = CRED_TYPE_GENERIC;
  item.TargetName = name.data();
  item.CredentialBlob = reinterpret_cast<LPBYTE>(key.data());
  item.CredentialBlobSize = static_cast<DWORD>(key.size());
  item.Persist = CRED_PERSIST_LOCAL_MACHINE;
  return CredWriteW(&item, 0) ? 0 : kError;
}

int ChooseFolder(bool share) {
  if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return kError;
  IFileOpenDialog* dialog = nullptr;
  int status = kError;
  if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog)))) {
    dialog->SetTitle(share ? L"一時共有するフォルダを選択" : L"Gargantua の同期先フォルダを追加");
    dialog->SetOptions(FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_DONTADDTORECENT);
    const HRESULT result = dialog->Show(nullptr);
    IShellItem* item = nullptr;
    if (SUCCEEDED(result) && SUCCEEDED(dialog->GetResult(&item))) {
      PWSTR raw = nullptr;
      if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH, &raw))) {
        std::cout << UTF8(raw);
        status = 0;
        CoTaskMemFree(raw);
      }
      item->Release();
    } else if (result == HRESULT_FROM_WIN32(ERROR_CANCELLED)) status = kCancel;
    dialog->Release();
  }
  CoUninitialize();
  return status;
}

struct KeyRequest {
  std::string& key;
  std::string provider;
};

INT_PTR CALLBACK KeyDialog(HWND dialog, UINT message, WPARAM param, LPARAM data) {
  if (message == WM_INITDIALOG) {
    auto* request = reinterpret_cast<KeyRequest*>(data);
    auto* key = &request->key;
    if (!request->provider.empty()) {
      SetWindowTextW(dialog, L"Gargantua API キーを登録");
      SetDlgItemTextW(dialog, 101, Wide(request->provider).c_str());
      SetDlgItemTextW(dialog, IDOK, L"同意して登録");
    }
    SetWindowLongPtrW(dialog, DWLP_USER, data);
    SendDlgItemMessageW(dialog, 102, EM_SETLIMITTEXT, request->provider.empty() ? 64 : 4097, 0);
    if (key->empty()) {
      SendDlgItemMessageW(dialog, 102, EM_SETPASSWORDCHAR, 0x25cf, 0);
    } else {
      SetDlgItemTextW(dialog, 101, L"発行から10分間、1台のみ有効です。登録後に確認コードを照合してください。");
      SetDlgItemTextW(dialog, 102, Wide(*key).c_str());
      SendDlgItemMessageW(dialog, 102, EM_SETREADONLY, TRUE, 0);
      ShowWindow(GetDlgItem(dialog, IDCANCEL), SW_HIDE);
      if (!SetTimer(dialog, 1, kDisplayMs, nullptr)) EndDialog(dialog, kError);
    }
    return TRUE;
  }
  if (message == WM_TIMER && param == 1) { EndDialog(dialog, 0); return TRUE; }
  if (message == WM_CLOSE) { EndDialog(dialog, kCancel); return TRUE; }
  if (message != WM_COMMAND) return FALSE;
  if (LOWORD(param) == IDCANCEL) { EndDialog(dialog, kCancel); return TRUE; }
  if (LOWORD(param) != IDOK) return FALSE;
  auto* request = reinterpret_cast<KeyRequest*>(GetWindowLongPtrW(dialog, DWLP_USER));
  if (request && request->key.empty()) {
    auto* key = &request->key;
    wchar_t value[4098]{};
    GetDlgItemTextW(dialog, 102, value, 4098);
    *key = UTF8(value);
    SecureZeroMemory(value, sizeof(value));
    if (request->provider.empty() && !Invitation(*key)) { key->clear(); MessageBeep(MB_ICONWARNING); return TRUE; }
    std::cout << *key;
  }
  EndDialog(dialog, 0);
  return TRUE;
}

int AskKey(std::string& key, const std::string& provider = {}) {
  KeyRequest request{key, provider};
  return static_cast<int>(DialogBoxParamW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(100),
      nullptr, KeyDialog, reinterpret_cast<LPARAM>(&request)));
}

INT_PTR CALLBACK QRDialog(HWND dialog, UINT message, WPARAM param, LPARAM data) {
  if (message == WM_INITDIALOG) {
    SetWindowLongPtrW(dialog, DWLP_USER, data);
    if (!SetTimer(dialog, 1, kDisplayMs, nullptr)) EndDialog(dialog, kError);
    return TRUE;
  }
  if (message == WM_DRAWITEM && param == 202) {
    const auto* item = reinterpret_cast<DRAWITEMSTRUCT*>(data);
    const auto* modules = reinterpret_cast<const std::string*>(GetWindowLongPtrW(dialog, DWLP_USER));
    if (!modules) return FALSE;
    const RECT& bounds = item->rcItem;
    FillRect(item->hDC, &bounds, static_cast<HBRUSH>(GetStockObject(WHITE_BRUSH)));
    const auto black = static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    DrawCode(*modules, bounds.right - bounds.left, bounds.bottom - bounds.top, [&](int x, int y, int size) {
      RECT rect{bounds.left + x, bounds.top + y, bounds.left + x + size, bounds.top + y + size};
      FillRect(item->hDC, &rect, black);
    });
    return TRUE;
  }
  if (message == WM_CLOSE || (message == WM_TIMER && param == 1) ||
      (message == WM_ACTIVATE && LOWORD(param) == WA_INACTIVE) ||
      (message == WM_COMMAND && (LOWORD(param) == IDCANCEL || LOWORD(param) == IDOK))) {
    KillTimer(dialog, 1);
    EndDialog(dialog, 0);
    return TRUE;
  }
  return FALSE;
}

int ShowQR(const std::string& modules) {
  return static_cast<int>(DialogBoxParamW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(200),
      nullptr, QRDialog, reinterpret_cast<LPARAM>(&modules)));
}

INT_PTR CALLBACK ProfileDialog(HWND dialog, UINT message, WPARAM param, LPARAM data) {
  if (message == WM_INITDIALOG) {
    const auto& names = *reinterpret_cast<const std::vector<std::string>*>(data);
    for (const auto& name : names) {
      if (SendDlgItemMessageW(dialog, 302, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(Wide(name).c_str())) < 0) {
        EndDialog(dialog, kError);
        return TRUE;
      }
    }
    EnableWindow(GetDlgItem(dialog, IDOK), FALSE);
    return TRUE;
  }
  if (message != WM_COMMAND) return FALSE;
  if (LOWORD(param) == IDCANCEL) {
    EndDialog(dialog, kCancel);
    return TRUE;
  }
  const auto selection = SendDlgItemMessageW(dialog, 302, LB_GETCURSEL, 0, 0);
  if (LOWORD(param) == 302 && HIWORD(param) == LBN_SELCHANGE) {
    EnableWindow(GetDlgItem(dialog, IDOK), selection != LB_ERR);
    return TRUE;
  }
  if (selection == LB_ERR || (LOWORD(param) != IDOK &&
      !(LOWORD(param) == 302 && HIWORD(param) == LBN_DBLCLK))) return FALSE;
  std::cout << selection;
  EndDialog(dialog, 0);
  return TRUE;
}

int ChooseProfile(const std::vector<std::string>& names) {
  return static_cast<int>(DialogBoxParamW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(300),
      nullptr, ProfileDialog, reinterpret_cast<LPARAM>(&names)));
}

int Confirm(const std::string& message, bool deletion) {
  return MessageBoxW(nullptr, Wide(message).c_str(), deletion ? L"Gargantua プロフィールの削除" : L"Gargantua クラウド同期",
                     MB_OKCANCEL | (deletion ? MB_ICONWARNING : MB_ICONINFORMATION) | MB_DEFBUTTON2) == IDOK ? 0 : kCancel;
}
#else
int Credential(const std::string& op, const std::string& account, std::string& key) {
  SecretSchema schema{};
  schema.name = "org.gargantua.browser.sync";
  schema.attributes[0] = {"account", SECRET_SCHEMA_ATTRIBUTE_STRING};
  GError* error = nullptr;
  bool success = false;
  if (op == "read") {
    gchar* value = secret_password_lookup_sync(&schema, nullptr, &error, "account", account.c_str(), nullptr);
    if (value) {
      key = value;
      secret_password_free(value);
      success = Secret(key);
      if (success) std::cout << key;
    }
  } else if (op == "forget") {
    success = secret_password_clear_sync(&schema, nullptr, &error, "account", account.c_str(), nullptr);
  } else {
    success = secret_password_store_sync(&schema, SECRET_COLLECTION_DEFAULT, "Gargantua sync",
        key.c_str(), nullptr, &error, "account", account.c_str(), nullptr);
  }
  if (error) g_error_free(error);
  return success ? 0 : kError;
}
int ChooseFolder(bool share) {
  auto* dialog = gtk_file_chooser_dialog_new(share ? "一時共有するフォルダを選択" : "Gargantua の同期先フォルダを追加", nullptr,
      GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER, "キャンセル", GTK_RESPONSE_CANCEL,
      "追加", GTK_RESPONSE_ACCEPT, nullptr);
  int result = kCancel;
  if (gtk_dialog_run(GTK_DIALOG(dialog)) == GTK_RESPONSE_ACCEPT) {
    gchar* path = gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(dialog));
    if (path) std::cout << path;
    result = path ? 0 : kError;
    g_free(path);
  }
  gtk_widget_destroy(dialog);
  return result;
}
int AskKey(std::string& key, const std::string& provider = {}) {
  const bool enter = key.empty();
  auto* dialog = gtk_dialog_new_with_buttons(provider.empty() ? "Gargantua クラウド同期" : "Gargantua API キーを登録",
      nullptr, GTK_DIALOG_MODAL, !provider.empty() ? "同意して登録" : enter ? "設定" : "閉じる", GTK_RESPONSE_OK, nullptr);
  if (enter) gtk_dialog_add_button(GTK_DIALOG(dialog), "キャンセル", GTK_RESPONSE_CANCEL);
  auto* content = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
  gtk_container_set_border_width(GTK_CONTAINER(content), 20);
  gtk_box_set_spacing(GTK_BOX(content), 12);
  auto* prompt = gtk_label_new(enter ? "管理する PC に表示した登録コードを入力してください。"
                                     : "発行から10分間、1台のみ有効です。登録後に確認コードを照合してください。");
  if (!provider.empty()) {
    gtk_label_set_text(GTK_LABEL(prompt), provider.c_str());
    gtk_label_set_line_wrap(GTK_LABEL(prompt), TRUE);
    gtk_label_set_line_wrap_mode(GTK_LABEL(prompt), PANGO_WRAP_WORD_CHAR);
    gtk_label_set_max_width_chars(GTK_LABEL(prompt), 64);
  }
  auto* entry = gtk_entry_new();
  gtk_entry_set_width_chars(GTK_ENTRY(entry), 64);
  gtk_entry_set_max_length(GTK_ENTRY(entry), provider.empty() ? 64 : 4097);
  gtk_entry_set_visibility(GTK_ENTRY(entry), !enter);
  gtk_editable_set_editable(GTK_EDITABLE(entry), enter);
  if (!enter) gtk_entry_set_text(GTK_ENTRY(entry), key.c_str());
  gtk_container_add(GTK_CONTAINER(content), prompt);
  gtk_container_add(GTK_CONTAINER(content), entry);
  gtk_widget_show_all(dialog);
  int result = kCancel;
  const guint timer = enter ? 0 : g_timeout_add(kDisplayMs, [](gpointer widget) -> gboolean {
    gtk_dialog_response(GTK_DIALOG(widget), GTK_RESPONSE_OK);
    return G_SOURCE_CONTINUE;
  }, dialog);
  if (gtk_dialog_run(GTK_DIALOG(dialog)) == GTK_RESPONSE_OK) {
    if (enter) {
      key = gtk_entry_get_text(GTK_ENTRY(entry));
      if (!provider.empty() || Invitation(key)) std::cout << key;
    }
    result = !provider.empty() || Invitation(key) ? 0 : kError;
  }
  if (timer) g_source_remove(timer);
  gtk_widget_destroy(dialog);
  return result;
}
gboolean PaintQR(GtkWidget* widget, cairo_t* context, gpointer data) {
  cairo_set_source_rgb(context, 1, 1, 1);
  cairo_paint(context);
  cairo_set_source_rgb(context, 0, 0, 0);
  DrawCode(*static_cast<const std::string*>(data), gtk_widget_get_allocated_width(widget),
           gtk_widget_get_allocated_height(widget), [&](int x, int y, int size) {
             cairo_rectangle(context, x, y, size, size);
           });
  cairo_fill(context);
  return TRUE;
}

int ShowQR(std::string& modules) {
  auto* dialog = gtk_dialog_new_with_buttons("Gargantua 端末登録用のQRコード", nullptr,
      GTK_DIALOG_MODAL, "閉じる", GTK_RESPONSE_CLOSE, nullptr);
  auto* content = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
  gtk_container_set_border_width(GTK_CONTAINER(content), 20);
  gtk_box_set_spacing(GTK_BOX(content), 14);
  gtk_container_add(GTK_CONTAINER(content), gtk_label_new(
      "モバイルの Gargantua で「クラウド同期」を開き、\n「QRコードを読み取る」を選んでください。"));
  auto* image = gtk_drawing_area_new();
  gtk_widget_set_size_request(image, 270, 270);
  gtk_widget_set_halign(image, GTK_ALIGN_CENTER);
  g_signal_connect(image, "draw", G_CALLBACK(PaintQR), &modules);
  gtk_container_add(GTK_CONTAINER(content), image);
  gtk_container_add(GTK_CONTAINER(content), gtk_label_new(
      "発行から10分間、1台のみ有効です。60秒後に閉じます。"));
  g_signal_connect(dialog, "focus-out-event", G_CALLBACK(+[](GtkWidget* widget, GdkEventFocus*, gpointer) -> gboolean {
    gtk_dialog_response(GTK_DIALOG(widget), GTK_RESPONSE_CLOSE);
    return FALSE;
  }), nullptr);
  const guint timer = g_timeout_add(kDisplayMs, [](gpointer widget) -> gboolean {
    gtk_dialog_response(GTK_DIALOG(widget), GTK_RESPONSE_CLOSE);
    return G_SOURCE_CONTINUE;
  }, dialog);
  gtk_widget_show_all(dialog);
  gtk_dialog_run(GTK_DIALOG(dialog));
  g_source_remove(timer);
  gtk_widget_destroy(dialog);
  return 0;
}

int ChooseProfile(const std::vector<std::string>& names) {
  auto* dialog = gtk_dialog_new_with_buttons("Gargantua プロフィールの選択", nullptr, GTK_DIALOG_MODAL,
      "キャンセル", GTK_RESPONSE_CANCEL, "開く", GTK_RESPONSE_ACCEPT, nullptr);
  auto* body = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
  gtk_container_set_border_width(GTK_CONTAINER(body), 18);
  auto* label = gtk_label_new("開くプロフィールを選択してください。");
  auto* choices = gtk_combo_box_text_new();
  gtk_label_set_mnemonic_widget(GTK_LABEL(label), choices);
  for (const auto& name : names) gtk_combo_box_text_append_text(GTK_COMBO_BOX_TEXT(choices), name.c_str());
  gtk_box_pack_start(GTK_BOX(body), label, FALSE, FALSE, 6);
  gtk_box_pack_start(GTK_BOX(body), choices, FALSE, FALSE, 6);
  gtk_dialog_set_response_sensitive(GTK_DIALOG(dialog), GTK_RESPONSE_ACCEPT, FALSE);
  g_signal_connect(choices, "changed", G_CALLBACK(+[](GtkComboBox* box, gpointer data) {
    gtk_dialog_set_response_sensitive(GTK_DIALOG(data), GTK_RESPONSE_ACCEPT, gtk_combo_box_get_active(box) >= 0);
  }), dialog);
  gtk_widget_show_all(dialog);
  const int response = gtk_dialog_run(GTK_DIALOG(dialog));
  const int index = gtk_combo_box_get_active(GTK_COMBO_BOX(choices));
  gtk_widget_destroy(dialog);
  if (response != GTK_RESPONSE_ACCEPT || index < 0) return kCancel;
  std::cout << index;
  return 0;
}

int Confirm(const std::string& message, bool deletion) {
  auto* dialog = gtk_message_dialog_new(nullptr, GTK_DIALOG_MODAL, GTK_MESSAGE_QUESTION,
                                        GTK_BUTTONS_OK_CANCEL, "%s", message.c_str());
  gtk_window_set_title(GTK_WINDOW(dialog), deletion ? "Gargantua プロフィールの削除" : "Gargantua クラウド同期");
  gtk_dialog_set_default_response(GTK_DIALOG(dialog), GTK_RESPONSE_CANCEL);
  const int response = gtk_dialog_run(GTK_DIALOG(dialog));
  gtk_widget_destroy(dialog);
  return response == GTK_RESPONSE_OK ? 0 : kCancel;
}
#endif
}  // namespace

int main(int argc, char** argv) {
  if (argc != 2) return kError;
#ifdef _WIN32
  _setmode(_fileno(stdin), _O_BINARY);
  _setmode(_fileno(stdout), _O_BINARY);
  SetDefaultDllDirectories(LOAD_LIBRARY_SEARCH_SYSTEM32);
#endif
  const std::string op = argv[1];
  std::string data;
  if (!std::getline(std::cin, data) || data.size() > 4096) return kError;
  if (op == "read" || op == "store" || op == "forget") {
    if (!Account(data)) return kError;
    std::string secret;
    if (op == "store" && (!std::getline(std::cin, secret) || !Secret(secret))) return kError;
    return Credential(op, data, secret);
  }
#ifndef _WIN32
  if (!gtk_init_check(nullptr, nullptr)) return kError;
#endif
  if (op == "folder" || op == "share-folder") return ChooseFolder(op == "share-folder");
  if (op == "choose-profile") {
    std::vector<std::string> names;
    do {
      if (data.empty() || data.size() > 4096 || data.find('\0') != std::string::npos) return kError;
      names.push_back(data);
    } while (std::getline(std::cin, data));
    return ChooseProfile(names);
  }
  if ((op == "confirm" || op == "confirm-profile-deletion") && !data.empty())
    return Confirm(data, op == "confirm-profile-deletion");
  if (op == "qr" && data.size() == kSide * kSide && data.find_first_not_of("01") == std::string::npos) {
    return ShowQR(data);
  }
  if (op == "provider-key" && !data.empty()) {
    std::string key;
    return AskKey(key, data);
  }
  if ((op == "show" && Invitation(data)) || (op == "pair" && data.empty())) return AskKey(data);
  return kError;
}
