#include "common_ui.h"
#include "window.h"
#include "include/cef_app.h"
#include "include/cef_parser.h"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <map>
#include <utility>
#ifdef _WIN32
#include <commctrl.h>
#else
#include <dlfcn.h>
#include <gtk/gtk.h>
#include <gdk/gdkx.h>
#endif

namespace gargantua {
namespace {
using Callback = void (*)(const char*, uintptr_t);
using Main = int (*)(const char*, Callback, void (*)(), bool);
using PublishState = bool (*)(const char*);
using FinishClose = void (*)(bool);
using SchedulePump = void (*)(int64_t);
using ConfirmPrompt = bool (*)(const char*);
using Shortcut = bool (*)(uint32_t, bool, bool, bool);
Main start = nullptr;
PublishState publish = nullptr;
FinishClose finish = nullptr;
SchedulePump schedule_pump = nullptr;
ConfirmPrompt confirm = nullptr;
Shortcut shortcut = nullptr;
CommonUI* instance = nullptr;
uintptr_t ready = 0;

void Receive(const char* json, uintptr_t parent) {
  auto message = CefParseJSON(json, std::strlen(json), JSON_PARSER_RFC);
  if (!message || message->GetType() != VTYPE_DICTIONARY) return;
  auto event = message->GetDictionary();
  const auto kind = Text(event, "kind");
  if (kind == "ready") ready = parent;
  if (instance) instance->Event(event, parent);
}

CefRect Bounds(Dict data, double scale) {
  auto get = [&](const char* key) { return static_cast<int>(std::round(data->GetDouble(key) * scale)); };
  return CefRect(get("x"), get("y"), get("width"), get("height"));
}

#ifdef _WIN32
std::wstring Wide(const std::string& value) { return CefString(value).ToWString(); }
std::wstring InputText(HWND hwnd) {
  std::wstring value(GetWindowTextLengthW(hwnd) + 1, L'\0');
  value.resize(GetWindowTextW(hwnd, value.data(), static_cast<int>(value.size())));
  return value;
}
LRESULT CALLBACK Input(HWND hwnd, UINT msg, WPARAM w, LPARAM l, UINT_PTR, DWORD_PTR data) {
  if (msg == WM_KILLFOCUS && instance) {
    const auto url = Wide(*reinterpret_cast<const std::string*>(data));
    if (InputText(hwnd) != url) SetWindowTextW(hwnd, url.c_str());
  }
  if (msg == WM_KEYDOWN && w == 'A' && GetKeyState(VK_CONTROL) < 0) {
    SendMessageW(hwnd, EM_SETSEL, 0, -1);
    return 0;
  }
  if (msg == WM_CHAR && w == VK_RETURN) {
    if (instance) {
      const auto text = InputText(hwnd);
      auto event = Object();
      event->SetString("kind", "nativeAddress");
      event->SetString("value", text);
      instance->Event(event, 0);
    }
    return 0;
  }
  return DefSubclassProc(hwnd, msg, w, l);
}
using Widget = HWND;
void Place(Widget widget, const CefRect& r) {
  SetWindowPos(widget, HWND_TOP, r.x, r.y, r.width, r.height, SWP_SHOWWINDOW | SWP_NOACTIVATE);
}
void Hide(Widget widget) { ShowWindow(widget, SW_HIDE); }
void Destroy(Widget widget) { if (IsWindow(widget)) DestroyWindow(widget); }
#else
using Widget = GtkWidget*;
Widget Slot(Widget parent) {
  auto widget = gtk_event_box_new();
  // GtkFixed sometimes allocates a child at its previous natural size after
  // reflow. Match both browser parents and the native entry to the new slot.
  g_signal_connect(widget, "size-allocate", G_CALLBACK(+[](GtkWidget* box, GtkAllocation* size, gpointer) {
    auto allocated = *size;
    gtk_widget_get_size_request(box, &allocated.width, &allocated.height);
    if (allocated.width > 0 && allocated.height > 0 &&
        (allocated.width != size->width || allocated.height != size->height)) {
      gtk_widget_size_allocate(box, &allocated);
    }
  }), nullptr);
  gtk_fixed_put(GTK_FIXED(parent), widget, 0, 0);
  return widget;
}
void Place(Widget widget, const CefRect& r) {
  gtk_fixed_move(GTK_FIXED(gtk_widget_get_parent(widget)), widget, r.x, r.y);
  gtk_widget_set_size_request(widget, r.width, r.height);
  gtk_widget_show(widget);
  GtkAllocation allocation{r.x, r.y, r.width, r.height};
  gtk_widget_size_allocate(widget, &allocation);
}
void Hide(Widget widget) { gtk_widget_hide(widget); }
void Destroy(Widget widget) { gtk_widget_destroy(widget); }
#endif
}  // namespace

struct CommonUI::Native {
  Widget parent = nullptr, address = nullptr, address_box = nullptr;
  // Latest location from the host, separate from the user's in-progress edit.
  std::string location;
  std::map<std::string, Widget> containers;
  CefRect content;
  std::string mode, selected;
  CefRefPtr<CefBrowser> browser;
  int address_fill = -1;
  bool dark_address = false;

#ifdef _WIN32
  static LRESULT CALLBACK PaintAddress(HWND host, UINT msg, WPARAM w, LPARAM l, UINT_PTR, DWORD_PTR data) {
    auto& ui = *reinterpret_cast<Native*>(data);
    if (msg == WM_CTLCOLOREDIT && reinterpret_cast<HWND>(l) == ui.address && ui.address_fill >= 0) {
      auto dc = reinterpret_cast<HDC>(w);
      SetTextColor(dc, ui.dark_address ? RGB(255, 255, 255) : RGB(0, 0, 0));
      SetBkColor(dc, ui.address_fill);
      SetDCBrushColor(dc, ui.address_fill);
      return reinterpret_cast<LRESULT>(GetStockObject(DC_BRUSH));
    }
    return DefSubclassProc(host, msg, w, l);
  }

  ~Native() {
    if (parent && IsWindow(parent)) RemoveWindowSubclass(parent, PaintAddress, 1);
  }
#else
  GtkCssProvider* entry_style = nullptr;  // owned by the GtkEntry's style context
#endif

  // The common UI sends RGB bytes only. Never pass theme CSS, markup or a
  // foreground chosen by the theme to the native address editor.
  void AddressAppearance(Dict event) {
    auto color = event->GetList("addressColor");
    const bool enabled = color && color->GetSize() == 3;
    const int r = enabled ? color->GetInt(0) : 0;
    const int g = enabled ? color->GetInt(1) : 0;
    const int b = enabled ? color->GetInt(2) : 0;
    const int fill = enabled ? r | (g << 8) | (b << 16) : -1;
    const bool dark = event->GetBool("darkAddress");
    if (address_fill == fill && dark_address == dark) return;
    address_fill = fill;
    dark_address = dark;
#ifdef _WIN32
    InvalidateRect(address, nullptr, TRUE);
#else
    std::string style;
    if (enabled) {
      style = "entry { background-image: none; background-color: rgb(" +
              std::to_string(r) + "," + std::to_string(g) + "," + std::to_string(b) +
              "); color: " + (dark ? "#fff" : "#000") +
              "; min-height: 0; padding: 0 10px; border-radius: 9px; }"
              "entry:not(:focus) { border-color: transparent; box-shadow: none; }";
    }
    gtk_css_provider_load_from_data(entry_style, style.c_str(), -1, nullptr);
#endif
  }

  void Create(uintptr_t handle) {
    if (parent || !handle) return;
    parent = reinterpret_cast<Widget>(handle);
#ifdef _WIN32
    address = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"", WS_CHILD | WS_TABSTOP | ES_AUTOHSCROLL,
                              0, 0, 1, 1, parent, nullptr, GetModuleHandleW(nullptr), nullptr);
    SendMessageW(address, WM_SETFONT, reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
    SendMessageW(address, EM_SETLIMITTEXT, 8192, 0);
    SendMessageW(address, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"検索語、URL、ローカルパスを入力"));
    SetWindowSubclass(address, Input, 1, reinterpret_cast<DWORD_PTR>(&location));
    SetWindowSubclass(parent, PaintAddress, 1, reinterpret_cast<DWORD_PTR>(this));
    address_box = address;
#else
    // Unlike F11, Escape may be delivered to the active GTK top-level
    // rather than to the embedded X11 browser. Handle only renderer fullscreen.
    g_signal_connect(gtk_widget_get_toplevel(parent), "key-press-event",
        G_CALLBACK(+[](GtkWidget*, GdkEventKey* event, gpointer) -> gboolean {
          if (event->keyval != GDK_KEY_Escape || !instance) return FALSE;
          auto& active = *instance->native_;
          if (active.mode != "browser" || !active.browser || !active.browser->IsValid() ||
              !active.browser->GetHost()->IsFullscreen()) return FALSE;
          active.browser->GetHost()->ExitFullscreen(true);
          return TRUE;
        }), nullptr);
    address = gtk_entry_new();
    entry_style = gtk_css_provider_new();
    gtk_style_context_add_provider(gtk_widget_get_style_context(address), GTK_STYLE_PROVIDER(entry_style),
                                   GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(entry_style);
    gtk_entry_set_placeholder_text(GTK_ENTRY(address), "検索語、URL、ローカルパスを入力");
    gtk_entry_set_max_length(GTK_ENTRY(address), 8192);
    gtk_entry_set_width_chars(GTK_ENTRY(address), 1);
    address_box = Slot(parent);
    gtk_container_add(GTK_CONTAINER(address_box), address);
    gtk_widget_show(address);
    g_signal_connect(address, "focus-out-event", G_CALLBACK(+[](GtkEntry* entry, GdkEvent*, gpointer) -> gboolean {
      if (instance && instance->native_->location != gtk_entry_get_text(entry))
        gtk_entry_set_text(entry, instance->native_->location.c_str());
      return FALSE;
    }), nullptr);
    g_signal_connect(address, "activate", G_CALLBACK(+[](GtkEntry* entry, gpointer) {
      if (!instance) return;
      auto event = Object();
      event->SetString("kind", "nativeAddress");
      event->SetString("value", gtk_entry_get_text(entry));
      instance->Event(event, 0);
    }), nullptr);
#endif
  }

  void Layout() {
    for (const auto& [tab, widget] : containers) {
      if (mode != "browser" || tab != selected || !browser || !browser->IsValid() || content.IsEmpty()) {
        Hide(widget);
        continue;
      }
      Place(widget, content);
      auto handle = browser->GetHost()->GetWindowHandle();
      if (!handle) continue;
#ifdef _WIN32
      MoveWindow(handle, 0, 0, content.width, content.height, TRUE);
#else
      const int scale = gtk_widget_get_scale_factor(widget);
      XMoveResizeWindow(GDK_DISPLAY_XDISPLAY(gtk_widget_get_display(widget)), handle, 0, 0,
                        content.width * scale, content.height * scale);
#endif
      browser->GetHost()->NotifyMoveOrResizeStarted();
    }
  }
};

bool CommonUI::Load() {
  const auto choice = std::getenv("GARGANTUA_UI");
  if (choice && std::strcmp(choice, "native") == 0) return false;
#ifdef _WIN32
  wchar_t executable[32768];
  const DWORD length = GetModuleFileNameW(nullptr, executable, 32768);
  if (!length || length >= 32768) return false;
  auto path = std::filesystem::path(executable).parent_path() / L"gargantua_ui.dll";
  auto library = LoadLibraryExW(path.c_str(), nullptr, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!library) return false;
  auto symbol = [&](const char* name) { return GetProcAddress(library, name); };
#else
  // Native CEF child windows on Linux require an X11 parent. Pure Wayland
  // sessions continue to use the existing Views implementation.
  const auto display = std::getenv("DISPLAY");
  if (!display || !*display) return false;
  std::error_code error;
  auto path = std::filesystem::read_symlink("/proc/self/exe", error);
  if (error || !path.is_absolute()) return false;
  path = path.parent_path() / "libgargantua_ui.so";
  auto library = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (!library) return false;
  auto symbol = [&](const char* name) { return dlsym(library, name); };
  gdk_set_allowed_backends("x11");
#endif
  start = reinterpret_cast<Main>(symbol("gargantua_ui_run"));
  publish = reinterpret_cast<PublishState>(symbol("gargantua_ui_publish"));
  finish = reinterpret_cast<FinishClose>(symbol("gargantua_ui_finish"));
  confirm = reinterpret_cast<ConfirmPrompt>(symbol("gargantua_ui_confirm"));
  shortcut = reinterpret_cast<Shortcut>(symbol("gargantua_ui_shortcut"));
  schedule_pump = reinterpret_cast<SchedulePump>(symbol("gargantua_ui_schedule"));
  if (!publish || !finish || !confirm || !shortcut || !schedule_pump) start = nullptr;
  return Enabled();
}
bool CommonUI::Enabled() { return start != nullptr; }
void CommonUI::Schedule(int64_t delay_ms) {
  if (schedule_pump) schedule_pump(delay_ms);
}
int CommonUI::Run(const std::string& root) { return start(root.c_str(), Receive, CefDoMessageLoopWork, false); }
void CommonUI::Finish(bool allow) { if (finish) finish(allow); }
bool CommonUI::Confirm(const std::string& question) { return confirm && confirm(question.c_str()); }

CommonUI::CommonUI(Window* owner) : native_(std::make_unique<Native>()), owner_(owner) {
  instance = this;
  native_->Create(ready);
}
CommonUI::~CommonUI() {
  instance = nullptr;
  if (native_->address_box) Destroy(native_->address_box);
}

void CommonUI::Event(Dict event, uintptr_t parent) {
  const auto kind = Text(event, "kind");
  if (kind == "ready") {
    native_->Create(parent);
  } else if (kind == "geometry") {
    native_->mode = Text(event, "mode");
    auto content = event->GetDictionary("content");
    auto address = event->GetDictionary("address");
    if (content) {
#ifdef _WIN32
      const double scale = event->GetDouble("scale");
#else
      const double scale = 1.;
#endif
      native_->content = Bounds(content, scale);
      if (address) {
        native_->AddressAppearance(event);
        Place(native_->address_box, Bounds(address, scale));
      }
    }
    if (!address && native_->address_box) Hide(native_->address_box);
    if (native_->mode == "preview" && native_->browser && native_->browser->IsValid() &&
        native_->browser->GetHost()->IsFullscreen()) {
      native_->browser->GetHost()->ExitFullscreen(true);
    }
    native_->Layout();
  } else {
    owner_->DesktopAction(event);
  }
}

void CommonUI::Publish(Dict state) {
  auto value = CefValue::Create();
  value->SetDictionary(state);
  auto text = CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString();
  publish(text.c_str());
}

bool CommonUI::Active(const std::string& mode) const {
  if (!native_->parent || native_->mode != mode) return false;
#ifdef _WIN32
  return GetForegroundWindow() == native_->parent && !IsIconic(native_->parent);
#else
  return gtk_window_is_active(GTK_WINDOW(gtk_widget_get_toplevel(native_->parent)));
#endif
}
bool CommonUI::HandleKey(const CefKeyboardInputEvent& event) const {
  const auto flags = event.modifiers;
  if (event.type != CEF_KEY_EVENT_RAWKEYDOWN || !native_->browser ||
      native_->mode != "browser" ||
      flags & (CEF_EVENTFLAG_ALTGR_DOWN | CEF_EVENTFLAG_COMMAND_DOWN | CEF_EVENTFLAG_IS_REPEAT)) return false;
  return shortcut(event.windows_key_code, flags & CEF_EVENTFLAG_CONTROL_DOWN,
                  flags & CEF_EVENTFLAG_SHIFT_DOWN, flags & CEF_EVENTFLAG_ALT_DOWN);
}
void CommonUI::Activate() {
  if (!native_->parent) return;
#ifdef _WIN32
  if (IsIconic(native_->parent)) ShowWindow(native_->parent, SW_RESTORE);
  SetForegroundWindow(native_->parent);
#else
  gtk_window_present(GTK_WINDOW(gtk_widget_get_toplevel(native_->parent)));
#endif
}
void CommonUI::FocusAddress() {
  if (!native_->address) return;
#ifdef _WIN32
  SetFocus(native_->address);
  SendMessageW(native_->address, EM_SETSEL, 0, -1);
#else
  gtk_widget_grab_focus(native_->address);
  gtk_editable_select_region(GTK_EDITABLE(native_->address), 0, -1);
#endif
}
void CommonUI::Address(const std::string& text, bool force) {
  if (!native_->address) return;
  // An asynchronous settings or tab refresh can arrive between input and
  // Return, including when an accessibility client edits without focus.
  if (!force && text == native_->location) return;
  const auto previous = std::exchange(native_->location, text);
#ifdef _WIN32
  const auto value = InputText(native_->address);
  if (!force && GetFocus() == native_->address && value != Wide(previous)) return;
  const auto url = Wide(text);
  if (value != url) SetWindowTextW(native_->address, url.c_str());
#else
  auto entry = GTK_ENTRY(native_->address);
  auto value = gtk_entry_get_text(entry);
  if (!force && gtk_widget_has_focus(native_->address) && previous != value) return;
  if (text != value) gtk_entry_set_text(entry, text.c_str());
#endif
}

void CommonUI::Bind(const std::string& tab, CefWindowInfo& info) {
#ifdef _WIN32
  auto widget = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_CLIPCHILDREN | WS_CLIPSIBLINGS,
                                0, 0, 1, 1, native_->parent, nullptr, GetModuleHandleW(nullptr), nullptr);
  auto handle = widget;
#else
  auto widget = Slot(native_->parent);
  gtk_widget_realize(widget);
  auto window = gtk_widget_get_window(widget);
  gdk_window_ensure_native(window);
  auto handle = GDK_WINDOW_XID(window);
  // CEF and GTK talk to the X server on different connections. The parent
  // must already exist on the server when CEF reparents its X11 window.
  gdk_display_sync(gtk_widget_get_display(widget));
#endif
  native_->containers[tab] = widget;
  info.SetAsChild(handle, CefRect(0, 0, 1, 1));
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
}

void CommonUI::Release(const std::string& tab) {
  if (auto node = native_->containers.extract(tab); !node.empty()) Destroy(node.mapped());
  if (native_->selected == tab) {
    native_->selected.clear();
    native_->browser = nullptr;
  }
}
void CommonUI::Show(const std::string& tab, CefRefPtr<CefBrowser> browser) {
  if (native_->selected == tab && native_->browser == browser) return;
  if (native_->browser && native_->browser->IsValid() && native_->browser->GetHost()->IsFullscreen())
    native_->browser->GetHost()->ExitFullscreen(true);
  native_->selected = tab;
  native_->browser = browser;
  native_->Layout();
}
}  // namespace gargantua
