#pragma once

#include "window.h"
#include "include/cef_context_menu_handler.h"

namespace gargantua {
using ContextReady = std::function<void(Ref<CefRequestContext>)>;
Ref<CefRequestContext> StaticContext(const std::string& cache, ContextReady ready);
using LinkHandler = std::function<void(const std::string&)>;
Ref<CefBrowserView> StaticView(Ref<CefRequestContext> context, const std::string& root,
                               Dict files, LinkHandler open, Ref<CefContextMenuHandler> menu = nullptr);
}  // namespace gargantua
