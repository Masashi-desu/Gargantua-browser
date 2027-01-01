#pragma once

#include "window.h"
#include "include/cef_context_menu_handler.h"

namespace gargantua {
using ContextReady = std::function<void(Ref<CefRequestContext>)>;
Ref<CefRequestContext> StaticContext(const std::string& cache, ContextReady ready);
using LinkHandler = std::function<void(const std::string&)>;
struct StaticChild {
  std::function<void(Ref<CefBrowser>)> created;
  std::function<void()> closed;
  std::function<bool(const CefKeyboardInputEvent&)> shortcut;
};
bool OpenStaticChild(const CefWindowInfo& info, Ref<CefRequestContext> context, const std::string& root,
                     Dict files, LinkHandler open, StaticChild events);
Ref<CefBrowserView> StaticView(Ref<CefRequestContext> context, const std::string& root,
                               Dict files, LinkHandler open, Ref<CefContextMenuHandler> menu = nullptr);
std::string EscapeText(const std::string& text);
}  // namespace gargantua
