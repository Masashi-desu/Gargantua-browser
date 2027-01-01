#pragma once

#include "connection.h"
#include "include/cef_browser.h"

#include <memory>

namespace gargantua {
class Window;

// Load only in the authenticated browser process, after CefExecuteProcess.
// Tauri owns the top-level window. Each Alloy browser gets its own native
// parent so closing a tab never closes the UI's top-level window.
class CommonUI {
 public:
  static bool Load();
  static bool Enabled();
  static void Schedule(int64_t delay_ms);
  static int Run(const std::string& root);
  static void Finish(bool allow);
  static bool Confirm(const std::string& question);
  explicit CommonUI(Window* owner);
  ~CommonUI();
  bool Active(const std::string& mode = "browser") const;
  bool HandleKey(const CefKeyboardInputEvent& event) const;
  void Activate();
  void FocusAddress();
  void Address(const std::string& text, bool force);
  void Publish(Dict state);
  void Bind(const std::string& tab, CefWindowInfo& info);
  void Release(const std::string& tab);
  void Show(const std::string& tab, CefRefPtr<CefBrowser> browser);
  void Event(Dict event, uintptr_t parent);
 private:
  struct Native;
  std::unique_ptr<Native> native_;
  Window* const owner_;
};
}  // namespace gargantua
