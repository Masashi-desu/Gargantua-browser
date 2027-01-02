#pragma once

#include "connection.h"
#include "settings_document.h"
#include "include/cef_menu_model.h"
#include "include/cef_menu_model_delegate.h"
#include "include/cef_request_context.h"
#include "include/views/cef_browser_view.h"
#include "include/views/cef_button_delegate.h"
#include "include/views/cef_label_button.h"
#include "include/views/cef_textfield.h"
#include "include/views/cef_textfield_delegate.h"
#include "include/views/cef_window.h"
#include "include/views/cef_window_delegate.h"

#include <set>
#include <vector>

namespace gargantua {
template<typename T> using Ref = CefRefPtr<T>;
class CommonUI;
class Page;
class AgentTab;
void OpenWindow(const std::shared_ptr<Connection>& connection);

class Window final : public CefWindowDelegate,
                     public CefButtonDelegate,
                     public CefTextfieldDelegate,
                     public CefMenuModelDelegate {
 public:
  explicit Window(std::shared_ptr<Connection> connection);
  ~Window() override;
  void OnWindowCreated(Ref<CefWindow> window) override;
  void OnWindowDestroyed(Ref<CefWindow> window) override;
  void OnWindowActivationChanged(Ref<CefWindow> window, bool active) override;
  bool CanClose(Ref<CefWindow> window) override;
  bool OnAccelerator(Ref<CefWindow> window, int command) override;
  bool OnKeyboardEvent(Ref<CefTextfield> field, const CefKeyboardInputEvent& event) override;
  void OnButtonPressed(Ref<CefButton> button) override;
  void ExecuteCommand(Ref<CefMenuModel> model, int command, cef_event_flags_t flags) override;
  cef_runtime_style_t GetWindowRuntimeStyle() override { return CEF_RUNTIME_STYLE_ALLOY; }
  CefSize GetMinimumSize(Ref<CefView> view) override;
  void Update(bool sync_address = false);
  void Refresh();
  void Closed(const std::string& id);
  void RemoveView(const std::string& id);
  void Status(const std::string& text);
  void OpenTab(const std::string& url = {});
  void Fullscreen(bool enabled);
  void Permission(const std::string& prompt, std::function<void(bool)> answer);
  bool Exiting() const { return closing_; }
  bool CanPrompt(const std::string& id) const;
  void ConfirmExit(std::function<void(bool)> answer);
  bool Active(const std::string& id) const;
  std::shared_ptr<Connection> connection;
 private:
  friend class CommonUI;
  friend class Page;
  void DesktopAction(Dict event);
  void PublishDesktop(bool sync_address = false);
  Dict ProfileMenu() const;
  void ActivateFallback();
  std::unique_ptr<CommonUI> common_;
  // The core owns every tab ID. Internal navigation never enters web history.
  struct SettingsItem {
    enum class Role { Action, Link, Toggle, Separator };
    std::string title;
    std::function<void()> run;
    std::string detail;
    Role role = Role::Action;
    bool active = false;
  };
  struct Management {
    std::vector<int> history;
    size_t position = 0;
    int page() const { return position ? history[position - 1] : 0; }
    std::unique_ptr<SettingsDocument> document;
    uint64_t revision = 0;
    int rendered_page = 0;
    bool adding_profile = false;
    Dict list_state;
    std::string rule_target;
    std::shared_ptr<AgentTab> providers;
    std::string source_agent;
    void Visit(int command);
  };
  std::map<std::string, Management> settings_tabs_;
  bool ShowingSettings() const { return settings_tabs_.contains(selected_); }
  Management& Settings() { return settings_tabs_.at(selected_); }
  const Management& Settings() const { return settings_tabs_.at(selected_); }
  void VisitSettings(int command);
  void OpenProviderSettings();
  void LeaveLocal(Ref<Page> page);
  void OpenSettings(int command = 0);
  bool SettingsAddress(const std::string& address);
  void SettingsStep(bool forward);
  bool ManagingProviders() const;
  void RenderManagement();
  std::vector<SettingsItem> ManagementItems(int command, bool embedded);
  void DescribeManagement(SettingsDocument& doc, int command);
  void DropSettings(const std::string& id);
  bool quitting_ = false;
  void Notify(const std::string& message);
  void Apply(Dict state);
  void Select(const std::string& id);
  void Attach(Dict tab, Dict binding);
  void ShowContent();
  friend class AgentTab;
  bool AgentSelected() const;
  void OpenAgents(bool settings = false, std::string provider = {});
  void AskProvider(const std::string& question, std::function<void(bool)> answer);
  void AskProviderValue(const std::string& field, const std::string& label, const std::string& value);
  void AskExecutable(const std::string& path);
  void DropAgent(const std::string& id);
  void AskProject();
  std::map<std::string, std::shared_ptr<AgentTab>> agent_tabs_;
  std::shared_ptr<AgentTab> CurrentAgent() const;
  std::shared_ptr<AgentTab> SourceAgent() const;
  Ref<CefRequestContext> agent_context_;
  Ref<CefPanel> composer_;
  Ref<CefTextfield> prompt_;
  Ref<CefLabelButton> send_;
  bool agent_ready_ = false;
  void VisitLocal(const std::string& path, const std::string& cache = {});
  // tab ID -> native path and isolated view cache until the session binds.
  std::map<std::string, std::pair<std::string, std::string>> pending_folders_;
  void ShowLocal(Ref<Page> page);
  void ReadLocal(Ref<Page> page);
  void DesktopLocalAction(Ref<Page> page, const std::string& operation, const std::string& path);
  void LocalAction(const std::string& id, uint64_t revision, int command, const std::string& path);
  void RemoveLocalView(Ref<Page> page);
  void SyncHome(Dict cloud);
  Ref<CefBrowserView> custom_home_;
  Ref<CefBrowser> desktop_home_;
  std::string home_slot_;
  uint64_t home_generation_ = 0;
  size_t home_children_ = 0;
  Ref<CefRequestContext> home_context_;
  Ref<CefRequestContext> files_context_;
  bool files_ready_ = false;
  std::string home_version_;
  void Action(int command);
  void FocusAddress();
  void Submit();
  void SubmitEdit();
  void DismissEdit();
  void Menu(int command);
  void ConfirmDelete();
  void CloseNext();
  void CloseTab(const std::string& id);
  void Run(const std::string& method, Dict params);
  void Ask(const std::string& prompt, const std::string& value, int action);
  Ref<CefLabelButton> Button(int command, const std::string& title,
                             const std::string& hint, int width = 0);
  Ref<Page> Current() const;
  Ref<CefWindow> window_;
  Ref<CefRequestContext> context_;
  Ref<CefPanel> strip_, bar_, panel_, home_, edit_;
  Ref<CefTextfield> address_, input_;
  Ref<CefLabelButton> up_, back_, forward_, reload_, star_, settings_, profile_, menu_button_,
      tabs_, status_, incoming_, edit_title_, confirm_;
  Ref<CefMenuModel> menu_;
  Dict state_;
  std::map<std::string, Ref<Page>> pages_;
  std::map<int, std::function<void()>> commands_;
  std::map<int, std::string> tab_indices_;
  std::set<std::string> pending_;
  std::string selected_, profile_name_;
  bool closing_ = false;
  bool forced_ = false;
  std::string provider_field_;
  std::weak_ptr<AgentTab> provider_editor_;
  int editing_ = 0;
  uint64_t prompt_generation_ = 0;
  std::function<void(bool)> permission_;
  IMPLEMENT_REFCOUNTING(Window);
};
}  // namespace gargantua
