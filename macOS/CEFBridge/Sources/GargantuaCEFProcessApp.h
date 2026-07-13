#ifndef GARGANTUA_CEF_PROCESS_APP_H
#define GARGANTUA_CEF_PROCESS_APP_H

#include "include/cef_app.h"
#include "include/wrapper/cef_message_router.h"

class GargantuaCEFProcessApp final : public CefApp,
                                     public CefRenderProcessHandler {
 public:
  GargantuaCEFProcessApp();

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override;
  void OnWebKitInitialized() override;
  void OnContextCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override;
  void OnContextReleased(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefFrame> frame,
                         CefRefPtr<CefV8Context> context) override;
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override;

 private:
  CefRefPtr<CefMessageRouterRendererSide> router_;

  IMPLEMENT_REFCOUNTING(GargantuaCEFProcessApp);
  DISALLOW_COPY_AND_ASSIGN(GargantuaCEFProcessApp);
};

#endif
