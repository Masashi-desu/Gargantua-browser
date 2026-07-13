#include "GargantuaCEFProcessApp.h"

#include "include/wrapper/cef_helpers.h"

namespace {

CefMessageRouterConfig RouterConfiguration() {
  CefMessageRouterConfig configuration;
  configuration.js_query_function = "__gargantuaQuery";
  configuration.js_cancel_function = "__gargantuaQueryCancel";
  return configuration;
}

}  // namespace

GargantuaCEFProcessApp::GargantuaCEFProcessApp() = default;

CefRefPtr<CefRenderProcessHandler>
GargantuaCEFProcessApp::GetRenderProcessHandler() {
  return this;
}

void GargantuaCEFProcessApp::OnWebKitInitialized() {
  CEF_REQUIRE_RENDERER_THREAD();
  router_ = CefMessageRouterRendererSide::Create(RouterConfiguration());
}

void GargantuaCEFProcessApp::OnContextCreated(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    CefRefPtr<CefV8Context> context) {
  CEF_REQUIRE_RENDERER_THREAD();
  router_->OnContextCreated(browser, frame, context);
}

void GargantuaCEFProcessApp::OnContextReleased(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    CefRefPtr<CefV8Context> context) {
  CEF_REQUIRE_RENDERER_THREAD();
  router_->OnContextReleased(browser, frame, context);
}

bool GargantuaCEFProcessApp::OnProcessMessageReceived(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    CefProcessId source_process,
    CefRefPtr<CefProcessMessage> message) {
  CEF_REQUIRE_RENDERER_THREAD();
  return router_->OnProcessMessageReceived(browser, frame, source_process,
                                           message);
}
