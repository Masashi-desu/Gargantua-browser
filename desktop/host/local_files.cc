#include "browser.h"
#include "static_view.h"
#include "include/cef_parser.h"

#include <algorithm>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <optional>
#include <utility>

#ifdef _WIN32
#include <shellapi.h>
#include <shlobj.h>
#else
#include <gio/gio.h>
#endif

namespace gargantua {
namespace {
namespace fs = std::filesystem;
constexpr auto kRoot = "https://files.gargantua.invalid/";

fs::path Native(const std::string& text) {
#ifdef _WIN32
  return CefString(text).ToWString();
#else
  return text;
#endif
}
std::string Utf8(const fs::path& path) {
#ifdef _WIN32
  return CefString(path.native()).ToString();
#else
  return path.native();
#endif
}
fs::path Home() {
#ifdef _WIN32
  const auto count = GetEnvironmentVariableW(L"USERPROFILE", nullptr, 0);
  if (!count) return {};
  std::wstring home(count, L'\0');
  const auto length = GetEnvironmentVariableW(L"USERPROFILE", home.data(), count);
  if (!length || length >= count) return {};
  home.resize(length);
  return home;
#else
  const auto* home = std::getenv("HOME");
  return home ? fs::path(home) : fs::path();
#endif
}

std::string Escape(const std::string& text) {
  std::string result;
  for (char c : text) {
    switch (c) {
      case '<': result += "&lt;"; break;
      case '>': result += "&gt;"; break;
      case '&': result += "&amp;"; break;
      default: result += c; break;
    }
  }
  return result;
}

// Paths stay in the browser process. Only escaped labels, inert previews and
// opaque links for this one listing are supplied to the isolated view.
struct Target {
  std::string path;
  bool file;
};
using Links = std::map<std::string, Target>;

struct Listing {
  Dict resources = Object();
  Links links;
  Dict desktop = Object();
  List items = CefListValue::Create(), crumbs = CefListValue::Create();
  std::map<std::string, std::string> targets;

  void Entry(List list, const fs::path& path, const std::string& name, bool folder, const std::string& detail = {}, bool is_file = false) {
    auto id = std::to_string(targets.size());
    targets[id] = Utf8(path);
    auto item = Object();
    item->SetString("id", id);
    item->SetString("name", name);
    item->SetString("detail", detail);
    item->SetBool("folder", folder);
    item->SetBool("file", is_file);
    list->SetDictionary(list->GetSize(), item);
  }
  bool file = false;
  std::optional<size_t> count;

  std::string Link(const fs::path& path, bool target_is_file = false) {
    auto token = std::string(kRoot) + std::to_string(links.size());
    links.emplace(token, Target{Utf8(path), target_is_file});
    return token;
  }

  void Add(const std::string& name, const std::string& data) {
    resources->SetBinary(name, CefBinaryValue::Create(data.data(), data.size()));
  }
};

std::string Size(uintmax_t size) {
  constexpr const char* units[] = {" B", " KB", " MB", " GB", " TB"};
  size_t i = 0;
  while (size >= 1024 && i < 4) { size /= 1024; ++i; }
  return std::to_string(size) + units[i];
}

std::string Directory(const fs::path& path, Listing& listing, bool show_hidden) {
  struct Item { fs::path path; std::string name, size; bool directory, file, hidden; };
  std::vector<Item> items;
  std::error_code error;
  bool hidden_only = false;
  fs::directory_iterator it(path, error);
  for (; !error && it != fs::directory_iterator(); it.increment(error)) {
    const auto& entry = *it;
    const auto name = Utf8(entry.path().filename());
    bool hidden = name.starts_with('.');
#ifdef _WIN32
    auto flags = GetFileAttributesW(entry.path().c_str());
    hidden = hidden || (flags != INVALID_FILE_ATTRIBUTES && (flags & FILE_ATTRIBUTE_HIDDEN) != 0);
#endif
    if (hidden && !show_hidden) { hidden_only = true; continue; }
    std::error_code ec;
    const bool directory = entry.is_directory(ec);
    const bool file = !directory && entry.is_regular_file(ec);
    std::string size = "—";
    if (file) {
      const auto bytes = entry.file_size(ec);
      if (!ec) size = Size(bytes);
    }
    items.push_back({entry.path(), name, size, directory, file, hidden});
  }
  if (error) return "<p>フォルダを読み取れません。アクセス権を確認してください。</p>";
  listing.count = items.size();
  if (items.empty()) return hidden_only ? "<p>隠しファイルのみです。</p>" : "<p>このフォルダは空です。</p>";
  std::sort(items.begin(), items.end(), [](const Item& a, const Item& b) {
    return a.directory != b.directory ? a.directory : a.name < b.name;
  });
  std::string html = "<div class='row heading'><span>名前</span><span>種類</span><span>サイズ</span></div>";
  for (const auto& item : items) {
    listing.Entry(listing.items, item.path, item.name, item.directory, item.size, item.file);
    html += "<a class='row";
    if (item.hidden) html += " hidden";
    if (item.directory) html += " folder";
    html += "' href='" + listing.Link(item.path, item.file) + "'><bdi>" + Escape(item.name) + "</bdi><span>";
    html += item.directory ? "フォルダ" : "ファイル";
    html += "</span><span>" + item.size + "</span></a>";
  }
  return html;
}

std::string Preview(const fs::path& path, Listing& listing) {
  std::error_code error;
  const auto size = fs::file_size(path, error);
  std::ifstream input(path, std::ios::binary);
  if (error || !input) return "<p>ファイルを読み取れません。アクセス権を確認してください。</p>";
  listing.file = true;
  listing.desktop->SetString("preview", size ? "プレビューできません。右クリックでファイルの操作を選べます。" : "空のファイルです。");
  if (!size) return "<p>空のファイルです。</p>";
  auto ext = Utf8(path.extension());
  for (auto& c : ext) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
  const bool image = ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".gif" ||
                     ext == ".webp" || ext == ".bmp" || ext == ".avif";
  const auto fallback = "<p>" + Size(size) + "　プレビューできません。右クリックして「既定のアプリで開く」を選んでください。</p>";
  if (size > (image ? 16u : 1u) * 1024 * 1024) return fallback;
  std::string data(static_cast<size_t>(size), '\0');
  if (!input.read(data.data(), static_cast<std::streamsize>(size))) return fallback;
  if (image) {
    listing.desktop->SetString("raster", CefBase64Encode(data.data(), data.size()));
    listing.Add("image" + ext, data);
    return "<img src='image" + ext + "' alt='画像のプレビュー'>";
  }
  if (data.find('\0') != std::string::npos || CefString(data).ToString() != data) return fallback;
  listing.desktop->SetString("preview", data);
  return "<pre>" + Escape(data) + "</pre>";
}

std::string Footer(const fs::path& path, Listing& listing) {
  std::string html = "<footer><nav aria-label='現在の場所'><div>";
  auto current = path.root_path();
  auto crumb = [&](const fs::path& part) {
    const bool file = listing.file && current == path;
    listing.Entry(listing.crumbs, current, Utf8(part), !file, {}, file);
    const auto label = Escape(Utf8(part));
    if (current == path) html += "<strong aria-current='page'>" + label + "</strong>";
    else html += "<a href='" + listing.Link(current) + "'>" + label + "</a>";
  };
  crumb(current);
  for (const auto& part : path.relative_path()) {
    current /= part;
    html += "<span aria-hidden='true'>›</span>";
    crumb(part);
  }
  html += "</div></nav>";
  if (listing.count) html += "<small>" + std::to_string(*listing.count) + " 項目</small>";
  return html + "</footer>";
}

Listing Read(const fs::path& path, bool show_hidden) {
  Listing listing;
  std::string html = R"(<!doctype html><html lang=ja><meta charset=utf-8>
<meta name=color-scheme content="light dark"><style>
body{font:15px system-ui,sans-serif;margin:0;color:CanvasText;height:100vh;display:flex;flex-direction:column}
main{flex:1;min-height:0;overflow:auto}
footer{display:flex;align-items:center;gap:16px;padding:0 16px;border-top:1px solid color-mix(in srgb,CanvasText 15%,transparent)}
nav{flex:1;min-width:0;overflow-x:auto;direction:rtl;scrollbar-width:thin}
nav div{display:inline-flex;direction:ltr;align-items:center;min-width:100%;gap:9px;min-height:40px;font-size:14px}
nav span{opacity:.5}
nav a,small{color:light-dark(#535c70,#bdc5d6);white-space:nowrap}
nav a:hover{text-decoration:underline}
strong{white-space:nowrap}
a{color:light-dark(#304fbc,#acc0ff);text-decoration:none;white-space:nowrap}
p,.heading,.row span{color:light-dark(#545e73,#bdc5d6);font-size:14px}
p,pre{padding:0 18px}
.row{display:grid;grid-template-columns:minmax(0,1fr) 90px 85px;gap:12px;align-items:center;
  padding:10px 18px;border-bottom:1px solid color-mix(in srgb,CanvasText 12%,transparent)}
.row span:last-child{text-align:right;font-variant-numeric:tabular-nums}
.heading{position:sticky;top:0;z-index:1;background:color-mix(in srgb,CanvasText 5%,Canvas)}
bdi{white-space:pre-wrap;overflow-wrap:anywhere}
bdi:before{content:'';display:inline-block;width:11px;height:14px;border-radius:2px;
  border:1px solid currentColor;margin-right:12px;vertical-align:-2px}
.folder bdi:before{width:17px;height:12px;border:none;background:#5b9ef3;box-shadow:0 -3px #99c9ff;margin-right:8px}
.row:hover,a:focus-visible{background:color-mix(in srgb,#5b9ef3 14%,transparent)}
.hidden{opacity:.7}
pre{white-space:pre-wrap;overflow-wrap:anywhere;line-height:1.6;tab-size:4}
img{display:block;max-width:100%;max-height:calc(100vh - 48px);margin:auto}
</style><main>)";
  std::error_code error;
  const auto status = fs::status(path, error);
  if (fs::is_directory(status)) html += Directory(path, listing, show_hidden);
  else if (fs::is_regular_file(status)) html += Preview(path, listing);
  else if (error == std::errc::permission_denied) html += "<p>この項目を読み取る権限がありません。</p>";
  else if (!fs::exists(status)) html += "<p>項目が見つかりません。パスを確認してください。</p>";
  else html += "<p>通常のファイルとフォルダのみ開けます。</p>";
  html += "</main>" + Footer(path, listing);
  if (fs::is_directory(status) || listing.file) listing.links.emplace("", Target{Utf8(path), listing.file});
  listing.desktop->SetList("items", listing.items);
  listing.desktop->SetList("crumbs", listing.crumbs);
  listing.desktop->SetString("summary", listing.count ? std::to_string(*listing.count) + " 項目" :
                             listing.file ? "" : "項目を読み取れません。パスとアクセス権を確認してください。");
  listing.Add("index.html", html);
  return listing;
}
// Only native context-menu commands may open external applications. An
// ordinary link can request an in-tab visit only, even for an executable.
enum FileCommand { kVisit = MENU_ID_USER_FIRST, kLaunch, kReveal, kCopyPath };

class FileMenu final : public CefContextMenuHandler {
 public:
  using Action = std::function<void(int, const std::string&)>;
  FileMenu(Links links, Action action) : links_(std::move(links)), action_(std::move(action)) {}

  void Visit(const std::string& url) {
    auto it = links_.find(url);
    if (!url.empty() && it != links_.end()) action_(kVisit, it->second.path);
  }

  void OnBeforeContextMenu(Ref<CefBrowser>, Ref<CefFrame>, Ref<CefContextMenuParams> params,
                           Ref<CefMenuModel> model) override {
    model->Clear();
    if (!params->GetSelectionText().empty()) model->AddItem(MENU_ID_COPY, "コピー");
    const auto link = params->GetLinkUrl().ToString();
    const auto it = links_.find(link);
    if (it == links_.end()) return;
    if (model->GetCount()) model->AddSeparator();
    if (!link.empty()) model->AddItem(kVisit, "開く");
    if (it->second.file) model->AddItem(kLaunch, "既定のアプリで開く");
#ifdef _WIN32
    model->AddItem(kReveal, "エクスプローラーで表示");
#else
    model->AddItem(kReveal, "ファイルマネージャーで表示");
#endif
    model->AddItem(kCopyPath, "パスをコピー");
  }

  bool OnContextMenuCommand(Ref<CefBrowser>, Ref<CefFrame>, Ref<CefContextMenuParams> params,
                            int command, EventFlags) override {
    if (command < kVisit || command > kCopyPath) return false;
    const auto link = params->GetLinkUrl().ToString();
    const auto it = links_.find(link);
    if (it != links_.end() && (command != kLaunch || it->second.file) &&
        (command != kVisit || !link.empty())) action_(command, it->second.path);
    return true;
  }

 private:
  const Links links_;
  const Action action_;
  IMPLEMENT_REFCOUNTING(FileMenu);
};

bool OpenExternal(const fs::path& path, bool reveal) {
#ifdef _WIN32
  if (reveal && path != path.root_path()) {
    auto* item = ILCreateFromPathW(path.c_str());
    if (!item) return false;
    const auto result = SHOpenFolderAndSelectItems(item, 0, nullptr, 0);
    ILFree(item);
    return SUCCEEDED(result);
  }
  auto result = ShellExecuteW(nullptr, L"open", path.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(result) > 32;
#else
  auto* uri = g_filename_to_uri(path.c_str(), nullptr, nullptr);
  if (!uri) return false;
  bool opened = false;
  if (reveal) {
    if (auto* bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr)) {
      const char* items[] = {uri, nullptr};
      auto* result = g_dbus_connection_call_sync(bus, "org.freedesktop.FileManager1",
          "/org/freedesktop/FileManager1", "org.freedesktop.FileManager1", "ShowItems",
          g_variant_new("(^ass)", items, ""), nullptr, G_DBUS_CALL_FLAGS_NONE, 3000, nullptr, nullptr);
      if (result) { g_variant_unref(result); opened = true; }
      g_object_unref(bus);
    }
    if (!opened) {
      g_free(uri);
      uri = g_filename_to_uri(path.parent_path().c_str(), nullptr, nullptr);
    }
  }
  if (!opened && uri) opened = g_app_info_launch_default_for_uri(uri, nullptr, nullptr);
  g_free(uri);
  return opened;
#endif
}
}  // namespace

void Window::VisitLocal(const std::string& input, const std::string& cache) {
  auto page = Current();
  if (closing_ || !page || input.empty()) return;
  auto& files = page->files;
  fs::path path = Native(input);
  if (path.is_relative()) {
    auto base = files.active() ? Native(page->Address()) : Home();
    if (files.file) base = base.parent_path();
    if (*path.begin() == "~") {
      base = Home();
      for (auto i = std::next(path.begin()); i != path.end(); ++i) base /= *i;
      path = base;
    } else path = base / path;
  }
  path = path.lexically_normal().make_preferred();
  if (!path.has_filename() && path != path.root_path()) path = path.parent_path();
  if (!path.is_absolute()) { Status("ローカルパスを確認してください。"); return; }
  if (!common_ && !files_context_) {
    files_context_ = StaticContext(cache, [self = Ref<Window>(this)](Ref<CefRequestContext>) {
      if (self->closing_) return;
      self->files_ready_ = true;
      // Tabs can be changed or closed while the isolated context starts.
      for (auto& [id, pending] : self->pages_) {
        if (pending->files.active()) self->ReadLocal(pending);
      }
    });
    if (!files_context_) { Status("ローカル表示を開始できませんでした。"); return; }
  }
  if (!files.active() || page->Address() != Utf8(path)) {
    files.paths.resize(files.position);
    files.paths.push_back(Utf8(path));
    if (files.paths.size() > 100) files.paths.erase(files.paths.begin());
    files.position = files.paths.size();
  }
  ShowLocal(page);
}

void Window::RemoveLocalView(Ref<Page> page) {
  ++page->files.revision;
  page->files.targets.clear();
  page->files.desktop = nullptr;
  auto view = std::exchange(page->files.view, nullptr);
  if (view && view->IsValid() && view->IsAttached()) panel_->RemoveChildView(view);
  page->files.file = false;
  page->files.parent.clear();
  page->files.title.clear();
}

void Window::ShowLocal(Ref<Page> page) {
  DismissEdit();
  Status("");
  RemoveLocalView(page);
  if (!page->files.active()) {
    Update(true);
    if (page->view && page->view->IsVisible()) page->view->RequestFocus();
    return;
  }
  const auto path = Native(page->Address());
  page->files.title = Utf8(path.has_filename() ? path.filename() : path);
  if (path != path.root_path()) page->files.parent = Utf8(path.parent_path());
  page->files.show_hidden = state_->GetBool("showHiddenFiles");
  Update(true);
  if (common_ || files_ready_) ReadLocal(page);
}

void Window::ReadLocal(Ref<Page> page) {
  const auto path = Native(page->Address());
  OnFileThread([self = Ref<Window>(this), id = page->id, revision = page->files.revision,
                path, show_hidden = page->files.show_hidden] {
    auto listing = Read(path, show_hidden);
    OnUI([self, id, revision, listing = std::move(listing)]() mutable {
      auto it = self->pages_.find(id);
      if (self->closing_ || it == self->pages_.end() || it->second->files.revision != revision) return;
      auto& files = it->second->files;
      files.file = listing.file;
      files.desktop = listing.desktop;
      files.targets = std::move(listing.targets);
      if (self->common_) { self->Update(); return; }
      Ref<FileMenu> menu = new FileMenu(std::move(listing.links),
          [self, id, revision](int command, const std::string& path) {
            OnUI([self, id, revision, command, path] {
              self->LocalAction(id, revision, command, path);
            });
          });
      files.view = StaticView(self->files_context_, kRoot, listing.resources,
                               [menu](const std::string& url) { menu->Visit(url); }, menu);
      if (!files.view) { self->Status("ローカル表示を開始できませんでした。"); return; }
      self->panel_->AddChildView(files.view);
      self->Update();
      if (id == self->selected_ && (!self->address_->HasFocus() ||
          self->address_->GetText().ToString() == it->second->Address())) {
        files.view->RequestFocus();
      }
    });
  });
}

void Window::DesktopLocalAction(Ref<Page> page, const std::string& operation, const std::string& path) {
  if (operation.empty() || operation == "visit") VisitLocal(path);
  else if (operation == "copy") LocalAction(page->id, page->files.revision, kCopyPath, path);
  else if (operation == "reveal") LocalAction(page->id, page->files.revision, kReveal, path);
  else if (operation == "launch") LocalAction(page->id, page->files.revision, kLaunch, path);
}

void Window::LocalAction(const std::string& id, uint64_t revision, int command, const std::string& path) {
  auto active = Current();
  if (closing_ || !active || id != active->id || revision != active->files.revision) return;
  if (command == kVisit) {
    VisitLocal(path);
    return;
  }
  if (command == kCopyPath) {
    // Use the native clipboard command without disturbing address-bar edits.
    auto field = CefTextfield::CreateTextfield(nullptr);
    field->SetText(path);
    field->SelectAll(false);
    field->ExecuteCommand(CEF_TFC_COPY);
    return;
  }
  if (command != kLaunch && command != kReveal) return;
  auto launch = [self = Ref<Window>(this), id, revision, path, reveal = command == kReveal] {
    if (OpenExternal(Native(path), reveal)) return;
    OnUI([self, id, revision] {
      auto current = self->Current();
      if (!self->closing_ && current && id == current->id && current->files.revision == revision)
        self->Status("外部のアプリで開けませんでした。");
    });
  };
#ifdef _WIN32
  launch();
#else
  OnFileThread(launch);
#endif
}

}  // namespace gargantua
