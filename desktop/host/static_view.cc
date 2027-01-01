#include "static_view.h"
#include "include/cef_client.h"
#include "include/cef_parser.h"
#include "include/cef_request_context_handler.h"
#include "include/views/cef_browser_view_delegate.h"
#include "include/wrapper/cef_byte_read_handler.h"
#include "include/wrapper/cef_stream_resource_handler.h"

namespace gargantua {
std::string EscapeText(const std::string& text) {
  std::string out;
  for (char c : text) {
    switch (c) {
      case '<': out += "&lt;"; break;
      case '>': out += "&gt;"; break;
      case '&': out += "&amp;"; break;
      case '"': out += "&quot;"; break;
      case '\'': out += "&#39;"; break;
      default: out += c;
    }
  }
  return out;
}
namespace {
class ContextHandler final : public CefRequestContextHandler {
 public:
  explicit ContextHandler(ContextReady ready) : ready_(std::move(ready)) {}
  void OnRequestContextInitialized(Ref<CefRequestContext> context) override {
    auto ready = std::move(ready_);
    if (ready) ready(context);
  }
 private:
  ContextReady ready_;
  IMPLEMENT_REFCOUNTING(ContextHandler);
};

// Only the supplied resources are available. The caller handles explicit
// link activation and never receives a request from a subresource.
class StaticPage final : public CefClient, public CefBrowserViewDelegate,
                        public CefRequestHandler, public CefResourceRequestHandler,
                        public CefLifeSpanHandler, public CefDownloadHandler, public CefInputHandler {
 public:
  StaticPage(std::string root, Dict files, LinkHandler open, Ref<CefContextMenuHandler> menu, StaticChild events = {})
      : root_(std::move(root)), files_(files), open_(std::move(open)), menu_(menu), events_(std::move(events)) {}
  Ref<CefInputHandler> GetInputHandler() override { return events_.shortcut ? this : nullptr; }
  bool OnPreKeyboardEvent(Ref<CefBrowser>, const CefKeyboardInputEvent& event,
                          const CefInputEventContext&, bool*) override {
    return events_.shortcut && events_.shortcut(event);
  }
  void OnAfterCreated(Ref<CefBrowser> browser) override {
    if (events_.created) events_.created(browser);
  }
  Ref<CefContextMenuHandler> GetContextMenuHandler() override { return menu_; }
  Ref<CefRequestHandler> GetRequestHandler() override { return this; }
  Ref<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  Ref<CefDownloadHandler> GetDownloadHandler() override { return this; }
  cef_runtime_style_t GetBrowserRuntimeStyle() override { return CEF_RUNTIME_STYLE_ALLOY; }
  bool CanDownload(Ref<CefBrowser>, const CefString&, const CefString&) override { return false; }
  void OnBeforeClose(Ref<CefBrowser>) override {
    open_ = {};
    menu_ = nullptr;
    if (events_.closed) events_.closed();
    events_ = {};
  }
  bool OnBeforeBrowse(Ref<CefBrowser>, Ref<CefFrame> frame, Ref<CefRequest> req,
                      bool gesture, bool redirect) override {
    const auto url = req->GetURL().ToString();
    if (frame->IsMain() && url == root_ + "index.html" && req->GetMethod() == "GET" && !redirect) return false;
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
    if (!url.starts_with(root_) || req->GetMethod() != "GET") return nullptr;
    const auto path = url.substr(root_.size());
    const auto name = CefURIDecode(path.substr(0, path.find_first_of("?#")), true,
        static_cast<cef_uri_unescape_rule_t>(UU_NORMAL | UU_SPACES | UU_URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS));
    if (!files_->HasKey(name)) return nullptr;
    auto bytes = files_->GetType(name) == VTYPE_BINARY
                     ? files_->GetBinary(name) : CefBase64Decode(files_->GetString(name));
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
    if (open_) open_(target);
  }
  const std::string root_;
  const Dict files_;
  LinkHandler open_;
  Ref<CefContextMenuHandler> menu_;
  StaticChild events_;
  IMPLEMENT_REFCOUNTING(StaticPage);
};

CefBrowserSettings StaticSettings() {
  CefBrowserSettings settings;
  settings.javascript = STATE_DISABLED;
  settings.javascript_access_clipboard = STATE_DISABLED;
  settings.local_storage = STATE_DISABLED;
  return settings;
}
}  // namespace

Ref<CefRequestContext> StaticContext(const std::string& cache, ContextReady ready) {
  if (cache.empty()) return nullptr;
  CefRequestContextSettings isolated;
  CefString(&isolated.cache_path) = cache;
  return CefRequestContext::CreateContext(isolated, new ContextHandler(std::move(ready)));
}

bool OpenStaticChild(const CefWindowInfo& info, Ref<CefRequestContext> context, const std::string& root,
                     Dict files, LinkHandler open, StaticChild events) {
  Ref<StaticPage> client = new StaticPage(root, files, std::move(open), nullptr, std::move(events));
  return CefBrowserHost::CreateBrowser(info, client, root + "index.html", StaticSettings(), nullptr, context);
}

Ref<CefBrowserView> StaticView(Ref<CefRequestContext> context, const std::string& root,
                               Dict files, LinkHandler open, Ref<CefContextMenuHandler> menu) {
  Ref<StaticPage> client = new StaticPage(root, files, std::move(open), menu);
  return CefBrowserView::CreateBrowserView(client, root + "index.html", StaticSettings(), nullptr, context, client);
}

}  // namespace gargantua
