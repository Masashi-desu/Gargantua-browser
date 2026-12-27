#include "window.h"
#include "browser.h"
#include "include/cef_parser.h"
#include "include/cef_request_context_handler.h"
#include "include/wrapper/cef_byte_read_handler.h"
#include "include/wrapper/cef_stream_resource_handler.h"

namespace gargantua {
namespace {
constexpr auto kRoot = "https://home.gargantua.invalid/";
constexpr auto kEntry = "https://home.gargantua.invalid/index.html";

// An independent, temporary profile under the supervisor's control.
// No script, site session, download, bridge or
// network fallback. Only an actual link activation can open a browser tab.
class HomeContext final : public CefRequestContextHandler {
 public:
  explicit HomeContext(std::function<void(Ref<CefRequestContext>)> ready) : ready_(std::move(ready)) {}
  void OnRequestContextInitialized(Ref<CefRequestContext> context) override {
    auto ready = std::move(ready_);
    if (ready) ready(context);
  }
 private:
  std::function<void(Ref<CefRequestContext>)> ready_;
  IMPLEMENT_REFCOUNTING(HomeContext);
};

class LocalHome final : public CefClient, public CefBrowserViewDelegate,
                        public CefRequestHandler, public CefResourceRequestHandler,
                        public CefLifeSpanHandler, public CefDownloadHandler {
 public:
  LocalHome(Ref<Window> window, Dict files) : window_(window), files_(files) {}
  Ref<CefRequestHandler> GetRequestHandler() override { return this; }
  Ref<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  Ref<CefDownloadHandler> GetDownloadHandler() override { return this; }
  cef_runtime_style_t GetBrowserRuntimeStyle() override { return CEF_RUNTIME_STYLE_ALLOY; }
  bool CanDownload(Ref<CefBrowser>, const CefString&, const CefString&) override { return false; }
  void OnBeforeClose(Ref<CefBrowser>) override { window_ = nullptr; }
  bool OnBeforeBrowse(Ref<CefBrowser>, Ref<CefFrame> frame, Ref<CefRequest> req,
                      bool gesture, bool redirect) override {
    const auto url = req->GetURL().ToString();
    if (frame->IsMain() && url == kEntry && req->GetMethod() == "GET" && !redirect) return false;
    if (frame->IsMain() && gesture && !redirect && req->GetMethod() == "GET") Open(url);
    return true;
  }
  bool OnBeforePopup(Ref<CefBrowser>, Ref<CefFrame>, int, const CefString& target,
                     const CefString&, cef_window_open_disposition_t, bool gesture, const CefPopupFeatures&,
                     CefWindowInfo&, Ref<CefClient>&, CefBrowserSettings&, Dict&, bool*) override {
    if (gesture) Open(target.ToString());
    return true;
  }
  bool OnOpenURLFromTab(Ref<CefBrowser>, Ref<CefFrame>, const CefString& url,
                        cef_window_open_disposition_t, bool gesture) override {
    if (gesture) Open(url.ToString());
    return true;
  }
  Ref<CefResourceRequestHandler> GetResourceRequestHandler(Ref<CefBrowser>, Ref<CefFrame>,
      Ref<CefRequest>, bool, bool, const CefString&, bool& disable_default) override {
    disable_default = true;
    return this;
  }
  Ref<CefResourceHandler> GetResourceHandler(Ref<CefBrowser>, Ref<CefFrame>, Ref<CefRequest> req) override {
    const auto url = req->GetURL().ToString();
    if (!url.starts_with(kRoot) || req->GetMethod() != "GET") return nullptr;
    const auto path = url.substr(std::char_traits<char>::length(kRoot));
    const auto name = CefURIDecode(path.substr(0, path.find_first_of("?#")), true,
        static_cast<cef_uri_unescape_rule_t>(UU_NORMAL | UU_SPACES | UU_URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS));
    if (!files_->HasKey(name)) return nullptr;
    auto bytes = CefBase64Decode(files_->GetString(name));
    if (!bytes || !bytes->GetSize()) return nullptr;
    const auto filename = name.ToString();
    const auto mime = CefGetMimeType(filename.substr(filename.find_last_of('.') + 1));
    CefResponse::HeaderMap headers{
      {"Content-Security-Policy", "default-src 'none'; script-src 'none'; img-src 'self' data:; "
       "font-src 'self' data:; style-src 'self' 'unsafe-inline'; form-action 'none'; base-uri 'none'"},
      {"Cache-Control", "no-store"}, {"Referrer-Policy", "no-referrer"},
      {"X-Content-Type-Options", "nosniff"}};
    auto stream = CefStreamReader::CreateForHandler(new CefByteReadHandler(
        static_cast<const unsigned char*>(bytes->GetRawData()), bytes->GetSize(), bytes));
    return new CefStreamResourceHandler(200, "OK", mime, headers, stream);
  }
 private:
  void Open(const std::string& target) {
    if (window_ && !window_->Exiting() && WebURL(target) && !target.starts_with(kRoot)) window_->OpenTab(target);
  }
  Ref<Window> window_;
  const Dict files_;
  IMPLEMENT_REFCOUNTING(LocalHome);
};
}  // namespace

void Window::SyncHome(Dict cloud) {
  const std::string version = cloud && cloud->GetBool("approved")
      ? Text(cloud->GetDictionary("home"), "version") : "";
  if (version == home_version_) return;
  home_version_ = version;
  if (custom_home_) {
    if (custom_home_->IsValid() && custom_home_->IsAttached()) panel_->RemoveChildView(custom_home_);
    custom_home_ = nullptr;
  }
  if (version.empty()) return;
  auto request = Object();
  request->SetString("version", version);
  connection->Call("cloud.assets", request, [self = Ref<Window>(this), version](Dict data) {
    if (self->closing_ || version != self->home_version_) return;
    auto files = data->GetDictionary("files");
    if (!files || !files->HasKey("index.html")) return;
    Ref<LocalHome> client = new LocalHome(self, files->Copy(false));
    auto create = [self, version, client](Ref<CefRequestContext> context) {
      if (self->closing_ || version != self->home_version_ || self->custom_home_) return;
      CefBrowserSettings settings;
      settings.javascript = STATE_DISABLED;
      settings.javascript_access_clipboard = STATE_DISABLED;
      settings.local_storage = STATE_DISABLED;
      self->custom_home_ = CefBrowserView::CreateBrowserView(client, kEntry, settings, nullptr, context, client);
      if (!self->custom_home_) return;
      self->panel_->AddChildView(self->custom_home_);
      self->ShowContent();
    };
    if (self->home_context_) {
      create(self->home_context_);
      return;
    }
    auto cache = Text(data, "cache");
    if (cache.empty() || self->connection->ephemeral) return;
    CefRequestContextSettings isolated;
    CefString(&isolated.cache_path) = cache;
    self->home_context_ = CefRequestContext::CreateContext(isolated, new HomeContext(std::move(create)));
  });
}
}  // namespace gargantua
