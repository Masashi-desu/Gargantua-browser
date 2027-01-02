#include "browser.h"
#include "common_ui.h"
#include "include/cef_parser.h"

#include <algorithm>

namespace gargantua {
namespace {
// A disconnect, stale result or failed request drops this object on the UI
// thread. CEF must always receive exactly one final answer.
struct Capture {
  explicit Capture(Ref<CefMediaAccessCallback> reply) : callback(reply) {}
  ~Capture() { if (callback) callback->Cancel(); }
  void Allow(uint32_t requested) {
    if (callback) std::exchange(callback, nullptr)->Continue(requested);
  }
  Ref<CefMediaAccessCallback> callback;
};

std::string Origin(const std::string& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return {};
  return CefString(&parts.origin).ToString();
}

std::string Title(const CefString& text) {
  if (text.length() <= 1024) return text.ToString();
  auto title = text.ToString16();
  title.resize(1024);
  if (title.back() >= 0xd800 && title.back() <= 0xdbff) title.pop_back();
  return CefString(title).ToString();
}
}  // namespace

bool WebURL(const std::string& url) {
  if (url.size() > 8192 || !(url.starts_with("https://") || url.starts_with("http://")) ||
      url.find_first_of("\\\n\r\t") != std::string::npos) return false;
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  return parts.host.length && !parts.username.length && !parts.password.length;
}

Page::Page(Ref<Window> window, Dict binding)
    : id(Text(binding, "tabId")), window_(window), binding_(binding) {}

void Page::Create(const std::string& initial, Ref<CefRequestContext> context, bool restoring, Dict preferences) {
  CefBrowserSettings settings;
  auto option = [&](const char* field) {
    return preferences && preferences->GetType(field) == VTYPE_BOOL && !preferences->GetBool(field)
               ? STATE_DISABLED : STATE_DEFAULT;
  };
  settings.javascript = option("javaScriptEnabled");
  settings.image_loading = option("imagesEnabled");
  images_enabled_ = settings.image_loading != STATE_DISABLED;
  settings.local_storage = option("localStorageEnabled");
  settings.javascript_access_clipboard = STATE_DISABLED;
  settings.javascript_dom_paste = STATE_DISABLED;
  pending_get_ = WebURL(initial);
  restoring_ = restoring && pending_get_;
  pending_url_ = pending_get_ ? initial : std::string();
  if (window_->common_) {
    if (pending_get_) url = initial;
    CefWindowInfo info;
    window_->common_->Bind(id, info);
    if (!CefBrowserHost::CreateBrowser(info, this, pending_get_ ? initial : "about:blank",
                                       settings, nullptr, context)) {
      window_->common_->Release(id);
      window_->Status("Chromium を開始できませんでした。");
      OnUI([self = Ref<Page>(this)] {
        if (self->window_) self->window_->Closed(self->id);
      });
    }
    return;
  }
  view = CefBrowserView::CreateBrowserView(this, pending_get_ ? initial : "about:blank",
                                          settings, nullptr, context, this);
}

bool Page::OnPreKeyboardEvent(Ref<CefBrowser> source, const CefKeyboardInputEvent& event,
                              const CefInputEventContext&, bool*) {
  if (!window_ || !window_->common_ || !window_->Active(id)) return false;
  if ((event.type == CEF_KEY_EVENT_RAWKEYDOWN || event.type == CEF_KEY_EVENT_KEYDOWN) &&
      event.windows_key_code == 0x1B &&
      source->GetHost()->IsFullscreen()) {
    source->GetHost()->ExitFullscreen(true);
    return true;
  }
  return window_->common_->HandleKey(event);
}

void Page::Load(const std::string& target) {
  if (closing_ || !WebURL(target)) return;
  deferred.clear();
  restoring_ = false;
  pending_url_ = target;
  pending_get_ = true;
  failed = false;
  loading = true;
  if (browser) browser->GetMainFrame()->LoadURL(target);
  Changed();
}

void Page::Reload() {
  if (!browser || closing_) return;
  if (loading) browser->StopLoad();
  else if (failed && may_replay_) Load(url);
  else browser->Reload();
}

bool Page::OnBeforeUnloadDialog(Ref<CefBrowser>, const CefString&, bool,
                                Ref<CefJSDialogCallback> callback) {
  if (!window_ || !window_->Exiting()) return false;
  window_->ConfirmExit([callback](bool yes) { callback->Continue(yes, CefString()); });
  return true;
}

void Page::Close(bool force) {
  if (closing_) return;
  if (browser) browser->GetHost()->CloseBrowser(force);
  else closing_ = true;
}

void Page::DisconnectPage() {
  icons_.Reset();
  window_ = nullptr;
  view = nullptr;
  browser = nullptr;
  binding_ = nullptr;
}

void Page::OnAfterCreated(Ref<CefBrowser> created) {
  browser = created;
  if (closing_) { browser->GetHost()->CloseBrowser(true); return; }
  Changed();
}

bool Page::DoClose(Ref<CefBrowser>) {
#ifdef __linux__
  // Alloy's X11 child must finish its own close before GTK destroys its
  // parent. Closing the parent first loses OnBeforeClose.
  if (window_ && window_->common_) {
    closing_ = true;
    return false;
  }
#endif
  // A BrowserView is a tab. CEF's default windowed action sends a close
  // request to the top-level window, including when just one tab was closed.
  closing_ = true;
  if (window_) {
    OnUI([self = Ref<Page>(this)] {
      if (self->window_) self->window_->RemoveView(self->id);
    });
  }
  return true;
}

void Page::OnBeforeClose(Ref<CefBrowser> source) {
  closing_ = true;
  if (window_) window_->Closed(id);
  DisconnectPage();
}

void Page::Changed() {
  if (!window_ || closing_) return;
  if (window_->Active(id)) window_->Update();
  // A background navigation can clear the old icon without ever receiving
  // another image. Refresh the tab list without taking over the toolbar.
  else window_->PublishDesktop();
}

bool Page::OnBeforePopup(Ref<CefBrowser>, Ref<CefFrame>, int, const CefString& target,
    const CefString&, cef_window_open_disposition_t, bool gesture, const CefPopupFeatures&,
    CefWindowInfo&, Ref<CefClient>&, CefBrowserSettings&, Dict&, bool*) {
  if (gesture && window_ && window_->Active(id) && WebURL(target.ToString())) {
    window_->OpenTab(target.ToString());
  }
  return true;
}
bool Page::OnOpenURLFromTab(Ref<CefBrowser>, Ref<CefFrame>, const CefString& target,
                            cef_window_open_disposition_t, bool gesture) {
  if (gesture && window_ && window_->Active(id) && WebURL(target.ToString())) {
    window_->OpenTab(target.ToString());
  }
  return true;
}
bool Page::OnBeforeBrowse(Ref<CefBrowser>, Ref<CefFrame> frame, Ref<CefRequest> request,
                          bool, bool redirect) {
  if (closing_) return true;
  const std::string target = request->GetURL().ToString();
  if (!frame->IsMain()) return target.starts_with("file:") || target.starts_with("chrome:");
  if (target == "about:blank" && url.empty()) return false;
  if (!WebURL(target)) return true;
  // Never reconstruct a request that contained a body, even after a redirect.
  const bool get = request->GetMethod() == "GET" && !request->GetPostData();
  pending_get_ = get && (!redirect || pending_get_);
  pending_url_ = target;
  return false;
}

Dict Page::Context() {
  auto event = binding_->Copy(false);
  event->SetString("navigationId", navigation_);
  event->SetInt("eventSequence", ++sequence_);
  return event;
}

void Page::Begin() {
  if (!window_ || closing_) return;
  navigation_ = NewId();
  // Apply the restore policy to this document, including late title changes.
  suppress_history_ = std::exchange(restoring_, false);
  complete_ = false;
  failed = false;
  window_->connection->Call("session.begin", Context());
}

void Page::Publish(const std::string& state) {
  if (!window_ || closing_ || navigation_.empty() || !WebURL(url)) return;
  auto event = Context();
  event->SetString("url", url);
  event->SetString("title", title.empty() ? url : title);
  event->SetString("loadingState", state);
  if (suppress_history_) event->SetString("historyPolicy", "suppress");
  event->SetString("replaySafety", may_replay_ ? "safeGET" : "requiresUserConfirmation");
  window_->connection->Call("session.event", event);
}

void Page::OnLoadStart(Ref<CefBrowser> source, Ref<CefFrame> frame, TransitionType transition) {
  if (!frame->IsMain() || !WebURL(frame->GetURL().ToString())) return;
  if (!files.active() && (transition & TT_SOURCE_MASK) != TT_RELOAD) files.paths.clear();
  Begin();
  url = frame->GetURL().ToString();
  title.clear();
  favicon.clear();
  if (images_enabled_) {
    icons_.Begin(frame->GetURL(), [this](const std::string& png) {
      if (!window_ || closing_ || favicon == png) return;
      favicon = png;
      window_->PublishDesktop();
    });
  }
  loading = true;
  auto entry = source->GetHost()->GetVisibleNavigationEntry();
  const bool post = entry && entry->IsValid() && entry->HasPostData();
  const auto kind = transition & TT_SOURCE_MASK;
  may_replay_ = !post && kind != TT_FORM_SUBMIT && pending_get_ && pending_url_ == url;
  deferred.clear();
  pending_get_ = false;
  pending_url_.clear();
  Publish("interactive");
  Changed();
}
void Page::OnAddressChange(Ref<CefBrowser>, Ref<CefFrame> frame, const CefString& address) {
  if (!frame->IsMain() || !WebURL(address.ToString())) return;
  const bool same_document = !loading && complete_ && url != address.ToString();
  url = address.ToString();
  if (same_document) {
    if (!files.active()) files.paths.clear();
    Begin();
    complete_ = true;
    Publish("complete");
  }
  Changed();
}
void Page::OnLoadingStateChange(Ref<CefBrowser>, bool busy, bool can_back, bool can_forward) {
  loading = busy;
  back = can_back;
  forward = can_forward;
  Changed();
}
void Page::OnFaviconURLChange(Ref<CefBrowser> source, const std::vector<CefString>& urls) {
  if (!closing_ && window_) icons_.Update(source, urls);
}
void Page::OnTitleChange(Ref<CefBrowser>, const CefString& text) {
  const auto updated = Title(text);
  if (updated == title || url.empty()) return;
  title = updated;
  if (complete_ && !failed && !loading) Publish("complete");
  Changed();
}
void Page::OnLoadEnd(Ref<CefBrowser> source, Ref<CefFrame> frame, int) {
  if (!frame->IsMain() || failed || !WebURL(frame->GetURL().ToString())) return;
  icons_.Finish(source);
  url = frame->GetURL().ToString();
  if (browser) {
    auto entry = browser->GetHost()->GetVisibleNavigationEntry();
    if (entry && entry->IsValid() && entry->HasPostData()) may_replay_ = false;
  }
  complete_ = true;
  Publish("complete");
  Changed();
}
void Page::OnLoadError(Ref<CefBrowser>, Ref<CefFrame> frame, ErrorCode error,
                       const CefString&, const CefString& address) {
  if (!frame->IsMain() || error == ERR_ABORTED || !WebURL(address.ToString())) return;
  if (address.ToString() != url || navigation_.empty()) {
    Begin();
    may_replay_ = pending_get_ && pending_url_ == address.ToString();
  }
  url = address.ToString();
  icons_.Reset();
  favicon.clear();
  failed = true;
  loading = false;
  title = "ページを開けませんでした";
  Publish("failed");
  Changed();
  if (window_ && window_->Active(id)) window_->Status(title + "  (" + std::to_string(error) + ")");
}
void Page::OnRenderProcessTerminated(Ref<CefBrowser>, TerminationStatus, int, const CefString&) {
  if (closing_ || !window_) return;
  icons_.Reset();
  favicon.clear();
  failed = true;
  loading = false;
  Publish("crashed");
  if (window_->Active(id)) window_->Status("ページの処理が終了しました。再読み込みできます。");
  Changed();
}
void Page::OnFullscreenModeChange(Ref<CefBrowser> source, bool full) {
  if (!window_) return;
  if (window_->common_) {
    // A hidden tab must never take over the shared window.
    if (full && !window_->CanPrompt(id)) source->GetHost()->ExitFullscreen(false);
    else if (window_->Active(id)) window_->PublishDesktop();
  } else if (window_->Active(id)) window_->Fullscreen(full);
}

bool Page::OnRequestMediaAccessPermission(Ref<CefBrowser>, Ref<CefFrame> frame,
    const CefString& origin, uint32_t requested, Ref<CefMediaAccessCallback> callback) {
  constexpr uint32_t allowed = CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE |
                               CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE;
  const auto sender = Origin(origin.ToString());
  if (!window_ || !window_->CanPrompt(id) || !requested || (requested & ~allowed) ||
      !frame->IsMain() || !sender.starts_with("https://") || sender != Origin(url) ||
      loading || failed || navigation_.empty()) {
    callback->Cancel();
    return true;
  }
  std::string devices = requested == allowed ? "カメラとマイク" :
      (requested & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE ? "マイク" : "カメラ");
  const auto answer = std::make_shared<Capture>(callback);
  const auto live = [self = Ref<Page>(this), sender, current = navigation_] {
    return self->window_ && self->window_->CanPrompt(self->id) && !self->loading &&
           !self->failed && !self->closing_ && current == self->navigation_ &&
           sender == Origin(self->url);
  };
  auto request = Context();
  request->SetString("origin", sender);
  auto scopes = CefListValue::Create();
  if (requested & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE)
    scopes->SetString(scopes->GetSize(), "media.microphone");
  if (requested & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE)
    scopes->SetString(scopes->GetSize(), "media.camera");
  request->SetList("scopes", scopes);
  auto link = window_->connection;
  auto consume = [link, live, answer, request, requested](Dict issued) {
    auto grant = Text(issued, "grantRef");
    if (grant.empty() || !live()) return;
    auto p = request->Copy(false);
    p->SetString("grantRef", grant);
    link->Call("session.media.consume", p, [live, answer, requested](Dict decision) {
      if (decision->GetBool("allowed") && live()) answer->Allow(requested);
    });
  };
  auto prompt = sender + " で" + devices + "を使用しますか？";
  link->Call("session.media.request", request->Copy(false),
      [self = Ref<Page>(this), live, request, prompt, link, consume](Dict result) {
        auto id = Text(result, "promptId");
        if (!live() || id.empty()) return;
        self->window_->Permission(prompt, [live, id, link, consume, request](bool approved) {
          if (!live()) return;
          auto p = request->Copy(false);
          p->SetString("promptId", id);
          p->SetBool("approved", approved);
          link->Call("session.media.resolve", p, consume);
        });
      });
  return true;
}
bool Page::OnShowPermissionPrompt(Ref<CefBrowser>, uint64_t, const CefString&, uint32_t,
                                  Ref<CefPermissionPromptCallback> callback) {
  callback->Continue(CEF_PERMISSION_RESULT_DENY);
  return true;
}

bool Page::CanDownload(Ref<CefBrowser>, const CefString& address, const CefString&) {
  return window_ && window_->CanPrompt(id) && !window_->connection->ephemeral && WebURL(address.ToString());
}

bool Page::OnBeforeDownload(Ref<CefBrowser> source, Ref<CefDownloadItem> item,
                            const CefString& suggested, Ref<CefBeforeDownloadCallback> callback) {
  if (!item->IsValid() || !CanDownload(source, item->GetURL(), "")) return false;
  std::string name = Title(suggested);
  if (name.empty() || name.find_first_of("\\/:") != std::string::npos) name = "download";
  downloads_[item->GetId()] = Download{NewId(), name, UnixMillis()};
  // The browser process shows the OS save dialog. The filesystem path never
  // becomes part of a history record or a renderer message.
  callback->Continue(CefString(), true);
  return true;
}

void Page::Save(Ref<CefDownloadItem> item, const std::string& state) {
  if (!window_) return;
  auto it = downloads_.find(item->GetId());
  if (it == downloads_.end()) return;
  auto& record = it->second;
  const double now = UnixMillis();
  if (state == "downloading" && now < record.last + 1000) return;
  record.last = now;
  auto data = Object();
  data->SetString("id", record.id);
  data->SetString("tabID", id);
  data->SetString("sourceURL", item->GetURL());
  data->SetString("suggestedFilename", record.name);
  data->SetDouble("createdAt", record.started);
  data->SetDouble("updatedAt", now);
  data->SetDouble("receivedBytes", static_cast<double>(std::max<int64_t>(0, item->GetReceivedBytes())));
  data->SetString("state", state);
  auto params = Object();
  params->SetDictionary("value", data);
  window_->connection->Call("download.save", params);
  if (state == "completed" || state == "failed" || state == "cancelled") {
    downloads_.erase(it);
    window_->Refresh();
  }
}
void Page::OnDownloadUpdated(Ref<CefBrowser>, Ref<CefDownloadItem> item,
                             Ref<CefDownloadItemCallback> callback) {
  if (!item->IsValid()) return;
  if (!window_ || window_->connection->ephemeral || closing_) {
    if (item->IsInProgress()) callback->Cancel();
    return;
  }
  const char* state = item->IsComplete() ? "completed" : item->IsCanceled() ? "cancelled" :
      item->IsInterrupted() ? "failed" : item->IsPaused() ? "paused" : "downloading";
  Save(item, state);
}
}  // namespace gargantua
