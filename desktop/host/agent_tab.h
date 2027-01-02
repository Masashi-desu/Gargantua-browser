#pragma once
#include "window.h"
#include <vector>

namespace gargantua {

bool MatchesAgentSearch(std::string text, const std::string& query);

// The route ID is opaque. Only the PC's display metadata is rendered.
struct AgentModel {
  std::string id, name, service, provider_name, name_space;
  explicit AgentModel(const std::string& key, Dict model);
  bool Matches(const std::string& search) const;
};

// One conversation per profile window. The settings-only instance never
// allocates a tab, binds a conversation or creates a browser.
class AgentTab final : public std::enable_shared_from_this<AgentTab> {
 public:
  AgentTab(Window* owner, std::string tab, bool settings);
  explicit AgentTab(Window* owner);
  ~AgentTab();
  const std::string id;
  Ref<CefBrowserView> view;
  void Start();
  void Show(bool visible);
  void Reload();
  void Mode(bool settings);
  std::string Address() const;
  std::string Title() const;
  void EditPreference(const std::string& field, const std::string& value);
  void SetExecutable(const std::string& path);
  void Add(const std::string& path);
  void Submit(bool allow_stop);
  void DropView();
  void FollowURL(const std::string& url);
  Dict Desktop() const;
  void DesktopAction(Dict event);

 private:
  friend class Window;
  struct Chat {
    std::string id, title;
    bool running;
  };
  struct Project {
    std::string id, name, location;
    std::vector<Chat> sessions;
  };
  struct Link {
    std::string command, project = {}, session = {};
  };
  struct Message { std::string role, text; };
  using Done = std::function<void(AgentTab&, Dict)>;
  void Call(const std::string& name, Dict params, Done callback, int wait = 0);
  void Request(Dict action, Done callback, bool observe = false);
  void Poll(const std::string& ticket, Done callback, bool observe);
  void Watch();
  void Settings(Dict options, bool load);
  void ListProjects(bool more);
  void Choose(const std::string& project, const std::string& session);
  void Receive(Dict result, bool earlier = false);
  void Read(bool earlier = false);
  void Display();
  void Publish(const std::string& html);
  static std::string Escape(const std::string& text);
  inline static constexpr const char* providers[] = {"codex", "grok", "opencode"};
  static std::string Name(const std::string& key);
  static std::string ProviderIcon(const std::string& key);
  bool OpenCode() const { return provider_ == "opencode"; }
  static std::string SourceIcon(const std::string& service);
  static std::string ModelSource(const AgentModel& model);
  static std::string ModelHeading(const AgentModel& model, size_t count);
  static std::string ModelTitle(const AgentModel& model, bool compact = false);
  static std::string ModelSelection(const std::string& id, const AgentModel* model);
  std::string ModelMenu(const std::vector<AgentModel>& models, const std::string& current);
  const std::string& ActiveModel() const;
  bool NeedsModel() const;
  std::string Connections(Dict status);
  bool ConnectionCommand(const std::string& action, const std::string& service);
  std::string ProviderName() const;
  std::string DesktopKey(const std::string& project, const std::string& session) const;
  void ClearWorkspace();
  void SwitchProvider(const std::string& key);
  void ShowProviders();
  void DescribeProviders(SettingsDocument& doc);
  void DescribeProjects(SettingsDocument& doc);
  void DescribeModels(SettingsDocument& doc, Dict status);
  void DescribeConnections(SettingsDocument& doc, Dict status);
  Dict SettingLink(SettingsDocument& doc, const std::string& title, Link link, const std::string& kind = "action");
  std::string ShowModels(Dict status);
  void PreferenceCommand(const Link& link);
  void SavePreferences(Dict preferences);
  void ProviderCommand(const std::string& action, const std::string& service);
  void Setup(const std::string& key, const std::string& operation, bool refresh_all = false, const std::string& service = {});
  void PollSetup(const std::string& key, const std::string& ticket, bool refresh_all);
  void Configure(bool enabled, const std::string& path);
  void Follow(const Link& link);
  void Error(const std::string& code);
  void UpdateControls();
  std::string LinkTo(const std::string& label, Link link, const std::string& style = "",
                     const AgentModel* model = nullptr);
  Window* const owner_;
  Dict files_, last_chat_;
  std::vector<Project> projects_;
  std::vector<Message> messages_, history_;
  std::set<std::string> hidden_, collapsed_;
  std::string draft_;
  std::map<std::string, std::string> drafts_;
  std::map<std::string, Link> links_;
  std::string project_, session_, cursor_, before_, turn_, model_, approval_, description_, error_;
  std::string added_, pending_text_;
  std::string provider_ = "codex", setup_operation_, notice_;
  std::map<std::string, Dict> statuses_, preference_drafts_;
  std::vector<AgentModel> models_;
  std::string selected_model_, default_model_, model_filter_, chat_filter_, connection_filter_;
  bool open_models_ = false;
  bool show_models_ = false;
  bool adding_connection_ = false;
  bool settings_;
  bool inline_editor_ = false;
  bool observing_ = false;
  bool shared_ = true, managing_ = false, visible_ = false, busy_ = false, started_ = false;
  uint64_t generation_ = 0, render_ = 0;
};
}  // namespace gargantua
