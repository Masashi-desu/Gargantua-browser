// No Chromium, network client, or renderer in this process. Only the trusted
// supervisor starts it. Keys use anonymous pipes, never argv or environment.
#include <algorithm>
#include <iostream>
#include <string>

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

bool Account(const std::string& id) {
  return id.size() == 36 && std::all_of(id.begin(), id.end(), [](unsigned char c) {
    return (c >= 'a' && c <= 'f') || (c >= '0' && c <= '9') || c == '-';
  });
}
bool Secret(const std::string& key) {
  return key.size() == 51 && key.substr(0, 3) == "G1-" &&
         key.find_first_not_of("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_") == std::string::npos;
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

int ChooseFolder() {
  if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return kError;
  IFileOpenDialog* dialog = nullptr;
  int status = kError;
  if (SUCCEEDED(CoCreateInstance(CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog)))) {
    dialog->SetTitle(L"Gargantua の同期先フォルダを追加");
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

INT_PTR CALLBACK KeyDialog(HWND dialog, UINT message, WPARAM param, LPARAM data) {
  if (message == WM_INITDIALOG) {
    auto* key = reinterpret_cast<std::string*>(data);
    SetWindowLongPtrW(dialog, DWLP_USER, data);
    SendDlgItemMessageW(dialog, 102, EM_SETLIMITTEXT, 64, 0);
    if (key->empty()) {
      SendDlgItemMessageW(dialog, 102, EM_SETPASSWORDCHAR, 0x25cf, 0);
    } else {
      SetDlgItemTextW(dialog, 101, L"このキーで別の端末を追加できます。第三者には渡さないでください。");
      SetDlgItemTextW(dialog, 102, Wide(*key).c_str());
      SendDlgItemMessageW(dialog, 102, EM_SETREADONLY, TRUE, 0);
      ShowWindow(GetDlgItem(dialog, IDCANCEL), SW_HIDE);
    }
    return TRUE;
  }
  if (message == WM_CLOSE) { EndDialog(dialog, kCancel); return TRUE; }
  if (message != WM_COMMAND) return FALSE;
  if (LOWORD(param) == IDCANCEL) { EndDialog(dialog, kCancel); return TRUE; }
  if (LOWORD(param) != IDOK) return FALSE;
  auto* key = reinterpret_cast<std::string*>(GetWindowLongPtrW(dialog, DWLP_USER));
  if (key && key->empty()) {
    wchar_t value[65]{};
    GetDlgItemTextW(dialog, 102, value, 65);
    *key = UTF8(value);
    SecureZeroMemory(value, sizeof(value));
    if (!Secret(*key)) { key->clear(); MessageBeep(MB_ICONWARNING); return TRUE; }
    std::cout << *key;
  }
  EndDialog(dialog, 0);
  return TRUE;
}

int AskKey(std::string& key) {
  return static_cast<int>(DialogBoxParamW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(100),
      nullptr, KeyDialog, reinterpret_cast<LPARAM>(&key)));
}
int Confirm(const std::string& message) {
  return MessageBoxW(nullptr, Wide(message).c_str(), L"Gargantua クラウド同期",
                     MB_OKCANCEL | MB_ICONINFORMATION | MB_DEFBUTTON2) == IDOK ? 0 : kCancel;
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
int ChooseFolder() {
  auto* dialog = gtk_file_chooser_dialog_new("Gargantua の同期先フォルダを追加", nullptr,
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
int AskKey(std::string& key) {
  const bool enter = key.empty();
  auto* dialog = gtk_dialog_new_with_buttons("Gargantua クラウド同期", nullptr, GTK_DIALOG_MODAL,
      enter ? "設定" : "閉じる", GTK_RESPONSE_OK, nullptr);
  if (enter) gtk_dialog_add_button(GTK_DIALOG(dialog), "キャンセル", GTK_RESPONSE_CANCEL);
  auto* content = gtk_dialog_get_content_area(GTK_DIALOG(dialog));
  gtk_container_set_border_width(GTK_CONTAINER(content), 20);
  gtk_box_set_spacing(GTK_BOX(content), 12);
  auto* prompt = gtk_label_new(enter ? "ほかの端末の同期キーを入力してください。元のキーは先に保管してください。"
                                     : "このキーで別の端末を追加できます。第三者には渡さないでください。");
  auto* entry = gtk_entry_new();
  gtk_entry_set_width_chars(GTK_ENTRY(entry), 64);
  gtk_entry_set_max_length(GTK_ENTRY(entry), 64);
  gtk_entry_set_visibility(GTK_ENTRY(entry), !enter);
  gtk_editable_set_editable(GTK_EDITABLE(entry), enter);
  if (!enter) gtk_entry_set_text(GTK_ENTRY(entry), key.c_str());
  gtk_container_add(GTK_CONTAINER(content), prompt);
  gtk_container_add(GTK_CONTAINER(content), entry);
  gtk_widget_show_all(dialog);
  int result = kCancel;
  if (gtk_dialog_run(GTK_DIALOG(dialog)) == GTK_RESPONSE_OK) {
    if (enter) {
      key = gtk_entry_get_text(GTK_ENTRY(entry));
      if (Secret(key)) std::cout << key;
    }
    result = Secret(key) ? 0 : kError;
  }
  gtk_widget_destroy(dialog);
  return result;
}
int Confirm(const std::string& message) {
  auto* dialog = gtk_message_dialog_new(nullptr, GTK_DIALOG_MODAL, GTK_MESSAGE_QUESTION,
                                        GTK_BUTTONS_OK_CANCEL, "%s", message.c_str());
  gtk_window_set_title(GTK_WINDOW(dialog), "Gargantua クラウド同期");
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
  if (op == "folder") return ChooseFolder();
  if (op == "confirm" && !data.empty()) return Confirm(data);
  if ((op == "show" && Secret(data)) || (op == "pair" && data.empty())) return AskKey(data);
  return kError;
}
