#pragma once
#include "window.h"
#include "favicon.h"
#include "include/cef_client.h"
#include "include/views/cef_browser_view_delegate.h"

#include <vector>

namespace gargantua {
bool WebURL(const std::string& url);

// Position zero is the original web page. Local state never enters session events.
struct LocalFiles {
  std::vector<std::string> paths;
  Dict desktop;
  std::map<std::string, std::string> targets;
  size_t position = 0;
  std::string title, parent;
  bool file = false;
  bool show_hidden = false;
  uint64_t revision = 0;
  Ref<CefBrowserView> view;
  bool active() const { return position != 0; }
  bool forward() const { return position < paths.size(); }
};

class Page final : public CefClient, public CefBrowserViewDelegate, public CefLifeSpanHandler,
                   public CefRequestHandler, public CefDisplayHandler, public CefLoadHandler,
                   public CefInputHandler, public CefPermissionHandler, public CefDownloadHandler, public CefJSDialogHandler {
 public:
  Page(Ref<Window> window, Dict binding);
  void Create(const std::string& initial, Ref<CefRequestContext> context, bool restoring, Dict preferences);
  void Load(const std::string& target);
  void Close(bool force = false);
  void Reload();
  void DisconnectPage();
  Ref<CefBrowserView> view;
  Ref<CefBrowser> browser;
  const std::string id;
  std::string url, title, deferred, favicon;
  LocalFiles files;
  const std::string& Address() const {
    if (files.active()) return files.paths[files.position - 1];
    return deferred.empty() ? url : deferred;
  }
  bool loading = false;
  bool failed = false;
  bool back = false;
  bool forward = false;

  Ref<CefInputHandler> GetInputHandler() override { return this; }
  bool OnPreKeyboardEvent(Ref<CefBrowser>, const CefKeyboardInputEvent&,
                          const CefInputEventContext&, bool*) override;
  Ref<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  bool OnBeforeUnloadDialog(Ref<CefBrowser>, const CefString&, bool, Ref<CefJSDialogCallback>) override;
  Ref<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  Ref<CefRequestHandler> GetRequestHandler() override { return this; }
  Ref<CefDisplayHandler> GetDisplayHandler() override { return this; }
  Ref<CefLoadHandler> GetLoadHandler() override { return this; }
  Ref<CefPermissionHandler> GetPermissionHandler() override { return this; }
  Ref<CefDownloadHandler> GetDownloadHandler() override { return this; }
  cef_runtime_style_t GetBrowserRuntimeStyle() override { return CEF_RUNTIME_STYLE_ALLOY; }
  void OnAfterCreated(Ref<CefBrowser> created) override;
  bool DoClose(Ref<CefBrowser> source) override;
  void OnBeforeClose(Ref<CefBrowser> source) override;
  bool OnBeforePopup(Ref<CefBrowser>, Ref<CefFrame>, int, const CefString& target,
                     const CefString&, cef_window_open_disposition_t, bool gesture, const CefPopupFeatures&,
                     CefWindowInfo&, Ref<CefClient>&, CefBrowserSettings&, Dict&, bool*) override;
  bool OnBeforeBrowse(Ref<CefBrowser>, Ref<CefFrame> frame, Ref<CefRequest> request,
                      bool gesture, bool redirect) override;
  bool OnOpenURLFromTab(Ref<CefBrowser>, Ref<CefFrame>, const CefString& target,
                        cef_window_open_disposition_t disposition, bool gesture) override;
  void OnRenderProcessTerminated(Ref<CefBrowser>, TerminationStatus, int, const CefString&) override;
  void OnAddressChange(Ref<CefBrowser>, Ref<CefFrame> frame, const CefString& address) override;
  void OnFaviconURLChange(Ref<CefBrowser>, const std::vector<CefString>& urls) override;
  void OnTitleChange(Ref<CefBrowser>, const CefString& text) override;
  void OnFullscreenModeChange(Ref<CefBrowser>, bool fullscreen) override;
  void OnLoadingStateChange(Ref<CefBrowser>, bool loading, bool can_back, bool can_forward) override;
  void OnLoadStart(Ref<CefBrowser>, Ref<CefFrame> frame, TransitionType transition) override;
  void OnLoadEnd(Ref<CefBrowser>, Ref<CefFrame> frame, int status) override;
  void OnLoadError(Ref<CefBrowser>, Ref<CefFrame> frame, ErrorCode error, const CefString& reason,
                   const CefString& url) override;
  bool OnRequestMediaAccessPermission(Ref<CefBrowser>, Ref<CefFrame> frame,
      const CefString& origin, uint32_t permissions, Ref<CefMediaAccessCallback> callback) override;
  bool OnShowPermissionPrompt(Ref<CefBrowser>, uint64_t, const CefString&, uint32_t,
                              Ref<CefPermissionPromptCallback> callback) override;
  bool CanDownload(Ref<CefBrowser>, const CefString& address, const CefString&) override;
  bool OnBeforeDownload(Ref<CefBrowser>, Ref<CefDownloadItem> item, const CefString& suggested,
                        Ref<CefBeforeDownloadCallback> callback) override;
  void OnDownloadUpdated(Ref<CefBrowser>, Ref<CefDownloadItem> item,
                         Ref<CefDownloadItemCallback> callback) override;

 private:
  struct Download {
    std::string id;
    std::string name;
    double started;
    double last = 0;
  };
  std::map<uint32_t,Download> downloads_;
  FaviconLoader icons_;
  bool images_enabled_ = true;
  Ref<Window> window_;
  Dict binding_;
  std::string navigation_, pending_url_;
  bool may_replay_ = false;
  bool pending_get_ = false;
  bool restoring_ = false;
  bool suppress_history_ = false;
  bool closing_ = false;
  bool complete_ = false;
  int sequence_ = 0;
  Dict Context();
  void Begin();
  void Publish(const std::string& state);
  void Changed();
  void Save(Ref<CefDownloadItem> item, const std::string& state);
  IMPLEMENT_REFCOUNTING(Page);
};
}  // namespace gargantua
