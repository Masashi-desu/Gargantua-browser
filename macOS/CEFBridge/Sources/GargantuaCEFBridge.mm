#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

#include "GargantuaCEFBridge.h"
#include "GargantuaCEFPlatform.h"
#include "../../../desktop/host/favicon.h"

#include <algorithm>
#include <atomic>
#include <crt_externs.h>
#include <cstring>
#include <dlfcn.h>
#include <functional>
#include <map>
#include <memory>
#include <pthread/qos.h>
#include <string>
#include <unistd.h>
#include <vector>

#include "include/base/cef_callback.h"
#include "include/cef_api_hash.h"
#include "include/cef_app.h"
#include "include/cef_browser.h"
#include "include/cef_command_line.h"
#include "include/cef_display_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_request.h"
#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_closure_task.h"
#include "include/wrapper/cef_helpers.h"
#include "include/wrapper/cef_library_loader.h"
#include "include/wrapper/cef_message_router.h"
#include "include/cef_application_mac.h"

namespace {

constexpr int32_t kSuccess = 0;
constexpr int32_t kInvalidArgument = 1;
constexpr int32_t kABIMismatch = 2;
constexpr int32_t kFrameworkLoadFailed = 3;
constexpr int32_t kInitializationFailed = 4;
constexpr int32_t kSessionClosed = 5;
constexpr int32_t kInvalidCommand = 6;
constexpr int kGargantuaCEFExtensionAPIVersion = 1;
constexpr int kGargantuaCEFExtensionLoadPending = 6;
constexpr NSInteger kGargantuaCEFExtensionLoadMaxRetries = 200;
NSString* const kGargantuaCEFExtensionLoadRetryKey =
    @"_gargantuaExtensionLoadRetry";

using GargantuaCEFExtensionAPIVersionFunction = int (*)();
using GargantuaCEFSetUnpackedExtensionEnabledFunction = int (*)(
    const char*, const char*, int, char*, size_t);
using GargantuaCEFDisableAllUnpackedExtensionsFunction = int (*)(const char*, int*);

NSString* ToNSString(const CefString& value) {
  const std::string utf8 = value.ToString();
  return [NSString stringWithUTF8String:utf8.c_str()] ?: @"";
}

std::string ToString(NSString* value) {
  if (![value isKindOfClass:[NSString class]]) {
    return {};
  }
  return value.UTF8String ?: "";
}

NSDictionary* ParseJSON(const uint8_t* bytes, uint64_t length) {
  if (!bytes || length == 0 || length > 16 * 1024 * 1024) {
    return nil;
  }
  NSData* data = [NSData dataWithBytes:bytes length:static_cast<NSUInteger>(length)];
  id value = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

NSString* JSONString(id value) {
  if (!value) {
    return nil;
  }
  NSData* data = [NSJSONSerialization
      dataWithJSONObject:value
                 options:NSJSONWritingFragmentsAllowed
                   error:nil];
  return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

CefMessageRouterConfig RouterConfiguration() {
  CefMessageRouterConfig configuration;
  configuration.js_query_function = "__gargantuaQuery";
  configuration.js_cancel_function = "__gargantuaQueryCancel";
  return configuration;
}

// CefInitialize and CefShutdown run on the macOS main thread and wait
// synchronously for worker threads at Default QoS. Match those workers
// during each blocking call, then restore the caller's exact QoS.
class ScopedCEFLifecycleQoS final {
 public:
  ScopedCEFLifecycleQoS() {
    if (pthread_get_qos_class_np(
            pthread_self(), &original_class_, &original_relative_priority_) != 0) {
      return;
    }
    if (original_class_ != QOS_CLASS_USER_INTERACTIVE &&
        original_class_ != QOS_CLASS_USER_INITIATED) {
      return;
    }
    changed_ =
        pthread_set_qos_class_self_np(QOS_CLASS_DEFAULT, 0) == 0;
  }

  ~ScopedCEFLifecycleQoS() {
    if (changed_) {
      pthread_set_qos_class_self_np(
          original_class_, original_relative_priority_);
    }
  }

  ScopedCEFLifecycleQoS(const ScopedCEFLifecycleQoS&) = delete;
  ScopedCEFLifecycleQoS& operator=(const ScopedCEFLifecycleQoS&) = delete;

 private:
  qos_class_t original_class_ = QOS_CLASS_UNSPECIFIED;
  int original_relative_priority_ = 0;
  bool changed_ = false;
};

}  // namespace

@interface NSApplication (GargantuaCEFApplication) <CefAppProtocol>
- (BOOL)gargantuaCEFIsHandlingSendEvent;
- (void)gargantuaCEFSetHandlingSendEvent:(BOOL)value;
- (void)gargantuaCEFSendEvent:(NSEvent*)event;
@end

@implementation NSApplication (GargantuaCEFApplication)

static void* kHandlingSendEventKey = &kHandlingSendEventKey;

static void InstallGargantuaCEFApplicationHook(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Method original = class_getInstanceMethod(NSApplication.class, @selector(sendEvent:));
    Method replacement = class_getInstanceMethod(
        NSApplication.class, @selector(gargantuaCEFSendEvent:));
    method_exchangeImplementations(original, replacement);
  });
}

- (BOOL)isHandlingSendEvent {
  return [self gargantuaCEFIsHandlingSendEvent];
}

- (void)setHandlingSendEvent:(BOOL)value {
  [self gargantuaCEFSetHandlingSendEvent:value];
}

- (BOOL)gargantuaCEFIsHandlingSendEvent {
  return [objc_getAssociatedObject(self, kHandlingSendEventKey) boolValue];
}

- (void)gargantuaCEFSetHandlingSendEvent:(BOOL)value {
  objc_setAssociatedObject(self, kHandlingSendEventKey, @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)gargantuaCEFSendEvent:(NSEvent*)event {
  const BOOL previous = [self gargantuaCEFIsHandlingSendEvent];
  [self gargantuaCEFSetHandlingSendEvent:YES];
  [self gargantuaCEFSendEvent:event];
  [self gargantuaCEFSetHandlingSendEvent:previous];
}

@end

struct GargantuaCEFHost;
struct GargantuaCEFSession;

@interface GargantuaCEFContainerView : NSView
@property(nonatomic, assign) GargantuaCEFSession* session;
@end

class GargantuaCEFRequestContextHandler final
    : public CefRequestContextHandler {
 public:
  explicit GargantuaCEFRequestContextHandler(std::string proxy_url)
      : proxy_url_(std::move(proxy_url)) {}

  void OnRequestContextInitialized(
      CefRefPtr<CefRequestContext> request_context) override {
    CEF_REQUIRE_UI_THREAD();
    bool configured = true;
    if (!proxy_url_.empty()) {
      CefRefPtr<CefDictionaryValue> proxy = CefDictionaryValue::Create();
      proxy->SetString("mode", "fixed_servers");
      proxy->SetString("server", proxy_url_);
      proxy->SetString("bypass_list", "127.0.0.1;localhost;[::1]");
      CefRefPtr<CefValue> value = CefValue::Create();
      value->SetDictionary(proxy);
      CefString error;
      configured = request_context->SetPreference("proxy", value, error);
    }
    ready_ = true;
    configured_ = configured;
    auto callbacks = std::move(ready_callbacks_);
    for (auto& callback : callbacks) {
      auto ready_callback = std::move(callback);
      dispatch_async(dispatch_get_main_queue(), ^{
        ready_callback(configured);
      });
    }
  }

  void WhenReady(std::function<void(bool)> callback) {
    CEF_REQUIRE_UI_THREAD();
    if (ready_) {
      dispatch_async(dispatch_get_main_queue(), ^{
        callback(configured_);
      });
    } else {
      ready_callbacks_.push_back(std::move(callback));
    }
  }

 private:
  const std::string proxy_url_;
  bool ready_ = false;
  bool configured_ = false;
  std::vector<std::function<void(bool)>> ready_callbacks_;

  IMPLEMENT_REFCOUNTING(GargantuaCEFRequestContextHandler);
  DISALLOW_COPY_AND_ASSIGN(GargantuaCEFRequestContextHandler);
};

struct GargantuaCEFRequestContextState {
  CefRefPtr<CefRequestContext> context;
  CefRefPtr<GargantuaCEFRequestContextHandler> handler;
};

class GargantuaCEFBrowserApp final : public CefApp,
                                     public CefBrowserProcessHandler {
 public:
  GargantuaCEFBrowserApp(GargantuaCEFHost* host, std::string helper_directory)
      : host_(host), helper_directory_(std::move(helper_directory)) {}

  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  void OnBeforeCommandLineProcessing(
      const CefString&,
      CefRefPtr<CefCommandLine> command_line) override {
    // Chrome runtime otherwise owns the login UI and does not forward HTTP/proxy
    // authentication challenges to CefRequestHandler::GetAuthCredentials.
    command_line->AppendSwitch("disable-chrome-login-prompt");
    // The isolated conformance host has no stable Keychain identity. Keep its
    // test-only OSCrypt fallback out of the shipping Gargantua process.
    if (command_line->HasSwitch("gargantua-cef-conformance") &&
        [NSBundle.mainBundle.executablePath.lastPathComponent
            isEqualToString:@"Gargantua CEF Conformance"]) {
      command_line->AppendSwitch("use-mock-keychain");
    }
  }

  void OnBeforeChildProcessLaunch(
      CefRefPtr<CefCommandLine> command_line) override {
    // Setting browser_subprocess_path pins every process to the generic
    // helper. Only the signed Renderer helper has the JIT entitlement.
    const auto type = command_line->GetSwitchValue("type").ToString();
    if (type == "renderer" || type == "gpu-process") {
      const std::string name = type == "renderer" ? "Gargantua Helper (Renderer)"
                                                  : "Gargantua Helper (GPU)";
      command_line->SetProgram(helper_directory_ + "/" + name +
                               ".app/Contents/MacOS/" + name);
    }
    // The network service owns proxy authentication. CEF does not propagate
    // arbitrary browser switches to utility subprocesses, so forward this
    // switch explicitly or the 407 challenge never reaches GetAuthCredentials.
    command_line->AppendSwitch("disable-chrome-login-prompt");
  }

  void OnContextInitialized() override;
  void OnScheduleMessagePumpWork(int64_t delay_ms) override;

 private:
  GargantuaCEFHost* host_;
  const std::string helper_directory_;

  IMPLEMENT_REFCOUNTING(GargantuaCEFBrowserApp);
  DISALLOW_COPY_AND_ASSIGN(GargantuaCEFBrowserApp);
};

struct GargantuaCEFHost {
  GargantuaCEFEventCallback callback = nullptr;
  void* callback_context = nullptr;
  std::string framework_path;
  std::string subprocess_path;
  std::string root_cache_path;
  std::string locale;
  std::string log_file;
  CefRefPtr<GargantuaCEFBrowserApp> app;
  std::vector<GargantuaCEFSession*> sessions;
  std::map<std::string, GargantuaCEFRequestContextState> persistent_contexts;
  std::shared_ptr<std::atomic<bool>> active =
      std::make_shared<std::atomic<bool>>(true);
  __strong NSTimer* message_pump_timer = nil;
  bool message_pump_active = false;
  bool message_pump_reentrancy_detected = false;
  bool context_ready = false;
  bool initialized = false;
  bool library_loaded = false;
  void* extension_api_handle = nullptr;
  GargantuaCEFSetUnpackedExtensionEnabledFunction
      set_unpacked_extension_enabled = nullptr;
  GargantuaCEFDisableAllUnpackedExtensionsFunction
      disable_all_unpacked_extensions = nullptr;

  void Emit(const std::string& session_id, NSDictionary* payload) const {
    if (!active->load() || !callback || !payload) {
      return;
    }
    NSData* data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!data) {
      return;
    }
    callback(session_id.c_str(), static_cast<const uint8_t*>(data.bytes), data.length,
             callback_context);
  }

  void ContextInitialized();
  void ResolveExtensionAPI(const std::string& framework_binary) {
    extension_api_handle = dlopen(
        framework_binary.c_str(),
        RTLD_LAZY | RTLD_LOCAL | RTLD_FIRST | RTLD_NOLOAD);
    if (!extension_api_handle) {
      return;
    }
    auto version = reinterpret_cast<GargantuaCEFExtensionAPIVersionFunction>(
        dlsym(extension_api_handle, "gargantua_cef_extension_api_version"));
    auto set_enabled =
        reinterpret_cast<GargantuaCEFSetUnpackedExtensionEnabledFunction>(
            dlsym(extension_api_handle,
                  "gargantua_cef_set_unpacked_extension_enabled"));
    auto disable_all =
        reinterpret_cast<GargantuaCEFDisableAllUnpackedExtensionsFunction>(
            dlsym(extension_api_handle,
                  "gargantua_cef_disable_all_unpacked_extensions"));
    if (!version || version() != kGargantuaCEFExtensionAPIVersion ||
        !set_enabled || !disable_all) {
      dlclose(extension_api_handle);
      extension_api_handle = nullptr;
      return;
    }
    set_unpacked_extension_enabled = set_enabled;
    disable_all_unpacked_extensions = disable_all;
  }

  int SetUnpackedExtensionEnabled(const std::string& cache_path,
                                  const std::string& extension_root,
                                  bool enabled,
                                  std::string* extension_id) const {
    if (!set_unpacked_extension_enabled || cache_path.empty() ||
        extension_root.empty() || !extension_id) {
      return kInvalidCommand;
    }
    char identifier[33] = {};
    const int result = set_unpacked_extension_enabled(
        cache_path.c_str(), extension_root.c_str(), enabled ? 1 : 0,
        identifier, sizeof(identifier));
    if (result == 0) {
      *extension_id = identifier;
    }
    return result;
  }

  int DisableAllUnpackedExtensions(const std::string& cache_path,
                                    int* disabled_count) const {
    if (!disable_all_unpacked_extensions || cache_path.empty() ||
        !disabled_count) {
      return kInvalidCommand;
    }
    return disable_all_unpacked_extensions(cache_path.c_str(), disabled_count);
  }
  void CancelMessagePumpTimer() {
    [message_pump_timer invalidate];
    message_pump_timer = nil;
  }
  void DoMessagePumpWork() {
    if (message_pump_active) {
      message_pump_reentrancy_detected = true;
      return;
    }
    message_pump_reentrancy_detected = false;
    message_pump_active = true;
    CefDoMessageLoopWork();
    message_pump_active = false;
    if (message_pump_reentrancy_detected) {
      ScheduleMessagePump(0);
    } else if (!message_pump_timer) {
      // Match CEF's reference external pump and never leave the embedder idle
      // for more than one 30 fps interval.
      ScheduleMessagePump(1000 / 30);
    }
  }
  void HandleMessagePumpSchedule(int64_t delay_ms) {
    constexpr int64_t kMaximumDelayMilliseconds = 1000 / 30;
    const int64_t bounded_delay =
        std::max<int64_t>(0, std::min(delay_ms, kMaximumDelayMilliseconds));
    if (bounded_delay == kMaximumDelayMilliseconds && message_pump_timer) {
      return;
    }
    CancelMessagePumpTimer();
    if (bounded_delay == 0) {
      DoMessagePumpWork();
      return;
    }

    auto active_flag = active;
    GargantuaCEFHost* host = this;
    message_pump_timer = [NSTimer
        timerWithTimeInterval:static_cast<double>(bounded_delay) / 1000.0
                       repeats:NO
                         block:^(NSTimer*) {
                           if (!active_flag->load()) {
                             return;
                           }
                           host->message_pump_timer = nil;
                           host->DoMessagePumpWork();
                         }];
    NSRunLoop* run_loop = NSRunLoop.mainRunLoop;
    [run_loop addTimer:message_pump_timer forMode:NSRunLoopCommonModes];
    [run_loop addTimer:message_pump_timer forMode:NSEventTrackingRunLoopMode];
  }
  void StartMessagePump() {
    ScheduleMessagePump(0);
  }
  void ScheduleMessagePump(int64_t delay_ms) {
    auto active_flag = active;
    GargantuaCEFHost* host = this;
    dispatch_async(dispatch_get_main_queue(), ^{
          if (active_flag->load()) {
            host->HandleMessagePumpSchedule(delay_ms);
          }
        });
  }

  GargantuaCEFRequestContextState OpenPrivateContext(
      const GargantuaCEFSessionConfiguration& configuration);

  GargantuaCEFRequestContextState RequestContext(
      const GargantuaCEFSessionConfiguration& configuration) {
    if (configuration.ephemeral) return OpenPrivateContext(configuration);
    const std::string proxy_url = configuration.proxy_url ?: "";
    CefRefPtr<GargantuaCEFRequestContextHandler> handler(
        new GargantuaCEFRequestContextHandler(proxy_url));
    const std::string cache_path(configuration.cache_path);
    auto found = persistent_contexts.find(cache_path);
    if (found != persistent_contexts.end()) {
      return found->second;
    }
    CefRequestContextSettings settings;
    CefString(&settings.cache_path) = cache_path;
    GargantuaCEFRequestContextState state{
        CefRequestContext::CreateContext(settings, handler), handler};
    persistent_contexts.emplace(cache_path, state);
    return state;
  }
};

struct GargantuaCEFSession final
    : public CefClient,
      public CefLifeSpanHandler,
      public CefLoadHandler,
      public CefDisplayHandler,
      public CefRequestHandler,
      public CefMessageRouterBrowserSide::Handler {
  GargantuaCEFHost* host;
  std::string session_id;
  std::string profile_id;
  std::string cache_path;
  std::string dashboard_transport_prefix;
  std::string proxy_url;
  std::string proxy_credential;
  std::string current_title;
  gargantua::FaviconLoader icons;
  bool enables_developer_tools;
  bool java_script_enabled;
  bool images_enabled;
  bool local_storage_enabled;
  bool extensions_enabled;
  bool creation_requested = false;
  bool request_context_ready = false;
  bool blank_document_loaded = false;
  bool pending_commands_flushed = false;
  bool closed = false;
  bool closing = false;
  GargantuaCEFContainerView* container;
  CefRefPtr<CefBrowser> browser;
  CefRefPtr<GargantuaCEFPlatform> platform;
  CefRefPtr<CefRequestContext> request_context;
  CefRefPtr<GargantuaCEFRequestContextHandler> request_context_handler;
  CefRefPtr<CefMessageRouterBrowserSide> router;
  __strong NSMutableArray<NSDictionary*>* pending_commands;
  std::map<std::string, CefRefPtr<CefMessageRouterBrowserSide::Callback>> dashboard_callbacks;

  GargantuaCEFSession(GargantuaCEFHost* host_value,
                      const GargantuaCEFSessionConfiguration& configuration,
                      GargantuaCEFRequestContextState context_state)
      : host(host_value),
        session_id(configuration.session_id ?: ""),
        profile_id(configuration.profile_id ?: ""),
        cache_path(configuration.cache_path ?: ""),
        dashboard_transport_prefix(configuration.dashboard_transport_prefix ?: ""),
        proxy_url(configuration.proxy_url ?: ""),
        proxy_credential(configuration.proxy_credential ?: ""),
        enables_developer_tools(configuration.enables_developer_tools != 0),
        java_script_enabled(configuration.java_script_enabled != 0),
        images_enabled(configuration.images_enabled != 0),
        local_storage_enabled(configuration.local_storage_enabled != 0),
        extensions_enabled(configuration.extensions_enabled != 0),
        container([[GargantuaCEFContainerView alloc]
            initWithFrame:NSMakeRect(0, 0, 1280, 800)]),
        request_context(context_state.context),
        request_context_handler(context_state.handler),
        router(CefMessageRouterBrowserSide::Create(RouterConfiguration())),
        pending_commands([[NSMutableArray alloc] init]) {
    if (dashboard_transport_prefix.empty()) {
      platform = new GargantuaCEFPlatform(!configuration.ephemeral,
          [this](NSDictionary* event) { host->Emit(session_id, event); });
    }
    container.session = this;
    container.wantsLayer = YES;
    router->AddHandler(this, false);
  }

  void InitializeRequestContext() {
    if (!request_context_handler) {
      request_context_ready = true;
      MaybeCreateBrowser();
      return;
    }
    CefRefPtr<GargantuaCEFSession> keep_alive(this);
    request_context_handler->WhenReady([keep_alive](bool configured) {
      if (keep_alive->closed || keep_alive->closing) return;
      if (!configured) {
        keep_alive->host->Emit(
            keep_alive->session_id,
            @{ @"type" : @"processTerminated",
               @"errorCode" : @(-1),
               @"message" : @"Chromium のネットワーク設定を適用できませんでした。" });
        return;
      }
      keep_alive->request_context_ready = true;
      keep_alive->MaybeCreateBrowser();
    });
  }

  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return platform; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return platform; }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser_value,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    return router->OnProcessMessageReceived(browser_value, frame, source_process,
                                            message);
  }

  void MaybeCreateBrowser() {
    if (!creation_requested && !closed && pending_commands.count > 0 &&
        host->context_ready && request_context_ready) {
      CreateBrowser();
    }
  }

  void CreateBrowser() {
    CEF_REQUIRE_UI_THREAD();
    if (creation_requested || closed) {
      return;
    }
    creation_requested = true;
    CefWindowInfo window_info;
    const NSRect bounds = container.bounds;
    window_info.SetAsChild(
        CAST_NSVIEW_TO_CEF_WINDOW_HANDLE(container),
        CefRect(0, 0, std::max(1, static_cast<int>(bounds.size.width)),
                std::max(1, static_cast<int>(bounds.size.height))));
    window_info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    CefBrowserSettings browser_settings;
    browser_settings.javascript = java_script_enabled ? STATE_ENABLED : STATE_DISABLED;
    browser_settings.image_loading = images_enabled ? STATE_ENABLED : STATE_DISABLED;
    browser_settings.local_storage =
        local_storage_enabled ? STATE_ENABLED : STATE_DISABLED;
    if (!CefBrowserHost::CreateBrowser(window_info, this, "about:blank",
                                       browser_settings, nullptr, request_context)) {
      creation_requested = false;
      host->Emit(session_id, @{ @"type" : @"processTerminated",
                                @"message" : @"Chromium のタブを作成できませんでした。" });
    }
  }

  void MaybeFlushPendingCommands() {
    CEF_REQUIRE_UI_THREAD();
    if (!browser || closing || !blank_document_loaded || pending_commands_flushed) {
      return;
    }
    pending_commands_flushed = true;
    NSArray<NSDictionary*>* commands = [pending_commands copy];
    [pending_commands removeAllObjects];
    for (NSDictionary* command in commands) {
      HandleCommand(command);
    }
    host->ScheduleMessagePump(0);
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser_value) override {
    CEF_REQUIRE_UI_THREAD();
    if (browser || closed || browser_value->IsPopup()) return;
    browser = browser_value;
    if (closing) {
      browser->GetHost()->CloseBrowser(true);
      return;
    }
    NSView* browser_view = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(
        browser->GetHost()->GetWindowHandle());
    browser_view.frame = container.bounds;
    browser_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    if (container.window) {
      browser->GetHost()->SetFocus(true);
    }
    host->Emit(session_id,
               @{ @"type" : @"ready",
                  @"extensionsEnabled" : @(extensions_enabled) });
    host->ScheduleMessagePump(0);
  }

  bool DoClose(CefRefPtr<CefBrowser> browser_value) override {
    CEF_REQUIRE_UI_THREAD();
    NSView* browser_view = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(
        browser_value->GetHost()->GetWindowHandle());
    if (!browser || !browser->IsSame(browser_value) ||
        ![browser_view isDescendantOf:container]) {
      // Popups such as DevTools own their top-level window and retain CEF's
      // standard close behavior.
      return false;
    }

    // This browser is a child of Gargantua's application-owned NSWindow. The
    // default Alloy close path sends performClose: to the top-level parent on
    // macOS, which would close the whole browser window when only this engine
    // session is being replaced. Tear down CEF's internal child view instead;
    // its deallocation completes WindowDestroyed() and the asynchronous close.
    // A synchronous application shutdown still services CEF's UI queue.
    CefPostTask(TID_UI, base::BindOnce([](NSView* child) {
      [child removeFromSuperview];
    }, browser_view));
    return true;
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser>,
                     CefRefPtr<CefFrame>,
                     int,
                     const CefString& target_url,
                     const CefString&,
                     WindowOpenDisposition,
                     bool user_gesture,
                     const CefPopupFeatures&,
                     CefWindowInfo&,
                     CefRefPtr<CefClient>&,
                     CefBrowserSettings&,
                     CefRefPtr<CefDictionaryValue>&,
                     bool*) override {
    if (!user_gesture || closing || closed) return true;
    host->Emit(session_id,
               @{ @"type" : @"popupRequested", @"url" : ToNSString(target_url) });
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser_value) override {
    CEF_REQUIRE_UI_THREAD();
    router->OnBeforeClose(browser_value);
    if (!browser || !browser->IsSame(browser_value)) return;
    icons.Reset();
    if (platform) platform->Close();
    router->RemoveHandler(this);
    dashboard_callbacks.clear();
    browser = nullptr;
    closed = true;
    container.session = nullptr;
    auto& sessions = host->sessions;
    sessions.erase(std::remove(sessions.begin(), sessions.end(), this), sessions.end());
    host->Emit(session_id, @{ @"type" : @"closed" });
  }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser_value,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request,
                      bool user_gesture,
                      bool is_redirect) override {
    CEF_REQUIRE_UI_THREAD();
    const std::string url = request->GetURL().ToString();
    if (frame->IsMain() && !dashboard_transport_prefix.empty() &&
        !url.starts_with(dashboard_transport_prefix) && url != "about:blank") {
      return true;
    }
    router->OnBeforeBrowse(browser_value, frame);
    if (frame->IsMain() && url != "about:blank") {
      if (platform) platform->InvalidateDocument();
      host->Emit(session_id,
                 @{ @"type" : @"navigationStarted",
                    @"url" : ToNSString(request->GetURL()),
                    @"userGesture" : @(user_gesture),
                    @"isRedirect" : @(is_redirect),
                    @"safeGET" : @(request->GetMethod() == "GET" && !request->GetPostData()) });
    }
    return false;
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser_value,
                                 TerminationStatus,
                                 int error_code,
                                 const CefString& error_string) override {
    if (platform) platform->InvalidateDocument();
    icons.Reset();
    router->OnRenderProcessTerminated(browser_value);
    host->Emit(session_id,
               @{ @"type" : @"processTerminated",
                  @"errorCode" : @(error_code),
                  @"message" : ToNSString(error_string) });
  }

  bool GetAuthCredentials(CefRefPtr<CefBrowser>,
                          const CefString&,
                          bool is_proxy,
                          const CefString&,
                          int,
                          const CefString&,
                          const CefString&,
                          CefRefPtr<CefAuthCallback> callback) override {
    CEF_REQUIRE_IO_THREAD();
    if (!is_proxy || proxy_url.empty() || proxy_credential.empty()) {
      return false;
    }
    callback->Continue("gargantua", proxy_credential);
    return true;
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser>,
                            bool is_loading,
                            bool can_go_back,
                            bool can_go_forward) override {
    host->Emit(session_id,
               @{ @"type" : @"loadingState",
                  @"isLoading" : @(is_loading),
                  @"canGoBack" : @(can_go_back),
                  @"canGoForward" : @(can_go_forward) });
  }

  void OnLoadStart(CefRefPtr<CefBrowser>,
                   CefRefPtr<CefFrame> frame,
                   TransitionType) override {
    if (!frame->IsMain() || frame->GetURL() == "about:blank") {
      return;
    }
    if (dashboard_transport_prefix.empty() && images_enabled) {
      icons.Begin(frame->GetURL(), [this](const std::string& png) {
        if (!closing && !closed) {
          host->Emit(session_id, @{ @"type" : @"faviconChanged", @"favicon" : ToNSString(png) });
        }
      });
    }
    host->Emit(session_id,
               @{ @"type" : @"navigationCommitted", @"url" : ToNSString(frame->GetURL()) });
    if (!dashboard_transport_prefix.empty() &&
        frame->GetURL().ToString().starts_with(dashboard_transport_prefix)) {
      const char* bootstrap = R"JS(
        (() => {
          const call = (method, arguments = {}) => new Promise((resolve, reject) => {
            globalThis.__gargantuaQuery({
              request: JSON.stringify({type: 'dashboardCall', id: crypto.randomUUID(), method, arguments}),
              onSuccess: response => {
                try {
                  const envelope = JSON.parse(response);
                  if (envelope.ok) resolve(envelope.value);
                  else reject(new Error(envelope.error || 'Dashboard request failed'));
                } catch (error) { reject(error); }
              },
              onFailure: (_code, message) => reject(new Error(message))
            });
          });
          Object.defineProperty(globalThis, 'gargantua', {
            configurable: false,
            enumerable: true,
            writable: false,
            value: Object.freeze({call})
          });
        })();
      )JS";
      frame->ExecuteJavaScript(bootstrap, frame->GetURL(), 0);
    }
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> source,
                 CefRefPtr<CefFrame> frame,
                 int http_status_code) override {
    if (!frame->IsMain()) {
      return;
    }
    if (frame->GetURL() == "about:blank") {
      blank_document_loaded = true;
      CefRefPtr<GargantuaCEFSession> keep_alive(this);
      dispatch_async(dispatch_get_main_queue(), ^{
        keep_alive->MaybeFlushPendingCommands();
      });
      return;
    }
    icons.Finish(source);
    NSString* title = [NSString stringWithUTF8String:current_title.c_str()] ?: @"";
    host->Emit(session_id,
               @{ @"type" : @"navigationFinished",
                  @"url" : ToNSString(frame->GetURL()),
                  @"httpStatus" : @(http_status_code),
                  @"title" : title });
  }

  void OnLoadError(CefRefPtr<CefBrowser>,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode error_code,
                   const CefString& error_text,
                   const CefString& failed_url) override {
    if (!frame->IsMain() || error_code == ERR_ABORTED) {
      return;
    }
    icons.Reset();
    host->Emit(session_id,
               @{ @"type" : @"navigationFailed",
                  @"url" : ToNSString(failed_url),
                  @"errorCode" : @(error_code),
                  @"message" : ToNSString(error_text) });
  }

  void OnAddressChange(CefRefPtr<CefBrowser>,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (frame->IsMain() && url != "about:blank") {
      host->Emit(session_id,
                 @{ @"type" : @"addressChanged", @"url" : ToNSString(url) });
    }
  }

  void OnFaviconURLChange(CefRefPtr<CefBrowser> source, const std::vector<CefString>& urls) override {
    if (!closing && !closed) icons.Update(source, urls);
  }

  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override {
    current_title = title.ToString();
    host->Emit(session_id,
               @{ @"type" : @"titleChanged", @"title" : ToNSString(title) });
  }

  void OnLoadingProgressChange(CefRefPtr<CefBrowser>, double progress) override {
    host->Emit(session_id,
               @{ @"type" : @"progressChanged", @"progress" : @(progress) });
  }

  bool OnQuery(CefRefPtr<CefBrowser>,
               CefRefPtr<CefFrame> frame,
               int64_t query_id,
               const CefString& request,
               bool,
               CefRefPtr<CefMessageRouterBrowserSide::Callback> callback) override {
    NSData* data = [ToNSString(request) dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary* payload = data
        ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
        : nil;
    if (![payload isKindOfClass:[NSDictionary class]]) {
      return false;
    }
    NSString* type = payload[@"type"];
    if ([type isEqualToString:@"evaluationResponse"]) {
      NSString* request_id = payload[@"requestId"];
      if ([request_id isKindOfClass:[NSString class]]) {
        host->Emit(session_id,
                   @{ @"type" : @"response",
                      @"requestId" : request_id,
                      @"success" : payload[@"success"] ?: @NO,
                      @"value" : payload[@"value"] ?: [NSNull null],
                      @"error" : payload[@"error"] ?: [NSNull null] });
      }
      callback->Success("ok");
      return true;
    }
    if (![type isEqualToString:@"dashboardCall"] || dashboard_transport_prefix.empty() ||
        !frame->IsMain() ||
        !frame->GetURL().ToString().starts_with(dashboard_transport_prefix)) {
      return false;
    }
    NSString* call_id = payload[@"id"];
    NSString* method = payload[@"method"];
    id arguments = payload[@"arguments"];
    if (![call_id isKindOfClass:[NSString class]] ||
        ![method isKindOfClass:[NSString class]] ||
        !arguments) {
      callback->Failure(kInvalidArgument, "Invalid dashboard request");
      return true;
    }
    dashboard_callbacks[ToString(call_id)] = callback;
    host->Emit(session_id,
               @{ @"type" : @"dashboardCall",
                  @"callId" : call_id,
                  @"method" : method,
                  @"arguments" : arguments });
    return true;
  }

  void OnQueryCanceled(CefRefPtr<CefBrowser>,
                       CefRefPtr<CefFrame>,
                       int64_t) override {}

  void HandleCommand(NSDictionary* command) {
    if (closed || closing) {
      return;
    }
    if (!browser || !pending_commands_flushed) {
      [pending_commands addObject:command];
      MaybeCreateBrowser();
      return;
    }
    if (platform && platform->Handle(command)) return;
    NSString* name = command[@"command"];
    if ([name isEqualToString:@"initialize"]) {
      host->ScheduleMessagePump(0);
    } else if ([name isEqualToString:@"navigate"]) {
      NSString* url = command[@"url"];
      if (![url isKindOfClass:[NSString class]]) {
        return;
      }
      browser->GetMainFrame()->LoadURL(ToString(url));
      host->ScheduleMessagePump(0);
    } else if ([name isEqualToString:@"reload"]) {
      browser->Reload();
    } else if ([name isEqualToString:@"stop"]) {
      browser->StopLoad();
    } else if ([name isEqualToString:@"back"]) {
      if (browser->CanGoBack()) browser->GoBack();
    } else if ([name isEqualToString:@"forward"]) {
      if (browser->CanGoForward()) browser->GoForward();
    } else if ([name isEqualToString:@"refreshLauncherStylesheet"]) {
      // The launcher's CSP excludes eval. The native host accepts no
      // source or URL for this operation, just as with dashboard bootstrap.
      auto frame = browser->GetMainFrame();
      if (dashboard_transport_prefix.empty() || !frame || !frame->IsValid() ||
          !frame->GetURL().ToString().starts_with(dashboard_transport_prefix)) return;
      frame->ExecuteJavaScript(R"JS(
        (() => {
          const sheet = document.querySelector('link[rel="stylesheet"][href^="dashboard.css"]');
          if (sheet) sheet.href = 'dashboard.css?appearance=' + performance.now();
        })()
      )JS", frame->GetURL(), 0);
    } else if ([name isEqualToString:@"evaluate"]) {
      NSString* source = command[@"source"];
      NSString* request_id = command[@"requestId"];
      if (![source isKindOfClass:[NSString class]] ||
          ![request_id isKindOfClass:[NSString class]]) {
        return;
      }
      NSString* encoded_source = JSONString(source);
      NSString* encoded_id = JSONString(request_id);
      const std::string script = std::string(R"JS(
        (() => {
          const requestId = )JS") + ToString(encoded_id) + R"JS(;
          Promise.resolve().then(() => (0, eval)()JS" + ToString(encoded_source) + R"JS()).then(
            value => globalThis.__gargantuaQuery({request: JSON.stringify({type:'evaluationResponse', requestId, success:true, value: value === undefined ? null : value}), onSuccess:()=>{}, onFailure:()=>{}}),
            error => globalThis.__gargantuaQuery({request: JSON.stringify({type:'evaluationResponse', requestId, success:false, error:String(error)}), onSuccess:()=>{}, onFailure:()=>{}})
          );
        })();
      )JS";
      browser->GetMainFrame()->ExecuteJavaScript(script,
                                                  browser->GetMainFrame()->GetURL(), 0);
    } else if ([name isEqualToString:@"disableAllUnpackedExtensions"]) {
      NSString* request_id = command[@"requestId"];
      if (![request_id isKindOfClass:[NSString class]]) {
        return;
      }
      int disabled_count = 0;
      const int result = cache_path.empty()
          ? kInvalidCommand
          : host->DisableAllUnpackedExtensions(cache_path, &disabled_count);
      host->Emit(
          session_id,
          @{ @"type" : @"extensionResetResponse",
             @"requestId" : request_id,
             @"success" : @(result == 0),
             @"disabledCount" : @(disabled_count),
             @"error" : result == 0
                 ? [NSNull null]
                 : [NSString stringWithFormat:
                     @"Chrome extension reset failed (status %d)", result] });
    } else if ([name isEqualToString:@"setUnpackedExtensionEnabled"]) {
      NSString* request_id = command[@"requestId"];
      NSString* extension_root = command[@"extensionRoot"];
      NSNumber* enabled = command[@"enabled"];
      if (![request_id isKindOfClass:[NSString class]] ||
          ![extension_root isKindOfClass:[NSString class]] ||
          ![enabled isKindOfClass:[NSNumber class]]) {
        return;
      }
      std::string extension_id;
      const bool requested_enabled = enabled.boolValue;
      const int result = (!requested_enabled || extensions_enabled) &&
              !cache_path.empty()
          ? host->SetUnpackedExtensionEnabled(
                cache_path, ToString(extension_root), requested_enabled,
                &extension_id)
          : kInvalidCommand;
      if (requested_enabled && extensions_enabled && !cache_path.empty() &&
          result == kGargantuaCEFExtensionLoadPending) {
        NSNumber* retry_value = command[kGargantuaCEFExtensionLoadRetryKey];
        const NSInteger retry_count =
            [retry_value isKindOfClass:[NSNumber class]]
                ? retry_value.integerValue
                : 0;
        if (retry_count < kGargantuaCEFExtensionLoadMaxRetries) {
          NSMutableDictionary* retry_command = [command mutableCopy];
          retry_command[kGargantuaCEFExtensionLoadRetryKey] =
              @(retry_count + 1);
          CefRefPtr<GargantuaCEFSession> keep_alive(this);
          dispatch_after(
              dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
              dispatch_get_main_queue(), ^{
                if (!keep_alive->closed && !keep_alive->closing) {
                  keep_alive->HandleCommand(retry_command);
                }
              });
          return;
        }
      }
      host->Emit(
          session_id,
          @{ @"type" : @"extensionStateResponse",
             @"requestId" : request_id,
             @"success" : @(result == 0),
             @"extensionId" : result == 0
                 ? [NSString stringWithUTF8String:extension_id.c_str()]
                 : [NSNull null],
             @"error" : result == 0
                 ? [NSNull null]
                 : [NSString stringWithFormat:
                     @"Chrome extension operation failed (status %d)", result] });
    } else if ([name isEqualToString:@"dashboardResponse"]) {
      NSString* call_id = command[@"callId"];
      auto found = dashboard_callbacks.find(ToString(call_id));
      if (found == dashboard_callbacks.end()) {
        return;
      }
      NSString* response = JSONString(
          @{ @"ok" : command[@"success"] ?: @NO,
             @"value" : command[@"value"] ?: [NSNull null],
             @"error" : command[@"error"] ?: [NSNull null] });
      found->second->Success(ToString(response));
      dashboard_callbacks.erase(found);
    } else if ([name isEqualToString:@"showDevTools"] && enables_developer_tools) {
      CefWindowInfo window_info;
      CefBrowserSettings settings;
      browser->GetHost()->ShowDevTools(window_info, this, settings, CefPoint());
    }
  }

  void Close() {
    if (closing || closed) {
      return;
    }
    closing = true;
    icons.Reset();
    if (platform) platform->Close();
    [pending_commands removeAllObjects];
    dashboard_callbacks.clear();
    if (browser) {
      browser->GetHost()->CloseDevTools();
      browser->GetHost()->CloseBrowser(true);
    } else if (!creation_requested) {
      closed = true;
      container.session = nullptr;
      auto& sessions = host->sessions;
      sessions.erase(std::remove(sessions.begin(), sessions.end(), this), sessions.end());
      host->Emit(session_id, @{ @"type" : @"closed" });
    }
  }

  IMPLEMENT_REFCOUNTING(GargantuaCEFSession);
  DISALLOW_COPY_AND_ASSIGN(GargantuaCEFSession);
};

GargantuaCEFRequestContextState GargantuaCEFHost::OpenPrivateContext(
    const GargantuaCEFSessionConfiguration& configuration) {
  // Share site data only while the same private profile has a live tab. A
  // dashboard is a distinct trust boundary even within its owning profile.
  std::string proxy_url = configuration.proxy_url ?: "";
  if (!configuration.dashboard_transport_prefix ||
      !configuration.dashboard_transport_prefix[0]) {
    for (auto* session : sessions) {
      if (!session->closing && !session->closed &&
          session->profile_id == configuration.profile_id &&
          session->dashboard_transport_prefix.empty() &&
          session->cache_path.empty() && session->proxy_url == proxy_url) {
        return {session->request_context, session->request_context_handler};
      }
    }
  }
  CefRefPtr<GargantuaCEFRequestContextHandler> handler(
      new GargantuaCEFRequestContextHandler(std::move(proxy_url)));
  CefRequestContextSettings settings;
  return {CefRequestContext::CreateContext(settings, handler), handler};
}

@implementation GargantuaCEFContainerView

- (BOOL)acceptsFirstResponder {
  return YES;
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  if (_session && _session->browser) {
    NSView* browserView = CAST_CEF_WINDOW_HANDLE_TO_NSVIEW(
        _session->browser->GetHost()->GetWindowHandle());
    browserView.frame = self.bounds;
  }
}

- (void)viewDidMoveToWindow {
  [super viewDidMoveToWindow];
  if (_session && _session->browser && self.window) {
    _session->browser->GetHost()->SetFocus(true);
  }
}

@end

void GargantuaCEFBrowserApp::OnContextInitialized() {
  CEF_REQUIRE_UI_THREAD();
  if (host_) {
    host_->ContextInitialized();
  }
}

void GargantuaCEFBrowserApp::OnScheduleMessagePumpWork(int64_t delay_ms) {
  if (host_) {
    host_->ScheduleMessagePump(delay_ms);
  }
}

void GargantuaCEFHost::ContextInitialized() {
  CEF_REQUIRE_UI_THREAD();
  context_ready = true;
  const auto pending = sessions;
  for (auto* session : pending) {
    session->MaybeCreateBrowser();
  }
}

extern "C" {

uint32_t gargantua_cef_abi_version(void) {
  return GARGANTUA_CEF_ABI_VERSION;
}

const char* gargantua_cef_chromium_version(void) {
  return MAKE_STRING(CHROME_VERSION_MAJOR) "." MAKE_STRING(CHROME_VERSION_MINOR)
      "." MAKE_STRING(CHROME_VERSION_BUILD) "." MAKE_STRING(CHROME_VERSION_PATCH);
}

int32_t gargantua_cef_create_host(
    const GargantuaCEFHostConfiguration* configuration,
    GargantuaCEFEventCallback callback,
    void* context,
    GargantuaCEFHost** out_host) {
  if (!configuration || !callback || !out_host ||
      configuration->size < sizeof(GargantuaCEFHostConfiguration)) {
    return kInvalidArgument;
  }
  if (configuration->abi_version != GARGANTUA_CEF_ABI_VERSION) {
    return kABIMismatch;
  }
  ScopedCEFLifecycleQoS initialization_qos;
  auto host = std::make_unique<GargantuaCEFHost>();
  host->callback = callback;
  host->callback_context = context;
  host->framework_path = configuration->framework_path ?: "";
  host->subprocess_path = configuration->subprocess_path ?: "";
  host->root_cache_path = configuration->root_cache_path ?: "";
  host->locale = configuration->locale ?: "ja";
  host->log_file = configuration->log_file ?: "";
  if (host->framework_path.empty() || host->subprocess_path.empty() ||
      host->root_cache_path.empty()) {
    return kInvalidArgument;
  }
  const std::string framework_binary =
      host->framework_path + "/Chromium Embedded Framework";
  if (!cef_load_library(framework_binary.c_str())) {
    return kFrameworkLoadFailed;
  }
  // Check the ABI and exact revision before opening any data directory or
  // resolving distribution-specific extension entry points.
  const char* api_hash = cef_api_hash(CEF_API_VERSION, 0);
  const char* commit = cef_api_hash(CEF_API_VERSION, 2);
  if (!api_hash || !commit || std::strcmp(api_hash, CEF_API_HASH_PLATFORM) ||
      std::strcmp(commit, CEF_COMMIT_HASH)) {
    cef_unload_library();
    return kABIMismatch;
  }
  host->library_loaded = true;
  host->ResolveExtensionAPI(framework_binary);

  CefMainArgs main_args(*_NSGetArgc(), *_NSGetArgv());
  CefSettings settings;
  settings.external_message_pump = true;
  settings.no_sandbox = false;
  settings.log_severity = host->log_file.empty() ? LOGSEVERITY_DISABLE : LOGSEVERITY_WARNING;
  CefString(&settings.framework_dir_path) = host->framework_path;
  CefString(&settings.browser_subprocess_path) = host->subprocess_path;
  CefString(&settings.root_cache_path) = host->root_cache_path;
  CefString(&settings.locale) = host->locale;
  if (!host->log_file.empty()) {
    CefString(&settings.log_file) = host->log_file;
  }
  host->app = new GargantuaCEFBrowserApp(
      host.get(), host->framework_path.substr(0, host->framework_path.rfind('/')));
  InstallGargantuaCEFApplicationHook();
  if (!CefInitialize(main_args, settings, host->app.get(), nullptr)) {
    host->set_unpacked_extension_enabled = nullptr;
    host->disable_all_unpacked_extensions = nullptr;
    if (host->extension_api_handle) {
      dlclose(host->extension_api_handle);
      host->extension_api_handle = nullptr;
    }
    cef_unload_library();
    return kInitializationFailed;
  }
  host->initialized = true;
  host->StartMessagePump();
  *out_host = host.release();
  (*out_host)->DoMessagePumpWork();
  return kSuccess;
}

int32_t gargantua_cef_create_session(
    GargantuaCEFHost* host,
    const GargantuaCEFSessionConfiguration* configuration,
    GargantuaCEFSession** out_session) {
  if (!host || !configuration || !out_session || !host->initialized ||
      configuration->size < sizeof(GargantuaCEFSessionConfiguration) ||
      !configuration->session_id || !*configuration->session_id ||
      !configuration->profile_id || !*configuration->profile_id ||
      (configuration->ephemeral
           ? configuration->cache_path && *configuration->cache_path
           : !configuration->cache_path || !*configuration->cache_path)) {
    return kInvalidArgument;
  }
  CefRefPtr<GargantuaCEFSession> session(
      new GargantuaCEFSession(host, *configuration, host->RequestContext(*configuration)));
  session->AddRef();
  host->sessions.push_back(session.get());
  session->InitializeRequestContext();
  *out_session = session.get();
  return kSuccess;
}

void* gargantua_cef_native_view(GargantuaCEFSession* session) {
  if (!session || session->closed || session->closing) {
    return nullptr;
  }
  return (__bridge void*)session->container;
}

int32_t gargantua_cef_send_json(GargantuaCEFSession* session,
                                const uint8_t* json,
                                uint64_t length) {
  if (!session || session->closed || session->closing) {
    return kSessionClosed;
  }
  NSDictionary* command = ParseJSON(json, length);
  if (!command || ![command[@"command"] isKindOfClass:[NSString class]]) {
    return kInvalidCommand;
  }
  session->HandleCommand(command);
  return kSuccess;
}

void gargantua_cef_close_session(GargantuaCEFSession* session) {
  if (!session) {
    return;
  }
  session->Close();
  session->Release();
}

void gargantua_cef_shutdown_host(GargantuaCEFHost* host) {
  if (!host) {
    return;
  }
  const auto sessions = host->sessions;
  for (auto* session : sessions) {
    session->Close();
  }
  for (int iteration = 0; iteration < 2000 && !host->sessions.empty(); ++iteration) {
    CefDoMessageLoopWork();
    usleep(1000);
  }
  host->active->store(false);
  [host->message_pump_timer invalidate];
  host->message_pump_timer = nil;
  host->app = nullptr;
  host->persistent_contexts.clear();
  if (host->initialized) {
    ScopedCEFLifecycleQoS shutdown_qos;
    CefShutdown();
  }
  host->set_unpacked_extension_enabled = nullptr;
  host->disable_all_unpacked_extensions = nullptr;
  if (host->extension_api_handle) {
    dlclose(host->extension_api_handle);
    host->extension_api_handle = nullptr;
  }
  if (host->library_loaded) {
    cef_unload_library();
  }
  delete host;
}

}  // extern "C"
