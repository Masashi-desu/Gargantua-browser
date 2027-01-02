#include "window.h"
#include "common_ui.h"
#include "agent_tab.h"
#include "static_view.h"
#include "browser.h"
#include "include/cef_app.h"
#include "include/views/cef_box_layout.h"

#include <algorithm>
#include <map>
#include <utility>
#include <vector>

namespace gargantua {
namespace {

enum Command {
  kAddress = 1, kBack, kForward, kReload, kNewTab, kCloseTab, kTabs, kNextTab, kPreviousTab,
  kProfile, kStar, kMenu, kPrivate, kFavorites, kHistory, kDownloads, kNewProfile, kRename,
  kDelete, kClear, kOK, kCancel, kPermission, kFullscreen, kQuit, kHome, kRules,
  kChoose, kExitConfirm, kBookmarks, kBookmark, kSync, kRemoteTabs, kSyncCategories, kDeviceFiles, kUp, kSettings,
  kAgents, kAgentProject, kAgentSend, kProviders, kProviderConfirm, kExecutable, kProviderValue,
  kDesign, kFiles, kProfiles, kNumber = 60, kFirstTab = 100
};
struct SettingsSection {
  const char* id;
  const char* title;
  int command;
  bool listed = true;
};
constexpr SettingsSection kSettingsSections[] = {
    {"bookmarks", "ブックマーク", kBookmarks}, {"favorites", "お気に入り", kFavorites},
    {"activity", "履歴", kHistory}, {"downloads", "ダウンロード", kDownloads},
    {"sync", "クラウド同期", kSync}, {"providers", "エージェントハーネス", kProviders},
    {"routing", "URL の振り分け", kRules},
    {"browser", "閲覧エンジン", kSettings}, {"profile", "プロフィール", kProfile},
    {"profiles", "プロフィールの管理", kProfiles},
    {"design", "デザイン", kDesign}, {"files", "ローカルファイル", kFiles},
    {"sync/tabs", "ほかの端末のタブ", kRemoteTabs, false},
    {"sync/devices", "外部操作（ファイル・エージェント）", kDeviceFiles, false},
    {"sync/categories", "同期する項目", kSyncCategories, false}};

const SettingsSection* SectionFor(int command) {
  for (const auto& section : kSettingsSections) if (section.command == command) return &section;
  return nullptr;
}

constexpr auto kCloud = CefColorSetARGB(255, 245, 247, 253);
constexpr auto kSurface = CefColorSetARGB(255, 255, 255, 255);
constexpr auto kInk = CefColorSetARGB(255, 27, 34, 57);
constexpr auto kBlue = CefColorSetARGB(255, 49, 82, 194);
constexpr auto kPurple = CefColorSetARGB(255, 114, 50, 177);
constexpr auto kTint = CefColorSetARGB(255, 231, 236, 253);

CefBoxLayoutSettings Stack(bool row, int pad = 0, int gap = 0) {
  CefBoxLayoutSettings settings;
  settings.horizontal = row;
  settings.inside_border_horizontal_spacing = pad;
  settings.inside_border_vertical_spacing = pad;
  settings.between_child_spacing = gap;
  settings.cross_axis_alignment = CEF_AXIS_ALIGNMENT_STRETCH;
  return settings;
}
Dict Param(const std::string& key, const std::string& value) {
  auto params = Object();
  params->SetString(key, value);
  return params;
}
void Replace(Ref<CefTextfield> field, const std::string& value) {
  // CefTextfield::SetText ignores an empty string.
  if (value.empty()) {
    field->SelectAll(false);
    field->ExecuteCommand(CEF_TFC_DELETE);
  } else {
    field->SetText(value);
  }
  field->ClearEditHistory();
}
std::string Short(std::string title, size_t limit = 46) {
  if (title.empty()) return "新しいタブ";
  for (auto& c : title) if (static_cast<unsigned char>(c) < 32) c = ' ';
  auto value = CefString(title).ToString16();
  if (value.size() <= limit) return title;
  value.resize(limit);
  if (value.back() >= 0xd800 && value.back() <= 0xdbff) value.pop_back();
  return CefString(value).ToString() + "…";
}
template<class Handler>
void Each(List cells, Handler handler) {
  if (!cells) return;
  for (size_t i = 0; i < cells->GetSize(); ++i) {
    if (auto item = cells->GetDictionary(i)) handler(item);
  }
}
}  // namespace

void OpenWindow(const std::shared_ptr<Connection>& connection) {
  CefWindow::CreateTopLevelWindow(new Window(connection));
}
Window::Window(std::shared_ptr<Connection> link) : connection(std::move(link)) {}
Window::~Window() = default;

Ref<CefLabelButton> Window::Button(int command, const std::string& title,
                                    const std::string& hint, int width) {
  auto button = CefLabelButton::CreateLabelButton(this, title);
  button->SetID(command);
  button->SetTooltipText(hint);
  button->SetAccessibleName(hint);
  button->SetHorizontalAlignment(CEF_HORIZONTAL_ALIGNMENT_CENTER);
  button->SetMinimumSize(CefSize(width ? width : 46, 36));
  if (width) button->SetMaximumSize(CefSize(width, 44));
  button->SetBackgroundColor(kSurface);
  button->SetEnabledTextColors(kInk);
  button->SetFontList("sans-serif, 15px");
  button->SetInkDropEnabled(true);
  return button;
}

void Window::OnWindowCreated(Ref<CefWindow> window) {
  window_ = window;
  static const unsigned char small[] = {
#include "titlebar.inc"
  };
  static const unsigned char large[] = {
#include "gargantua.inc"
  };
  auto title_icon = CefImage::CreateImage();
  auto app_icon = CefImage::CreateImage();
  if (title_icon->AddPNG(1.f, small, sizeof small)) window_->SetWindowIcon(title_icon);
  if (app_icon->AddPNG(1.f, large, sizeof large)) window_->SetWindowAppIcon(app_icon);
  context_ = connection->ephemeral ? CefRequestContext::CreateContext(CefRequestContextSettings(), nullptr)
                                   : CefRequestContext::GetGlobalContext();
  window_->SetTitle("Gargantua");
  window_->SetBackgroundColor(kCloud);
  auto layout = window_->SetToBoxLayout(Stack(false));
  strip_ = CefPanel::CreatePanel(nullptr);
  strip_->SetToBoxLayout(Stack(true, 6, 4));
  strip_->SetBackgroundColor(kTint);
  window_->AddChildView(strip_);

  bar_ = CefPanel::CreatePanel(nullptr);
  auto bar = bar_->SetToBoxLayout(Stack(true, 7, 6));
  bar_->SetBackgroundColor(kSurface);
  window_->AddChildView(bar_);
  bar_->AddChildView(up_ = Button(kUp, "↑", "上のフォルダ  Alt+↑", 44));
  up_->SetVisible(false);
  bar_->AddChildView(back_ = Button(kBack, "←", "戻る  Alt+←", 44));
  bar_->AddChildView(forward_ = Button(kForward, "→", "進む  Alt+→", 44));
  bar_->AddChildView(reload_ = Button(kReload, "↻", "更新  Ctrl+R", 44));
  address_ = CefTextfield::CreateTextfield(this);
  address_->SetPlaceholderText("検索語、URL、ローカルパスを入力");
  address_->SetAccessibleName("アドレス");
  address_->SetBackgroundColor(kCloud);
  address_->SetFontList("sans-serif, 15px");
  bar_->AddChildView(address_);
  bar->SetFlexForView(address_, 1);
  bar_->AddChildView(settings_ = Button(kSettings, "設定", "ローカルファイルの設定", 68));
  settings_->SetVisible(false);
  bar_->AddChildView(star_ = Button(kStar, "☆", "お気に入り  Ctrl+Shift+D", 44));
  bar_->AddChildView(menu_button_ = Button(kMenu, "メニュー", "メニュー", 94));

  edit_ = CefPanel::CreatePanel(nullptr);
  auto editor = edit_->SetToBoxLayout(Stack(true, 7, 8));
  edit_->SetBackgroundColor(kTint);
  edit_->AddChildView(edit_title_ = Button(0, "", "確認"));
  edit_title_->SetFocusable(false);
  input_ = CefTextfield::CreateTextfield(this);
  input_->SetAccessibleName("プロフィール名");
  edit_->AddChildView(input_);
  editor->SetFlexForView(input_, 1);
  edit_->AddChildView(confirm_ = Button(kOK, "保存", "確認", 110));
  edit_->AddChildView(Button(kCancel, "キャンセル", "キャンセル", 116));
  window_->AddChildView(edit_);
  edit_->SetVisible(false);

  incoming_ = Button(kChoose, "", "リンクを開くプロフィールを選択  Ctrl+Shift+O");
  incoming_->SetBackgroundColor(kTint);
  incoming_->SetEnabledTextColors(kBlue);
  window_->AddChildView(incoming_);
  incoming_->SetVisible(false);

  status_ = Button(kCancel, "", "メッセージを閉じる");
  status_->SetBackgroundColor(kTint);
  status_->SetEnabledTextColors(kBlue);
  window_->AddChildView(status_);
  status_->SetVisible(false);

  panel_ = CefPanel::CreatePanel(nullptr);
  auto stack = Stack(false);
  stack.default_flex = 1;
  panel_->SetToBoxLayout(stack);
  panel_->SetBackgroundColor(kCloud);
  window_->AddChildView(panel_);
  layout->SetFlexForView(panel_, 1);

  composer_ = CefPanel::CreatePanel(nullptr);
  auto composer = composer_->SetToBoxLayout(Stack(true, 12, 9));
  composer_->SetBackgroundColor(kSurface);
  prompt_ = CefTextfield::CreateTextfield(this);
  prompt_->SetPlaceholderText("メッセージを送る");
  prompt_->SetAccessibleName("メッセージを送る");
  prompt_->SetBackgroundColor(kCloud);
  prompt_->SetFontList("sans-serif, 15px");
  composer_->AddChildView(prompt_);
  composer->SetFlexForView(prompt_, 1);
  composer_->AddChildView(send_ = Button(kAgentSend, "送信", "送信", 96));
  send_->SetEnabledTextColors(kBlue);
  window_->AddChildView(composer_);
  composer_->SetVisible(false);

  home_ = CefPanel::CreatePanel(nullptr);
  auto center = Stack(false, 20, 16);
  center.main_axis_alignment = CEF_AXIS_ALIGNMENT_CENTER;
  center.cross_axis_alignment = CEF_AXIS_ALIGNMENT_CENTER;
  home_->SetToBoxLayout(center);
  home_->SetBackgroundColor(kCloud);
  auto brand = Button(kAddress, "Gargantua", "アドレスを入力");
  brand->SetFontList("sans-serif, Bold 34px");
  brand->SetEnabledTextColors(connection->ephemeral ? kPurple : kInk);
  brand->SetBackgroundColor(kCloud);
  brand->SetMinimumSize(CefSize(360, 60));
  home_->AddChildView(brand);
  auto search = Button(kAddress, "検索語、URL、ローカルパスを入力       Ctrl+L", "アドレスを入力");
  search->SetMinimumSize(CefSize(478, 54));
  search->SetEnabledTextColors(kBlue);
  home_->AddChildView(search);
  auto shortcuts = CefPanel::CreatePanel(nullptr);
  shortcuts->SetToBoxLayout(Stack(true, 0, 10));
  shortcuts->AddChildView(Button(kFavorites, "お気に入り", "お気に入り", 152));
  shortcuts->AddChildView(Button(kHistory, "履歴", "閲覧履歴", 152));
  shortcuts->AddChildView(Button(kDownloads, "ダウンロード", "ダウンロード", 152));
  home_->AddChildView(shortcuts);
  auto privacy = Button(connection->ephemeral ? kProfile : kPrivate,
      connection->ephemeral ? "プライベート閲覧中  ·  閉じると閲覧データを消去" : "プライベートで開く",
      "プライベートブラウズ");
  privacy->SetBackgroundColor(kCloud);
  privacy->SetEnabledTextColors(kPurple);
  home_->AddChildView(privacy);
  panel_->AddChildView(home_);

  auto bind = [&](int command, int code, bool shift = false, bool ctrl = true, bool alt = false) {
    window_->SetAccelerator(command, code, shift, ctrl, alt, true);
  };
  bind(kAddress, 'L');
  bind(kNewTab, 'T');
  bind(kCloseTab, 'W');
  bind(kBookmark, 'D');
  bind(kStar, 'D', true);
  bind(kHistory, 'H');
  bind(kSync, 'S', true);
  bind(kDownloads, 'J');
  if (!connection->ephemeral) bind(kAgents, 'J', true);
  bind(kPrivate, 'N', true);
  bind(kNewProfile, 'N');
  bind(kQuit, 'Q');
  bind(kChoose, 'O', true);
  bind(kReload, 'R');
  for (int i = 0; i < 9; ++i) bind(kNumber + i, '1' + i);
  bind(kNextTab, 9);
  bind(kPreviousTab, 9, true);
  bind(kBack, 0x25, false, false, true);
  bind(kUp, 0x26, false, false, true);
  bind(kForward, 0x27, false, false, true);
  bind(kFullscreen, 0x7A, false, false);
  window_->CenterWindow(CefSize(1140, 760));
  if (CommonUI::Enabled()) common_ = std::make_unique<CommonUI>(this);
  else window_->Show();
  connection->Start([self = Ref<Window>(this)](const std::string& m) { self->Notify(m); });
  Refresh();
}

CefSize Window::GetMinimumSize(Ref<CefView> view) {
  if (window_ && view->IsSame(window_)) return CefSize(560, 360);
  return CefSize();
}

Ref<Page> Window::Current() const {
  auto item = pages_.find(selected_);
  return item == pages_.end() ? nullptr : item->second;
}

void Window::Notify(const std::string& message) {
  if (!window_) return;
  if (message == "window.close" || message == "window.disconnected") {
    forced_ = true;
    if (closing_) {
      DismissEdit();
      CloseNext();
    } else {
      window_->Close();
    }
  } else if (message == "window.focus" || message == "window.changed") {
    if (message == "window.focus") {
      if (common_) common_->Activate();
      else ActivateFallback();
    }
    Refresh();
  } else {
    Status(message == "error.Denied" ? "この操作は許可されていません。" :
           message == "error.Conflict" ? "ルールが競合しています。プロフィールを選択してください。" :
           message == "error.InvalidRequest" ? "入力内容を確認してください。" :
           "操作を完了できませんでした。");
  }
}
void Window::Status(const std::string& text) {
  if (!window_ || closing_) return;
  status_->SetText(text);
  status_->SetVisible(!text.empty());
  window_->Layout();
  if (common_) PublishDesktop();
}
void Window::Refresh() {
  if (closing_ || !window_) return;
  auto params = Object();
  if (ShowingSettings() && Settings().page() == kProfiles && !connection->ephemeral)
    params->SetBool("profileAvatars", true);
  connection->Call("window.state", params, [self = Ref<Window>(this)](Dict state) {
    if (!self->closing_) self->Apply(state);
  });
}
void Window::Run(const std::string& method, Dict params) {
  if (closing_) return;
  connection->Call(method, params, [self = Ref<Window>(this)](Dict) { self->Refresh(); });
}
void Window::OpenTab(const std::string& url) {
  Run("tab.open", url.empty() ? Object() : Param("url", url));
}
void Window::Select(const std::string& id) {
  if (id != selected_) Run("tab.select", Param("tabId", id));
}

void Window::ActivateFallback() {
  if (!window_->IsVisible()) window_->Show();
  if (window_->IsMinimized()) window_->Restore();
  window_->Activate();
}

void Window::Management::Visit(int command) {
  if (!command) {
    position = 0;
  } else if (command != page()) {
    history.resize(position);
    history.push_back(command);
    if (history.size() > 64) history.erase(history.begin());
    position = history.size();
  }
}

void Window::OpenSettings(int command) {
  const bool add_profile = command == kNewProfile;
  if (add_profile) command = kProfiles;
  if (!common_ || closing_ || (command && (connection->ephemeral || !SectionFor(command)))) return;
  if (command && ShowingSettings()) {
    if (add_profile) {
      Settings().adding_profile = true;
      Settings().list_state = nullptr;
    }
    VisitSettings(command);
    return;
  }
  const auto source = AgentSelected() ? selected_ : "";
  connection->Call("tab.open", Object(), [self = Ref<Window>(this), command, source, add_profile](Dict result) {
    const auto id = Text(result, "id");
    if (self->closing_ || id.empty()) return;
    auto& view = self->settings_tabs_[id];
    view.source_agent = source;
    view.adding_profile = add_profile;
    view.Visit(command);
    self->Refresh();
  });
}

void Window::OpenProviderSettings() {
  OpenSettings(kProviders);
}

void Window::LeaveLocal(Ref<Page> page) {
  if (!page) return;
  RemoveLocalView(page);
  page->files.paths.clear();
  page->files.position = 0;
}

void Window::VisitSettings(int command) {
  if (!common_ || selected_.empty() || closing_ || (command && connection->ephemeral)) return;
  if (!ShowingSettings()) {
    LeaveLocal(Current());
    DropAgent(selected_);
  }
  settings_tabs_[selected_].Visit(command);
  Update(true);
  Refresh();
}

bool Window::SettingsAddress(const std::string& address) {
  if (!common_ || !address.starts_with("gargantua://settings")) return false;
  const std::string root = "gargantua://settings";
  if (address == root || address == root + "/") VisitSettings(0);
  else if (connection->ephemeral) Status("通常のプロフィールで開いてください。");
  else {
    for (const auto& section : kSettingsSections) {
      const auto url = root + "/" + section.id;
      if (address == url || address == url + "/") {
        VisitSettings(section.command);
        return true;
      }
    }
    Status("設定の URL を確認してください。");
  }
  return true;
}

void Window::SettingsStep(bool forward) {
  if (forward && Settings().position < Settings().history.size()) ++Settings().position;
  else if (!forward && Settings().position) --Settings().position;
  else return;
  Update(true);
  if (Settings().page() == kProfiles) Refresh();
}

bool Window::ManagingProviders() const {
  return ShowingSettings() && Settings().page() == kProviders && !closing_;
}

void Window::RenderManagement() {
  if (!common_ || closing_ || connection->ephemeral || !ShowingSettings()) return;
  auto& view = Settings();
  const auto* section = SectionFor(view.page());
  if (view.page() != kProfiles) view.adding_profile = false;
  if (view.providers && !ManagingProviders()) {
    if (view.providers == provider_editor_.lock()) DismissEdit();
    view.providers->visible_ = false;
    if (!section || section->command != kProviders) view.providers.reset();
  }
  if (!section) {
    view.rendered_page = 0;
    view.list_state = nullptr;
    view.document.reset();
    return;
  }
  if (section->command == kProviders) {
    if (!view.providers) {
      view.list_state = nullptr;
      // Editing harness settings does not allocate an agent tab or bind a session.
      view.providers = std::make_shared<AgentTab>(this);
      if (auto source = SourceAgent()) view.providers->provider_ = source->provider_;
      view.providers->Start();
    } else if (!view.providers->visible_) {
      view.providers->visible_ = true;
      view.providers->Display();
    }
  } else {
    auto target = section->command == kRules && Current() ? Current()->url : "";
    if (view.rendered_page == section->command && view.rule_target == target && view.list_state) {
      // Changes in background tabs must not discard an in-progress name edit.
      if (section->command == kProfiles) {
        auto previous = view.list_state->GetList("profiles");
        auto avatar = view.list_state->GetDictionary("profileAvatar");
        if (previous && avatar && previous->IsEqual(state_->GetList("profiles")) &&
            avatar->IsEqual(state_->GetDictionary("profileAvatar"))) return;
      } else if (view.list_state->IsEqual(state_)) {
        return;
      }
    }
    view.rule_target = target;
    view.list_state = state_;
    view.document = std::make_unique<SettingsDocument>();
    ++view.revision;
    DescribeManagement(*view.document, section->command);
  }
  view.rendered_page = section->command;
}

void Window::DescribeManagement(SettingsDocument& doc, int command) {
  if (command == kDesign) return;  // The shared UI supplies the design controls.
  if (command == kSettings) {
    doc.Group("engine", "新しいタブ", {}, "browser");
    doc.Row("Chromium", "Web ページの表示に使用します。");
    return;
  }
  if (command == kFiles) {
    doc.Group("directory", "フォルダの表示", "すべてのプロフィールに適用されます。", "directory");
    const bool hidden = state_->GetBool("showHiddenFiles");
    doc.Row("隠しファイル", {}, {doc.Toggle("隠しファイルを表示", hidden, [this, hidden] {
      auto p = Object();
      p->SetBool("enabled", !hidden);
      Run("files.showHidden", p);
    })});
    return;
  }
  if (command == kProfile) {
    doc.Group("identity", "プロフィール", {}, "profile");
    doc.Row("名前", {}, {doc.Input("保存", profile_name_, "プロフィール名", [this](const std::string& value) {
      if (!value.empty()) Run("profile.rename", Param("name", value));
    })});
    return;
  }
  if (command == kProfiles) {
    std::vector<Dict> regular, temporary;
    Each(state_->GetList("profiles"), [&](Dict item) {
      (item->GetBool("isEphemeral") ? temporary : regular).push_back(item);
    });
    doc.Group("profiles", "プロフィール一覧",
              regular.size() == 1 ? "最後のプロフィールは削除できません。" : "", "profile");
    auto nameInput = [&doc](const std::string& title, const std::string& value, SettingsDocument::Handler save) {
      auto field = doc.Input(title, value, "プロフィール名", std::move(save));
      field->SetInt("maxCharacters", 80);
      return field;
    };
    auto engine = [&doc] {
      return doc.Select("閲覧エンジン", "chromium", {{"chromium", "Chromium"}}, {}, false);
    };
    for (const auto& item : regular) {
      const auto id = Text(item, "id");
      const auto name = Text(item, "name");
      const bool active = id == connection->profile;
      auto rename_profile = nameInput("プロフィール名を変更", name, [this, id, name](const std::string& value) {
        if (value.empty() || value == name) return;
        auto params = Param("name", value);
        params->SetString("target", id);
        params->SetString("originalName", name);
        Run("profile.rename", params);
      });
      auto open_profile = doc.Button("開く", [this, id] { Run("profile.show", Param("target", id)); }, "action", {}, !active);
      // Only the supervisor can confirm a deletion requested by another profile.
      auto remove_profile = doc.Button("削除", [this, id, active] {
        if (active) Run("profile.delete", Param("confirmedId", id));
        else Run("profile.requestDeletion", Param("target", id));
      }, active ? "danger" : "secure", active ? "「" + name + " · " + id.substr(0, 8) +
          "」とこの端末に保存された閲覧データを削除しますか？ この操作は取り消せません。削除後はプロフィール選択画面に戻ります。" : "",
          regular.size() > 1);
      doc.Row(name, id.substr(0, 8), {rename_profile, engine(), open_profile, remove_profile}, active,
              active ? state_->GetDictionary("profileAvatar") : item->GetDictionary("avatar"));
    }
    auto edit = [this](bool adding) {
      Settings().adding_profile = adding;
      Settings().list_state = nullptr;
      Update();
    };
    if (Settings().adding_profile) {
      auto create = nameInput("確定", {}, [this](const std::string& name) {
        if (name.empty() || !Settings().adding_profile) return;
        ++Settings().revision;  // Ignore duplicate submissions of the same form.
        auto params = Param("name", name);
        params->SetBool("activate", false);
        connection->Call("profile.create", params, [self = Ref<Window>(this), tab = selected_](Dict) {
          auto it = self->settings_tabs_.find(tab);
          if (it == self->settings_tabs_.end()) return;
          it->second.adding_profile = false;
          it->second.list_state = nullptr;
          self->Refresh();
        });
      });
      doc.Row("", {}, {create, engine(), doc.Button("取消", [edit] { edit(false); }, "link")});
    } else {
      doc.Row("", {}, {doc.Button("プロフィールを追加", [edit] { edit(true); }, "link")});
    }
    doc.Group("privateBrowsing", "プライベート閲覧", {}, "privateBrowsing");
    doc.Row("", {}, {doc.Button("プライベートで開く", [this] { Action(kPrivate); })});
    for (const auto& item : temporary) {
      const auto id = Text(item, "id");
      doc.Row(Text(item, "name"), {}, {
        doc.Button("開く", [this, id] { Run("profile.show", Param("target", id)); })
      });
    }
    return;
  }
  const auto* section = SectionFor(command);
  const bool links = command == kHistory || command == kBookmarks || command == kFavorites || command == kRemoteTabs;
  bool group = false;
  bool first = true;
  for (auto& item : ManagementItems(command, true)) {
    if (item.role == SettingsItem::Role::Separator) { group = false; continue; }
    if (!group) {
      doc.Group(section->id, first ? section->title : "", {}, links ? "browser" : "settings");
      group = true;
    }
    if (!item.run) doc.Row(item.title, item.detail);
    else if (item.role == SettingsItem::Role::Link)
      doc.Row(item.title, item.detail, {doc.Button("新しいタブで開く", std::move(item.run), "link")}, item.active);
    else if (item.role == SettingsItem::Role::Toggle)
      doc.Row(item.title, item.detail, {doc.Toggle(item.title, item.active, std::move(item.run))});
    else doc.Row({}, item.detail, {doc.Button(item.title, std::move(item.run))});
    first = false;
  }
  if (first) {
    doc.Group(section->id, section->title);
    doc.Row("項目はありません");
  }
}

bool Window::CanPrompt(const std::string& id) const {
  return Active(id) && window_ &&
      (common_ ? common_->Active() : window_->IsActive() && !window_->IsMinimized());
}

bool Window::Active(const std::string& id) const {
  // Background documents cannot prompt, open popups or take over the toolbar.
  auto page = Current();
  return !closing_ && !ShowingSettings() && selected_ == id && (!page || (!page->files.active() && !AgentSelected()));
}

bool Window::AgentSelected() const {
  return agent_tabs_.contains(selected_);
}

std::shared_ptr<AgentTab> Window::CurrentAgent() const {
  auto it = agent_tabs_.find(selected_);
  return it == agent_tabs_.end() ? nullptr : it->second;
}

std::shared_ptr<AgentTab> Window::SourceAgent() const {
  if (!ShowingSettings()) return nullptr;
  auto it = agent_tabs_.find(Settings().source_agent);
  return it == agent_tabs_.end() ? nullptr : it->second;
}

void Window::OpenAgents(bool settings, std::string provider) {
  if (connection->ephemeral || closing_) return;
  connection->Call("harness.open", Object(), [self = Ref<Window>(this), settings, provider](Dict result) {
    const auto id = Text(result, "id");
    if (self->closing_ || id.empty()) return;
    auto& agent = self->agent_tabs_[id];
    agent = std::make_shared<AgentTab>(self.get(), id, settings);
    if (!provider.empty()) agent->provider_ = provider;
    if (self->common_) {
      // Only the fallback transcript needs a separate static CEF context.
      agent->Start();
      self->Refresh();
      return;
    }
    if (!self->agent_context_) {
      self->agent_context_ = StaticContext(Text(result, "cache"), [self](Ref<CefRequestContext>) {
        if (self->closing_) return;
        self->agent_ready_ = true;
        for (auto& entry : self->agent_tabs_) entry.second->Start();
      });
    }
    if (self->agent_ready_) agent->Start();
    if (!self->agent_context_) self->Status("エージェント画面を開けません。");
    self->Refresh();
  });
}

void Window::DropAgent(const std::string& id) {
  auto node = agent_tabs_.extract(id);
  if (node.empty()) return;
  node.mapped()->Show(false);
  node.mapped()->DropView();
  for (auto& [tab, view] : settings_tabs_) {
    if (view.source_agent != id) continue;
    view.source_agent.clear();
    if (view.providers) {
      view.document.reset();
      if (tab == selected_) view.providers->Display();
    }
  }
  if (selected_ != id) return;
  Replace(prompt_, "");
  composer_->SetVisible(false);
}

void Window::AskProject() {
  if (AgentSelected()) Ask("プロジェクトの絶対パス", "", kAgentProject);
}

void Window::Apply(Dict state) {
  state_ = state;
  SyncHome(state_->GetDictionary("cloud"));
  auto profile = state_->GetDictionary("profile");
  profile_name_ = Text(profile, "name");
  auto choice = state_->GetDictionary("pending");
  auto origin = Text(choice, "origin");
  incoming_->SetVisible(!origin.empty());
  if (!origin.empty()) {
    incoming_->SetText(Short(origin, 72) + " を開くプロフィールを選択…    Ctrl+Shift+O");
    incoming_->SetTooltipText(origin);
    if (common_) {
      auto page = Current();
      if (page && page->browser && page->browser->IsValid() && page->browser->GetHost()->IsFullscreen())
        page->browser->GetHost()->ExitFullscreen(true);
    } else if (window_->IsFullscreen()) Fullscreen(false);
  }
  auto windows = state_->GetList("windows");
  auto records = state_->GetList("tabs");
  if (!records || !windows || windows->GetSize() == 0) return;
  const auto selected = Text(windows->GetDictionary(windows->GetSize() - 1), "selectedTabID");
  const bool changed = selected != selected_;
  if (changed) {
    if (auto agent = CurrentAgent()) agent->Show(false);
    if (ShowingSettings() && Settings().providers) Settings().providers->visible_ = false;
    DismissEdit();
    selected_ = selected;
    // The state request was made for the previously selected tab.
    if (ShowingSettings() && Settings().page() == kProfiles) Refresh();
    auto page = Current();
    Replace(address_, AgentSelected() ? CurrentAgent()->Address() : page ? page->Address() : "");
    Status("");
  }
  strip_->RemoveAllChildViews();
  tab_indices_.clear();
  profile_ = Button(kProfile, Short(profile_name_, 8), "プロフィール  " + profile_name_, 142);
  profile_->SetEnabledTextColors(connection->ephemeral ? kPurple : kBlue);
  strip_->AddChildView(profile_);
  auto layout = strip_->SetToBoxLayout(Stack(true, 6, 5));
  const auto count = records->GetSize();
  size_t index = 0;
  Dict active;
  Each(records, [&](Dict tab) {
    const auto id = Text(tab, "id");
    bool chosen = selected == id;
    if (chosen) active = tab;
    if (index++ >= 4 && !chosen) return;
    auto title = Text(tab, "title");
    if (title.empty()) title = Text(tab, "url");
    if (auto p = pages_.find(id); p != pages_.end() && p->second->files.active()) title = p->second->files.title;
    if (auto it = agent_tabs_.find(id); it != agent_tabs_.end()) title = it->second->Title();
    auto command = kFirstTab + static_cast<int>(index);
    tab_indices_[command] = id;
    auto item = Button(command, Short(title, 18), title.empty() ? "新しいタブ" : title);
    item->SetBackgroundColor(chosen ? kSurface : kTint);
    item->SetEnabledTextColors(chosen ? kBlue : kInk);
    item->SetMinimumSize(CefSize(30, 36));
    strip_->AddChildView(item);
    layout->SetFlexForView(item, 1);
  });
  strip_->AddChildView(Button(kNewTab, "＋", "新しいタブ  Ctrl+T", 44));
  strip_->AddChildView(tabs_ = Button(kTabs, std::to_string(count) + " タブ", "タブ一覧", 82));
  strip_->AddChildView(Button(kCloseTab, "×", "タブを閉じる  Ctrl+W", 44));
  if (!active || selected_.empty()) return;
  if (auto page = Current()) {
    if (page->files.active() && !page->files.file &&
        page->files.show_hidden != state_->GetBool("showHiddenFiles")) {
      ShowLocal(page);
    } else Update(changed);
    return;
  }
  if (common_) common_->Show({}, nullptr);
  if (!pending_.insert(selected_).second) return;
  connection->Call("session.bind", Param("tabId", selected_),
      [self = Ref<Window>(this), active = active->Copy(false)](Dict binding) {
        self->pending_.erase(Text(binding, "tabId"));
        if (!self->closing_) self->Attach(active, binding);
      });
}

void Window::Attach(Dict tab, Dict binding) {
  const auto id = Text(tab, "id");
  if (pages_.contains(id) || id != selected_ || closing_) return;
  if (Text(binding, "profileId") != connection->profile || Text(binding, "tabId") != id) return;
  auto url = Text(tab, "url");
  Ref<Page> page = new Page(this, binding->Copy(false));
  if (!url.empty() && Text(tab, "replaySafety") != "safeGET") {
    page->deferred = url;
    Replace(address_, url);
    Status("フォームの再送を保留しました。アドレスを確認して開き直してください。");
    url.clear();
  }
  pages_[id] = page;
  auto prefs = state_->GetDictionary("profile")->GetDictionary("browserSettings");
  page->Create(url, context_, Text(tab, "loadingState") != "idle", prefs ? prefs->GetDictionary("chrome") : nullptr);
  if (page->view) panel_->AddChildView(page->view);
  ShowContent();
  Update(true);
  if (auto folder = pending_folders_.extract(id); !folder.empty()) {
    const auto& [path, cache] = folder.mapped();
    VisitLocal(path, cache);
  } else if (url.empty() && !AgentSelected() && !ShowingSettings()) FocusAddress();
}
void Window::ShowContent() {
  auto page = Current();
  const bool local = page && page->files.active();
  const bool agent = AgentSelected();
  if (auto chat = CurrentAgent()) chat->Show(true);
  bool at_home = !agent && (!page || (!local && page->url.empty() && !page->loading));
  home_->SetVisible(at_home && !custom_home_);
  if (custom_home_ && custom_home_->IsValid()) custom_home_->SetVisible(at_home);
  for (auto& [id, p] : pages_) {
    if (p->view && p->view->IsValid()) p->view->SetVisible(!agent && !local && !at_home && id == selected_);
    if (p->files.view && p->files.view->IsValid()) p->files.view->SetVisible(local && id == selected_);
  }
  if (window_) window_->Layout();
}

void Window::Update(bool sync_address) {
  auto page = Current();
  if (!window_ || closing_ || !page) return;
  const bool agent = AgentSelected();
  const auto display = agent ? CurrentAgent()->Address() : page->Address();
  const bool local = page->files.active();
  const auto title = agent ? CurrentAgent()->Title() : local ? page->files.title : (page->title.empty() ? display : page->title);
  window_->SetTitle(Short(title, 85) + "  ·  " + profile_name_ + "  —  Gargantua");
  if ((sync_address || !address_->HasFocus()) && address_->GetText().ToString() != display) Replace(address_, display);
  back_->SetVisible(!agent);
  forward_->SetVisible(!agent);
  back_->SetEnabled(local || page->back);
  forward_->SetEnabled(page->files.forward() || (!local && page->forward));
  reload_->SetText(!agent && !local && page->loading ? "×" : "↻");
  up_->SetVisible(local);
  up_->SetEnabled(local && !page->files.parent.empty());
  settings_->SetVisible(local);
  star_->SetVisible(!local && !page->url.empty());
  bool bookmarked = false;
  Each(state_->GetList("launcherItems"), [&](Dict item) {
    if (Text(item, "url") == page->url) bookmarked = true;
  });
  star_->SetEnabled(!page->url.empty());
  star_->SetText(bookmarked ? "★" : "☆");
  star_->SetEnabledTextColors(bookmarked ? kBlue : kInk);
  for (const auto& [command, id] : tab_indices_) {
    if (id != selected_) continue;
    auto tab = strip_->GetViewForID(command);
    if (tab && tab->AsButton() && tab->AsButton()->AsLabelButton()) {
      auto button = tab->AsButton()->AsLabelButton();
      const auto hint = title.empty() ? "新しいタブ" : title;
      button->SetText(Short(title, 18));
      button->SetTooltipText(hint);
      button->SetAccessibleName(hint);
    }
  }
  ShowContent();
  RenderManagement();
  PublishDesktop(sync_address);
}

// Only the Tauri menu sees the origin and available profile IDs. Rebuild
// the same allowlist when handling the choice, including after a refresh.
Dict Window::ProfileMenu() const {
  auto pending = state_->GetDictionary("pending");
  auto request = Text(pending, "id");
  if (request.empty() && !connection->ephemeral) return nullptr;
  auto menu = Param("request", request);
  menu->SetString("origin", Text(pending, "origin"));
  std::set<std::string> allowed;
  if (!request.empty()) {
    auto ids = pending->GetList("availableProfileIDs");
    if (ids) {
      for (size_t i = 0; i < ids->GetSize(); ++i) allowed.insert(ids->GetString(i).ToString());
    }
  }
  auto choices = CefListValue::Create();
  Each(state_->GetList("profiles"), [&](Dict item) {
    const auto id = Text(item, "id");
    if (item->GetBool("isEphemeral") || id.empty() || (!request.empty() && !allowed.contains(id))) return;
    auto choice = Param("id", id);
    choice->SetString("title", Short(Text(item, "name")) + "  ·  " + id.substr(0, 8));
    choices->SetDictionary(choices->GetSize(), choice);
  });
  menu->SetList("choices", choices);
  return menu;
}

void Window::PublishDesktop(bool sync_address) {
  auto page = Current();
  if (!common_ || !window_ || !state_ || closing_ || !page) return;
  const bool agent = AgentSelected();
  const bool local = page->files.active();
  auto snapshot = Object();
  snapshot->SetString("profile", connection->profile);
  snapshot->SetString("profileName", profile_name_);
  if (auto avatar = state_->GetDictionary("profileAvatar"); avatar && !connection->ephemeral)
    snapshot->SetDictionary("profileAvatar", avatar->Copy(false));
  snapshot->SetBool("private", connection->ephemeral);
  auto status = status_->IsVisible() ? status_->GetText().ToString() : "";
  if (auto menu = ProfileMenu()) {
    if (!Text(menu, "request").empty() && status.empty()) status = "リンクを開くプロフィールを選択…  Ctrl+Shift+O";
    snapshot->SetDictionary("profileMenu", menu);
  }
  snapshot->SetString("status", status);
  snapshot->SetString("selected", selected_);
  const auto* section = ShowingSettings() ? SectionFor(Settings().page()) : nullptr;
  const std::string mode = ShowingSettings() ? "settings" :
                           agent ? "agent" : local ? "directory" : "browser";
  snapshot->SetString("mode", mode);
  const bool home = mode == "browser" && page->url.empty() && !page->loading;
  const bool approved_home = home && desktop_home_ && desktop_home_->IsValid();
  snapshot->SetBool("home", home && !approved_home);
  snapshot->SetBool("pageFullscreen", mode == "browser" && !home && page->browser &&
                    page->browser->IsValid() && page->browser->GetHost()->IsFullscreen());
  snapshot->SetBool("canBack", ShowingSettings() ? Settings().position > 0 : !agent && (local || page->back));
  snapshot->SetBool("canForward", ShowingSettings() ? Settings().position < Settings().history.size() :
                    !agent && (page->files.forward() || (!local && page->forward)));
  snapshot->SetBool("loading", mode == "browser" && page->loading);
  snapshot->SetBool("canAgent", !connection->ephemeral);
  auto engines = CefListValue::Create();
  if (mode == "browser") {
    const std::string engine = "org.gargantua.engine.chromium";
    snapshot->SetString("engine", engine);
    auto item = Param("id", engine);
    item->SetString("title", "Chromium");
    engines->SetDictionary(0, item);
  }
  snapshot->SetList("engines", engines);
  auto preferences = Object();
  if (ShowingSettings() && section && Settings().document) {
    preferences->SetString("page", section->id);
    preferences->SetString("title", section->title);
    preferences->SetString("profileLabel", profile_name_);
    preferences->SetString("revision", std::to_string(Settings().revision));
    if (Settings().adding_profile) preferences->SetBool("focusEditor", true);
    preferences->SetList("groups", Settings().document->Groups());
  }
  if (connection->ephemeral) {
    preferences->SetBool("localOnly", true);
    preferences->SetBool("showHidden", state_->GetBool("showHiddenFiles"));
  }
  auto sections = CefListValue::Create();
  for (const auto& destination : kSettingsSections) {
    if (connection->ephemeral) break;
    if (!destination.listed) continue;
    auto item = Param("id", destination.id);
    item->SetString("title", destination.title);
    sections->SetDictionary(sections->GetSize(), item);
  }
  preferences->SetList("sections", sections);
  snapshot->SetDictionary("settings", preferences);
  auto tabs = CefListValue::Create();
  Each(state_->GetList("tabs"), [&](Dict record) {
    const auto id = Text(record, "id");
    auto tab = Param("id", id);
    tab->SetString("window", Text(record, "windowID"));
    auto title = Text(record, "title");
    if (title.empty()) title = Text(record, "url");
    std::string kind = "browser";
    if (auto entry = settings_tabs_.find(id); entry != settings_tabs_.end()) {
      const auto* current = SectionFor(entry->second.page());
      kind = "settings";
      title = current ? std::string("設定 · ") + current->title : "設定";
    } else if (auto it = agent_tabs_.find(id); it != agent_tabs_.end()) {
      kind = "agent";
      title = it->second->Title();
    } else if (auto p = pages_.find(id); p != pages_.end()) {
      if (p->second->files.active()) {
        kind = "directory";
        title = p->second->files.title;
      } else {
        if (!p->second->title.empty()) title = p->second->title;
        else if (!p->second->url.empty()) title = p->second->url;
        if (!p->second->favicon.empty()) tab->SetString("favicon", p->second->favicon);
      }
    }
    tab->SetString("title", Short(title, 512));
    tab->SetString("kind", kind);
    tabs->SetDictionary(tabs->GetSize(), tab);
  });
  snapshot->SetList("tabs", tabs);
  if (mode == "agent") snapshot->SetDictionary("agent", CurrentAgent()->Desktop());
  if (mode == "directory") {
    auto& files = page->files;
    auto directory = files.desktop ? files.desktop->Copy(false) : Param("summary", "読み込み中…");
    directory->SetString("title", files.title);
    directory->SetString("revision", std::to_string(files.revision));
    directory->SetBool("canParent", !files.parent.empty());
    directory->SetBool("openOnDoubleClick", false);
    snapshot->SetDictionary("directory", directory);
  }
  std::string display = ShowingSettings() ? "gargantua://settings" : agent ? CurrentAgent()->Address() : page->Address();
  if (ShowingSettings() && section) display += std::string("/") + section->id;
  common_->Address(display, sync_address);
  if (approved_home) common_->Show(home_slot_, desktop_home_);
  else common_->Show(selected_, mode == "browser" && !home ? page->browser : nullptr);
  common_->Publish(snapshot);
}

void Window::DesktopAction(Dict event) {
  if (!common_ || !window_ || closing_) return;
  const auto kind = Text(event, "kind");
  if (kind == "shutdown") {
    quitting_ = true;
    window_->Close();
    return;
  }
  const auto id = Text(event, "id");
  if (kind != "nativeAddress" && (Text(event, "profile") != connection->profile ||
      Text(event, "selected") != selected_)) return;
  auto page = Current();
  if (!page || !state_) return;
  if (kind == "setting" || kind == "section" || kind == "overview" || kind == "toggleHidden") {
    if (!ShowingSettings()) return;
    const auto* current = SectionFor(Settings().page());
    if ((connection->ephemeral && kind != "toggleHidden") || Text(event, "page") != (current ? current->id : "")) return;
    if (kind == "setting") {
      if (!current || !Settings().document || Text(event, "revision") != std::to_string(Settings().revision)) return;
      if (auto run = Settings().document->Resolve(id)) run(Text(event, "value"));
      return;
    }
    if (kind == "overview") { VisitSettings(0); return; }
    if (kind == "section") {
      for (const auto& section : kSettingsSections) {
        if (id == section.id && section.listed) {
          VisitSettings(section.command);
          return;
        }
      }
      return;
    }
    if (current || kind != "toggleHidden") return;
  }
  if (kind == "settings") {
    OpenSettings();
  } else if (kind == "close") {
    CloseTab(id);
  } else if (kind == "select") {
    Select(id);
  } else if (kind == "reorder") {
    const auto order = event->GetList("order");
    if (!order) return;
    auto request = Param("tabId", id);
    request->SetList("expectedOrder", order->Copy());
    const auto before = Text(event, "before");
    if (!before.empty()) request->SetString("beforeTabId", before);
    Run("tab.reorder", request);
  } else if (kind == "directory") {
    // This path came from the native chooser, never from a page or the
    // address resolver. Bind it only to the newly allocated empty tab.
    const auto path = Text(event, "value");
    if (path.empty()) return;
    connection->Call("files.openTab", Object(), [self = Ref<Window>(this), path](Dict result) {
      const auto tab_id = Text(result, "id");
      if (self->closing_ || tab_id.empty()) return;
      self->pending_folders_[tab_id] = {path, Text(result, "cache")};
      self->Refresh();
    });
  } else if (kind == "nativeAddress") {
    const auto value = Text(event, "value");
    if (value.empty()) return;
    if (SettingsAddress(value)) return;
    Replace(address_, value);
    Submit();
  } else if (kind == "address") common_->FocusAddress();
  else if (kind == "newTab") OpenTab();
  else if (kind == "private") Action(kPrivate);
  else if ((kind == "bookmark" || kind == "favorite") && !ShowingSettings() && !AgentSelected())
    Action(kind == "favorite" ? kStar : kBookmark);
  else if ((kind == "sync" || kind == "activity" || kind == "downloads") && !connection->ephemeral) {
    OpenSettings(kind == "sync" ? kSync : kind == "activity" ? kHistory : kDownloads);
  }
  else if (kind == "manageAgent" && !connection->ephemeral && !ShowingSettings() && AgentSelected()) {
    if (Text(event, "session") != CurrentAgent()->DesktopKey(CurrentAgent()->project_, CurrentAgent()->session_)) return;
    // The settings tab can outlive the conversation that opened it.
    OpenProviderSettings();
  }
  else if (kind == "profile" || kind == "newProfile") OpenSettings(kind == "newProfile" ? kNewProfile : kProfiles);
  else if (kind == "incoming") Status("選択待ちのリンクはありません。");
  else if (kind == "chooseProfile") {
    const auto request = Text(event, "request");
    auto menu = ProfileMenu();
    if (!menu || request != Text(menu, "request")) return;
    if (id.empty() && !request.empty()) { Run("route.cancel", Param("id", request)); return; }
    bool offered = false;
    Each(menu->GetList("choices"), [&](Dict choice) { if (Text(choice, "id") == id) offered = true; });
    if (!offered) return;
    auto params = Param("target", id);
    if (!request.empty()) params->SetString("id", request);
    Run(request.empty() ? "profile.show" : "route.choose", params);
  } else if (ShowingSettings() && (kind == "back" || kind == "forward")) {
    SettingsStep(kind == "forward");
  } else if (ShowingSettings() && kind == "reload") {
    if (Settings().providers) Settings().providers->Reload();
    Refresh();
  } else if (kind == "toggleHidden" && ShowingSettings()) {
    auto prefs = Object();
    prefs->SetBool("enabled", !state_->GetBool("showHiddenFiles"));
    Run("files.showHidden", prefs);
  } else if (kind == "agent" && !connection->ephemeral) {
    OpenAgents();
  } else if (!ShowingSettings()) {
    if (kind == "leaveFullscreen" && page->browser && page->browser->IsValid())
      page->browser->GetHost()->ExitFullscreen(true);
    else if (kind == "back") Action(kBack);
    else if (kind == "forward") Action(kForward);
    else if (kind == "reload") Action(kReload);
    else if (AgentSelected()) CurrentAgent()->DesktopAction(event);
    else if (page->files.active()) {
      auto& files = page->files;
      if (kind == "parent") Action(kUp);
      else if ((kind == "entry" || kind == "crumb") &&
               Text(event, "revision") == std::to_string(files.revision) && files.targets.contains(id)) {
        const auto path = files.targets.at(id);
        DesktopLocalAction(page, Text(event, "operation"), path);
      }
    }
  }
}

void Window::FocusAddress() {
  if (common_ && !window_->IsActive()) { common_->FocusAddress(); return; }
  address_->RequestFocus();
  address_->SelectAll(false);
}
void Window::Submit() {
  auto page = Current();
  const auto text = address_->GetText().ToString();
  if (!page || text.empty()) return;
  Status("");
  if (SettingsAddress(text)) return;
  const bool providers = text == "gargantua://settings/providers" || text == "gargantua://settings/providers/";
  if (providers || text == "gargantua://agents" || text == "gargantua://agents/") {
    Replace(address_, AgentSelected() ? CurrentAgent()->Address() : page->Address());
    if (connection->ephemeral) Status("通常のプロフィールで開いてください。");
    else if (common_) {
      DropSettings(selected_);
      if (!AgentSelected()) {
        LeaveLocal(page);
        auto& agent = agent_tabs_[selected_];
        agent = std::make_shared<AgentTab>(this, selected_, false);
        agent->Start();
      }
      Update(true);
    } else OpenAgents(providers);
    return;
  }
  if (text.starts_with("gargantua://agents") || text.starts_with("gargantua://settings/providers")) {
    Status("エージェントの URL を確認してください。");
    return;
  }
  connection->Call("address.open", Param("text", text),
      [self = Ref<Window>(this), page](Dict result) {
        if (self->closing_ || page != self->Current()) return;
        const auto path = Text(result, "localPath");
        if (!path.empty()) {
          self->DropSettings(page->id);
          self->DropAgent(page->id);
          self->VisitLocal(path, Text(result, "cache"));
          return;
        }
        const auto url = Text(result, "url");
        if (url.empty()) {
          Replace(self->address_, self->AgentSelected() ? self->CurrentAgent()->Address() : page->Address());
          if (result->GetBool("pending")) self->Refresh();
          return;
        }
        self->DropSettings(page->id);
        self->DropAgent(page->id);
        self->LeaveLocal(page);
        page->Load(url);
        self->Update(true);
        if (page->view && page->view->IsValid()) page->view->RequestFocus();
        self->address_->SetText(url);
        if (self->common_) self->common_->Address(url, true);
      });
}

bool Window::OnKeyboardEvent(Ref<CefTextfield> field, const CefKeyboardInputEvent& event) {
  if (event.type != CEF_KEY_EVENT_RAWKEYDOWN && event.type != CEF_KEY_EVENT_KEYDOWN) return false;
  if (event.windows_key_code == 13) {
    if (field->IsSame(prompt_)) {
      if (AgentSelected()) CurrentAgent()->Submit(false);
    } else if (field->IsSame(address_)) Submit();
    else if (editing_) SubmitEdit();
    return true;
  }
  if (event.windows_key_code == 27) {
    DismissEdit();
    Status("");
    auto page = Current();
    if (page) {
      Replace(address_, AgentSelected() ? CurrentAgent()->Address() : page->Address());
      if (AgentSelected() && CurrentAgent()->view) CurrentAgent()->view->RequestFocus();
      else if (page->files.view) page->files.view->RequestFocus();
      else if (page->view && !page->files.active()) page->view->RequestFocus();
    }
    return true;
  }
  return false;
}
bool Window::OnAccelerator(Ref<CefWindow>, int command) {
  if (command == kUp && (!Current() || !Current()->files.active())) return false;
  Action(command);
  return true;
}
void Window::OnButtonPressed(Ref<CefButton> button) { Action(button->GetID()); }
void Window::Action(int command) {
  if (!window_ || (closing_ && command != kCancel && command != kOK)) return;
  auto page = Current();
  if (common_ && !connection->ephemeral && (SectionFor(command) || command == kNewProfile)) {
    OpenSettings(command);
    return;
  }
  if (command >= kNumber && command < kNumber + 9 && state_) {
    auto tabs = state_->GetList("tabs");
    if (!tabs || !tabs->GetSize()) return;
    size_t position = command == kNumber + 8 ? tabs->GetSize() - 1 : static_cast<size_t>(command - kNumber);
    if (position < tabs->GetSize()) Select(Text(tabs->GetDictionary(position), "id"));
    return;
  }
  if (auto tab = tab_indices_.find(command); tab != tab_indices_.end()) {
    Select(tab->second);
    return;
  }
  switch (command) {
    case kAddress: FocusAddress(); break;
    case kAgents: OpenAgents(); break;
    case kProviders: OpenAgents(true); break;
    case kAgentSend: if (AgentSelected()) CurrentAgent()->Submit(true); break;
    case kUp:
      if (page && page->files.active() && !page->files.parent.empty()) VisitLocal(page->files.parent);
      break;
    case kBack:
      if (page && page->files.active()) {
        --page->files.position;
        ShowLocal(page);
      } else if (page && page->browser && page->back) {
        page->files.paths.clear();
        page->browser->GoBack();
      }
      break;
    case kForward:
      if (page && page->files.forward()) {
        ++page->files.position;
        ShowLocal(page);
      } else if (page && !page->files.active() && page->browser && page->forward) page->browser->GoForward();
      break;
    case kReload:
      Status("");
      if (AgentSelected()) CurrentAgent()->Reload();
      else if (page && page->files.active()) ShowLocal(page);
      else if (page) page->Reload();
      break;
    case kNewTab: OpenTab(); break;
    case kCloseTab: if (!selected_.empty()) CloseTab(selected_); break;
    case kNextTab:
    case kPreviousTab: {
      std::vector<std::string> ids;
      if (!state_) break;
      Each(state_->GetList("tabs"), [&](Dict tab) { ids.push_back(Text(tab, "id")); });
      if (ids.empty()) break;
      const auto found = std::find(ids.begin(), ids.end(), selected_);
      const size_t i = static_cast<size_t>(found - ids.begin());
      Select(ids[(i + (command == kPreviousTab ? ids.size()-1 : 1)) % ids.size()]);
      break;
    }
    case kBookmark:
    case kStar:
      if (page && !page->files.active() && !page->url.empty()) {
        auto p = Param("url", page->url);
        p->SetString("title", page->title);
        Run(command == kStar ? "launcher.toggle" : "bookmark.toggle", p);
      }
      break;
    case kPrivate: {
      auto p = Param("name", "プライベート");
      p->SetBool("isEphemeral", true);
      Run("profile.create", p);
      break;
    }
    case kSync: case kRemoteTabs: case kSyncCategories: case kDeviceFiles:
      if (connection->ephemeral) break;
      [[fallthrough]];
    case kBookmarks: case kFavorites: case kHistory: case kDownloads: case kMenu:
    case kProfile: case kTabs: case kRules: case kChoose: case kSettings:
      // Wait for the last committed event before populating the menu.
      connection->Call("window.state", Object(), [self = Ref<Window>(this), command](Dict state) {
        if (self->closing_) return;
        if (command == kChoose && Text(state->GetDictionary("pending"), "id").empty()) {
          self->incoming_->SetVisible(false);
          self->Status("選択待ちのリンクはありません。");
          return;
        }
        self->state_ = state;
        self->Menu(command);
      });
      break;
    case kNewProfile: Ask("プロフィール名", "", kNewProfile); break;
    case kRename: Ask("名前を変更", profile_name_, kRename); break;
    case kDelete: ConfirmDelete(); break;
    case kClear: Ask("このプロフィールの閲覧履歴をすべて削除しますか？", "", kClear); break;
    case kOK: SubmitEdit(); break;
    case kCancel: DismissEdit(); Status(""); break;
    case kFullscreen: Fullscreen(!window_->IsFullscreen()); break;
    case kQuit: quitting_ = true; window_->Close(); break;
    default: break;
  }
}

void Window::CloseTab(const std::string& id) {
  pending_folders_.erase(id);
  auto found = pages_.find(id);
  if (found != pages_.end()) found->second->Close();
  else {
    DropSettings(id);
    DropAgent(id);
    Run("tab.close", Param("tabId", id));
  }
}

void Window::Ask(const std::string& prompt, const std::string& value, int action) {
  DismissEdit();
  if (common_) return;  // Shared forms and protected prompts never show the fallback window.
  if (action == kProviderValue || action == kExecutable) {
    auto editor = CurrentAgent();
    if (!editor || !editor->visible_) return;
    provider_editor_ = editor;
  }
  editing_ = action;
  edit_title_->SetText(prompt);
  const bool field = action == kNewProfile || action == kRename || action == kAgentProject ||
                     action == kExecutable || action == kProviderValue;
  input_->SetAccessibleName(field ? prompt : "確認");
  input_->SetVisible(field);
  Replace(input_, value);
  confirm_->SetText(action == kProviderConfirm ? "実行" : field ? "保存" : action == kPermission ? "今回のみ許可" :
                    action == kExitConfirm ? "閉じる" : "削除");
  edit_->SetVisible(true);
  window_->Layout();
  if (field) {
    input_->RequestFocus();
    input_->SelectAll(false);
  }
}
void Window::ConfirmDelete() {
  Ask("「" + Short(profile_name_, 15) + "」のすべての閲覧データを削除しますか？", "", kDelete);
}
void Window::OnWindowActivationChanged(Ref<CefWindow>, bool active) {
  if (!active && editing_ == kPermission) DismissEdit();
}

void Window::Permission(const std::string& prompt, std::function<void(bool)> answer) {
  if (editing_ || !CanPrompt(selected_)) { answer(false); return; }
  if (window_->IsFullscreen()) Fullscreen(false);
  if (common_) {
    const auto id = selected_;
    bool granted = CommonUI::Confirm(prompt);
    answer(granted && Active(id));
    return;
  }
  Ask(prompt, "", kPermission);
  permission_ = std::move(answer);
  OnUI([self = Ref<Window>(this), generation = ++prompt_generation_] {
    if (self->window_ && self->editing_ == kPermission && self->prompt_generation_ == generation) {
      self->DismissEdit();
    }
  }, 30000);
}
void Window::AskProvider(const std::string& question, std::function<void(bool)> answer) {
  if (!editing_ && ManagingProviders() && Settings().providers) {
    auto editor = Settings().providers;
    bool granted = CommonUI::Confirm(question);
    answer(granted && ManagingProviders() && editor == Settings().providers);
    return;
  }
  if (editing_ || !AgentSelected() || !window_ || !window_->IsActive()) return;
  Ask(question, "", kProviderConfirm);
  permission_ = std::move(answer);
}
void Window::AskExecutable(const std::string& path) {
  if (!editing_ && (AgentSelected() || ManagingProviders())) Ask("信頼できる CLI の絶対パス", path, kExecutable);
}

void Window::AskProviderValue(const std::string& field, const std::string& label, const std::string& value) {
  if (editing_ || (!AgentSelected() && !ManagingProviders())) return;
  Ask(label, value, kProviderValue);
  provider_field_ = field;
  confirm_->SetText((field == "filter" || field == "chatFilter" || field == "connectionFilter") ? "検索" : field == "custom" ? "追加" : "適用");
}

void Window::SubmitEdit() {
  const auto text = input_->GetText().ToString();
  switch (editing_) {
    case kProviderValue:
      if (auto editor = provider_editor_.lock(); editor && editor->visible_) editor->EditPreference(provider_field_, text);
      break;
    case kExecutable:
      if (text.empty()) { input_->RequestFocus(); return; }
      if (auto editor = provider_editor_.lock(); editor && editor->visible_) editor->SetExecutable(text);
      break;
    case kAgentProject:
      if (text.empty()) { input_->RequestFocus(); return; }
      if (AgentSelected()) CurrentAgent()->Add(text);
      break;
    case kNewProfile:
    case kRename:
      if (text.empty()) { input_->RequestFocus(); return; }
      Run(editing_ == kNewProfile ? "profile.create" : "profile.rename", Param("name", text));
      break;
    case kDelete: Run("profile.delete", Param("confirmedId", connection->profile)); break;
    case kClear: Run("history.clear", Object()); break;
    case kExitConfirm:
    case kProviderConfirm:
    case kPermission: if (auto answer = std::exchange(permission_, {})) answer(true); break;
    default: break;
  }
  DismissEdit();
}
void Window::DismissEdit() {
  if (!editing_) return;
  if (auto answer = std::exchange(permission_, {})) answer(false);
  provider_field_.clear();
  provider_editor_.reset();
  editing_ = 0;
  edit_->SetVisible(false);
  window_->Layout();
}
void Window::Fullscreen(bool enabled) {
  if (!window_ || closing_) return;
  if (enabled) DismissEdit();
  strip_->SetVisible(!enabled);
  bar_->SetVisible(!enabled);
  window_->SetFullscreen(enabled);
  window_->Layout();
}

// One set of host-owned actions for the fallback menu and the inline document.
// Callbacks capture the actual object. A link can never supply a URL or ID.
std::vector<Window::SettingsItem> Window::ManagementItems(int command, bool embedded) {
  std::vector<SettingsItem> items;
  using Role = SettingsItem::Role;
  auto add = [&](std::string title, std::function<void()> run = {}, std::string detail = {},
                 Role role = Role::Action, bool active = false) {
    items.push_back({std::move(title), std::move(run), std::move(detail), role, active});
  };
  auto separate = [&] { add({}, {}, {}, Role::Separator); };
  auto action = [&](const std::string& text, int id) {
    add(text, [this, embedded, id] {
      if (!embedded) Action(id);
      else if (id == kClear) {
        if (CommonUI::Confirm("このプロフィールの閲覧履歴をすべて削除しますか？"))
          Run("history.clear", Object());
      } else OpenSettings(id);
    });
  };
  if (command == kBookmarks || command == kFavorites || command == kHistory) {
    const bool history = command == kHistory;
    auto links = state_->GetList(history ? "history" : command == kBookmarks ? "bookmarks" : "launcherItems");
    for (size_t i = 0; links && i < links->GetSize(); ++i) {
      auto item = links->GetDictionary(history ? links->GetSize() - i - 1 : i);
      auto url = Text(item, "url");
      if (!WebURL(url)) continue;
      auto name = Text(item, "title");
      add(Short(name.empty() ? url : name, embedded ? 160 : 55), [this, url] { OpenTab(url); },
          embedded && !name.empty() ? url : "", Role::Link);
    }
    if (history && !items.empty()) {
      separate();
      action("履歴を削除…", kClear);
    }
  } else if (command == kRemoteTabs) {
    auto cloud = state_->GetDictionary("cloud");
    if (!cloud || !cloud->GetBool("enabled")) return {};
    Each(cloud->GetList("groups"), [&](Dict group) {
      add(Short(Text(group, "deviceName")));
      Each(group->GetList("tabs"), [&](Dict tab) {
        const auto url = Text(tab, "url");
        if (!WebURL(url)) return;
        auto title = Text(tab, "title");
        add(Short(title.empty() ? url : title, 60), [this, url] { OpenTab(url); },
            embedded && !title.empty() ? url : "", Role::Link, tab->GetBool("selected"));
      });
    });
  } else if (command == kDeviceFiles) {
    auto cloud = state_->GetDictionary("cloud");
    if (!cloud || !cloud->GetBool("enabled") || !cloud->GetBool("canShareFiles")) return {};
    auto devices = cloud->GetDictionary("devices");
    if (!devices) return {};
    const bool sharing = devices->GetBool("enabled");
    add("外部操作（ファイル・エージェント）  ·  LAN / VPN");
    auto grants = devices->GetList("grants");
    if (grants && grants->GetSize()) {
      add("外部操作の許可をすべて取り消す", [this] { Run("cloud.stopSharing", Object()); });
    }
    if (cloud->GetBool("deviceIssue")) add("端末情報を同期できません。同期先を確認してください");
    if (cloud->GetBool("busy")) {
      add("同期が終わってからもう一度開いてください");
    } else {
      add(sharing ? "外部操作をオフにする" : "外部操作をオンにする…",
          [this] { Run("cloud.devices", Object()); });
      if (sharing) {
        add("この端末の確認コード  ·  " + Text(devices, "code"));
        add("今すぐ同期", [this] { Run("cloud.now", Object()); });
        auto peers = devices->GetList("peers");
        if (!peers || !peers->GetSize()) add("スマートフォンやタブレットでも共有をオンにして同期してください");
        Each(peers, [&](Dict peer) {
          separate();
          const auto id = Text(peer, "id");
          add(Short(Text(peer, "name")) + "  ·  " + id);
          bool trusted = false;
          Each(grants, [&](Dict grant) {
            if (Text(grant, "peer") == id && grant->GetBool("trusted")) trusted = true;
          });
          if (trusted) {
            add("自分の端末  ·  ホームの読み書きとエージェント  ·  次回も有効");
          } else {
            add("自分の端末として登録…  ·  ホームの読み書きとエージェント",
                [this, id] { Run("cloud.trust", Param("id", id)); });
          }
          add("一時共有  ·  フォルダを選択…  ·  読み取りのみ",
              [this, id] { Run("cloud.share", Param("id", id)); });
          add("一時共有  ·  フォルダを選択…  ·  読み書き",
              [this, id] { Run("cloud.shareWritable", Param("id", id)); });
          if (!trusted) {
            add("一時共有  ·  ホーム全体…  ·  読み取りのみ",
                [this, id] { Run("cloud.shareHome", Param("id", id)); });
            add("一時共有  ·  ホーム全体…  ·  読み書き",
                [this, id] { Run("cloud.shareWritableHome", Param("id", id)); });
          }
          size_t permissions = 0;
          Each(grants, [&](Dict grant) {
            if (Text(grant, "peer") != id) return;
            ++permissions;
            const std::string label = grant->GetBool("home") ? "ホームフォルダ全体" : Short(Text(grant, "name"));
            const auto access = grant->GetBool("writable") ? "  ·  読み書き" : "  ·  読み取りのみ";
            const auto revoke = grant->GetBool("trusted") ? "登録を解除  ·  " : "許可を取り消す  ·  ";
            add(revoke + label + access,
                [this, token = Text(grant, "id")] { Run("cloud.revoke", Param("id", token)); });
          });
          if (permissions > 1) add("ほかの許可に含まれる項目には引き続きアクセスできます");
          if (permissions > 1) add("この端末のアクセスをすべて解除",
              [this, id] { Run("cloud.forget", Param("id", id)); });
        });
      }
    }
  } else if (command == kSyncCategories) {
    auto cloud = state_->GetDictionary("cloud");
    if (!cloud) return {};
    add("通常のプロフィール名と外観は常に同期します");
    Each(cloud->GetList("sections"), [&](Dict category) {
      add(Text(category, "name"), [this, id = Text(category, "id")] { Run("cloud.select", Param("id", id)); },
          {}, Role::Toggle, category->GetBool("selected"));
    });
  } else if (command == kSync) {
    auto cloud = state_->GetDictionary("cloud");
    if (!cloud) return {};
    const bool enabled = cloud->GetBool("enabled");
    const bool busy = cloud->GetBool("busy");
    auto folders = cloud->GetList("folders");
    add("クラウド同期  ·  " + Text(cloud, "status"));
    if (enabled) {
      action("ほかの端末のタブ", kRemoteTabs);
      if (cloud->GetBool("canShareFiles")) action("外部操作（ファイル・エージェント）", kDeviceFiles);
      else add("モバイル端末へのファイル共有は管理 PC で設定してください");
    }
    if (!busy) {
      if (enabled || (folders && folders->GetSize())) {
        add(enabled ? "同期をオフにする" : "同期をオンにする…",
            [this, enabled] { Run(enabled ? "cloud.disable" : "cloud.enable", Object()); });
      }
      if (enabled) add("今すぐ同期", [this] { Run("cloud.now", Object()); });
      separate();
      add("同期フォルダを追加…", [this] { Run("cloud.folder", Object()); });
      Each(folders, [&](Dict folder) {
        auto issue = Text(folder, "issue");
        if (!issue.empty()) add(Short(Text(folder, "name")) + "  ·  " + issue);
        add("同期先から外す  ·  " + Short(Text(folder, "name")),
            [this, id = Text(folder, "id")] { Run("cloud.remove", Param("id", id)); });
      });
      action("同期する項目", kSyncCategories);
    }
    if (!busy || cloud->GetBool("canEditLinks")) {
      auto links = cloud->GetDictionary("links");
      if (!busy && !enabled && links && cloud->GetBool("canJoin")) {
        add("別の PC に参加する…", [this] { Run("cloud.pair", Object()); });
      }
      if (cloud->GetBool("hasKey") && links) {
        separate();
        if (!busy && !enabled) {
          add("端末ごとの同期キーを確認", [this] { Run("cloud.viewLinks", Object()); });
        }
        if (auto client = links->GetDictionary("client")) {
          const auto status = Text(client, "status");
          if (status == "revoked") add("キーが削除されました。管理 PC で新しい QRコードを発行してください");
          else if (status == "rejected") add("登録申請が拒否されました。管理 PC で新しい QRコードを発行してください");
          else if (status == "expired") add("登録期限が切れました。管理 PC で新しい QRコードを発行してください");
          else add((status == "approved" ? "承認済み  ·  " : "PC の承認待ち  ·  ") + Text(client, "code"));
        } else if (auto pending = links->GetDictionary("pending")) {
          const auto id = Text(pending, "id");
          add("登録申請  ·  " + Short(Text(pending, "name")) + "  ·  " + Text(pending, "code"));
          add("確認コードを照合して承認…", [this, id] { Run("cloud.approveDevice", Param("id", id)); });
          add("登録申請を拒否…", [this, id] { Run("cloud.rejectDevice", Param("id", id)); });
        } else {
          if (links->GetType("expires") != VTYPE_NULL) {
            add("申請待ちの登録コードを無効にする…", [this] { Run("cloud.cancelCode", Object()); });
          }
          if (!busy && enabled) {
            add("QRコードを表示…", [this] { Run("cloud.showQR", Object()); });
            add("手入力用の登録コードを表示…", [this] { Run("cloud.show", Object()); });
          }
        }
        Each(links->GetList("devices"), [&](Dict device) {
          add("キーを削除  ·  " + Short(Text(device, "name")) + "  ·  " + Text(device, "code") + "…",
              [this, id = Text(device, "id")] { Run("cloud.removeKey", Param("id", id)); });
        });
      }
    }
    if (!busy) {
      if (auto package = cloud->GetDictionary("home")) {
        if (cloud->GetBool("approved")) add("標準のホームに戻す", [this] { Run("cloud.reset", Object()); });
        else add("ホームを確認して適用  ·  " + Short(Text(package, "name")),
                 [this, v = Text(package, "version")] { Run("cloud.approve", Param("version", v)); });
      }
    }
  } else if (command == kDownloads) {
    auto downloads = state_->GetList("downloads");
    for (size_t i = downloads ? downloads->GetSize() : 0; i > 0; --i) {
      auto item = downloads->GetDictionary(i - 1);
      const auto state = Text(item, "state");
      const char* title = state == "completed" ? "完了" : state == "failed" ? "失敗" :
                          state == "cancelled" ? "中止" : "保存中";
      add(Short(Text(item, "suggestedFilename")) + "   ·   " + title);
    }
  } else if (command == kRules) {
    if (embedded) {
      const bool active = state_->GetBool("defaultExternal");
      add("外部リンクをこのプロフィールで開く", [this, active] {
        auto p = Object();
        p->SetBool("enabled", !active);
        Run("profile.default", p);
      }, "オフにすると開くたびにプロフィールを選べます。", Role::Toggle, active);
    }
    auto page = Current();
    if (page && !page->files.active() && !AgentSelected() && WebURL(page->url)) {
      add("このホストを現在のプロフィールで開く", [this, url = page->url] {
        Run("rule.add", Param("url", url));
      }, embedded ? page->url : "");
    }
    Each(state_->GetList("urlRules"), [&](Dict item) {
      auto host = item->GetDictionary("pattern")->GetDictionary("host");
      if (!host) return;
      const auto name = Text(host, "_0");
      add("削除  ·  " + name, [this, id = Text(item, "id"), embedded, name] {
        if (embedded && !CommonUI::Confirm(name + " の振り分けルールを削除しますか？")) return;
        Run("rule.delete", Param("id", id));
      });
    });
  }
  return items;
}

void Window::Menu(int command) {
  if (!state_ || !window_ || closing_) return;
  menu_ = CefMenuModel::CreateMenuModel(this);
  commands_.clear();
  int next = MENU_ID_USER_FIRST;
  auto add = [&](std::string text, std::function<void()> run = {}) {
    if (next > MENU_ID_USER_LAST) return;
    const int index = next++;
    menu_->AddItem(index, text);
    if (run) commands_.emplace(index, std::move(run));
    else menu_->SetEnabled(index, false);
  };
  auto action = [&](const std::string& text, int id) {
    add(text, [this, id] { Action(id); });
  };
  std::map<std::pair<std::string, bool>, size_t> counts;
  if (command == kChoose || command == kProfile) {
    Each(state_->GetList("profiles"), [&](Dict item) {
      ++counts[{Text(item, "name"), item->GetBool("isEphemeral")}];
    });
  }
  auto profile_label = [&](Dict item) {
    const auto name = Text(item, "name");
    auto label = Short(name);
    if (counts[{name, item->GetBool("isEphemeral")}] > 1) {
      auto id = Text(item, "id").substr(0, 8);
      for (auto& c : id) if (c >= 'a' && c <= 'f') c -= 'a' - 'A';
      label += "  ·  " + id;
    }
    return label;
  };
  Ref<CefView> anchor = menu_button_;
  if (command == kSettings) {
    if (settings_->IsVisible()) anchor = settings_;
    const auto enabled = state_->GetBool("showHiddenFiles");
    const auto toggle = next++;
    menu_->AddCheckItem(toggle, "隠しファイルを表示");
    menu_->SetChecked(toggle, enabled);
    commands_[toggle] = [this, enabled] {
      auto p = Object();
      p->SetBool("enabled", !enabled);
      connection->Call("files.showHidden", p);
    };
  } else if (command == kChoose) {
    anchor = incoming_;
    auto request = Text(state_->GetDictionary("pending"), "id");
    if (request.empty()) return;
    auto allowed = state_->GetDictionary("pending")->GetList("availableProfileIDs");
    Each(state_->GetList("profiles"), [&](Dict item) {
      auto target = Text(item, "id");
      if (item->GetBool("isEphemeral") || !allowed) return;
      for (size_t i = 0; i < allowed->GetSize(); ++i) {
        if (allowed->GetString(i) != target) continue;
        add(profile_label(item), [this, request, target] {
          auto params = Param("id", request);
          params->SetString("target", target);
          Run("route.choose", params);
        });
        break;
      }
    });
    menu_->AddSeparator();
    add("キャンセル", [this, request] { Run("route.cancel", Param("id", request)); });
  } else if (command == kProfile) {
    anchor = profile_;
    size_t regular = 0;
    Each(state_->GetList("profiles"), [&](Dict item) {
      const auto id = Text(item, "id");
      const bool own = id == connection->profile;
      const bool temporary = item->GetBool("isEphemeral");
      if (!temporary) ++regular;
      add((own ? "✓  " : "    ") + profile_label(item) + (temporary ? "  ·  非公開" : ""),
          [this, id] { Run("profile.show", Param("target", id)); });
    });
    menu_->AddSeparator();
    action("プロフィールを作成…", kNewProfile);
    action("プライベートで開く", kPrivate);
    action("プロフィール名を変更…", kRename);
    if (!connection->ephemeral) {
      const bool active = state_->GetBool("defaultExternal");
      add(active ? "外部リンクを開くたびに選択" : "外部リンクをこのプロフィールで開く", [this, active] {
        auto params = Object();
        params->SetBool("enabled", !active);
        Run("profile.default", params);
      });
    }
    if (connection->ephemeral || regular > 1) action("このプロフィールを削除…", kDelete);
  } else if (command == kTabs) {
    anchor = tabs_;
    Each(state_->GetList("tabs"), [&](Dict item) {
      const auto id = Text(item, "id");
      auto name = Text(item, "title");
      if (name.empty()) name = Text(item, "url");
      if (auto p = pages_.find(id); p != pages_.end() && p->second->files.active()) name = p->second->files.title;
      if (auto it = agent_tabs_.find(id); it != agent_tabs_.end()) name = it->second->Title();
      add((id == selected_ ? "✓  " : "    ") + Short(name), [this, id] { Select(id); });
    });
    menu_->AddSeparator();
    action("新しいタブ    Ctrl+T", kNewTab);
    if (!connection->ephemeral) action("エージェント    Ctrl+Shift+J", kAgents);
    action("このタブを閉じる    Ctrl+W", kCloseTab);
  } else if (SectionFor(command)) {
    for (auto& item : ManagementItems(command, false)) {
      if (item.role == SettingsItem::Role::Separator) menu_->AddSeparator();
      else if (item.role == SettingsItem::Role::Toggle) {
        const auto id = next++;
        menu_->AddCheckItem(id, item.title);
        menu_->SetChecked(id, item.active);
        commands_[id] = std::move(item.run);
      } else add((item.active ? "●  " : "") + item.title, std::move(item.run));
    }
  } else {
    action("新しいタブ    Ctrl+T", kNewTab);
    if (!connection->ephemeral) action("エージェント    Ctrl+Shift+J", kAgents);
    action("プライベートで開く    Ctrl+Shift+N", kPrivate);
    action("プロフィール", kProfile);
    menu_->AddSeparator();
    action("お気に入り", kFavorites);
    action("ブックマーク", kBookmarks);
    if (auto page = Current(); page && !page->files.active() && WebURL(page->url)) action("ブックマークに追加・解除    Ctrl+D", kBookmark);
    if (!connection->ephemeral) action("クラウド同期    Ctrl+Shift+S", kSync);
    action("履歴    Ctrl+H", kHistory);
    action("ダウンロード    Ctrl+J", kDownloads);
    if (!connection->ephemeral) action("URL の振り分け", kRules);
    action("ローカルファイルの設定", kSettings);
    if (!connection->ephemeral) action("エージェントハーネス", kProviders);
    menu_->AddSeparator();
    action("全画面表示    F11", kFullscreen);
    action("ウィンドウを閉じる", kQuit);
  }
  if (!menu_->GetCount()) add("項目はありません");
  if (!anchor || !anchor->IsValid()) return;
  auto bounds = anchor->GetBoundsInScreen();
  const bool left = command == kProfile || command == kChoose;
  window_->ShowMenu(menu_, CefPoint(bounds.x + (left ? 0 : bounds.width), bounds.y + bounds.height),
                    left ? CEF_MENU_ANCHOR_TOPLEFT : CEF_MENU_ANCHOR_TOPRIGHT);
}

void Window::ExecuteCommand(Ref<CefMenuModel> model, int command, cef_event_flags_t) {
  auto it = commands_.find(command);
  // CEF may return a new C++ wrapper for the same native menu.
  if (it == commands_.end() || !model || model->GetIndexOf(command) < 0) return;
  // Wait for the native menu's nested loop to exit before opening another view.
  OnUI([self = Ref<Window>(this), run = it->second] { if (!self->closing_) run(); });
}

bool Window::CanClose(Ref<CefWindow>) {
  if (common_ && !forced_ && !quitting_) {
    DismissEdit();
    window_->Hide();
    common_->Activate();
    return false;
  }
  if (pages_.empty()) {
    settings_tabs_.clear();
    closing_ = true;
    SyncHome(nullptr);
    return home_children_ == 0;
  }
  if (!closing_) {
    closing_ = true;
    DismissEdit();
    CloseNext();
  }
  return false;
}

void Window::CloseNext() {
  if (pages_.empty()) { if (window_) window_->Close(); return; }
  // One unload prompt at a time, preserving the saved tab strip on exit.
  auto page = Current();
  if (!page) page = pages_.begin()->second;
  page->Close(forced_);
}

void Window::ConfirmExit(std::function<void(bool)> answer) {
  if (forced_) { answer(true); return; }
  if (window_->IsFullscreen()) Fullscreen(false);
  const auto prompt = "保存されていない変更が失われる可能性があります。閉じますか？";
  if (common_) {
    const bool accepted = CommonUI::Confirm(prompt);
    if (!accepted && !forced_) {
      closing_ = quitting_ = false;
      CommonUI::Finish(false);
      Refresh();
    }
    answer(accepted || forced_);
    return;
  }
  Ask(prompt, "", kExitConfirm);
  permission_ = [self = Ref<Window>(this), answer = std::move(answer)](bool accepted) {
    if (!accepted && !self->forced_) {
      self->closing_ = false;
      self->Refresh();
    }
    answer(accepted || self->forced_);
  };
}

void Window::RemoveView(const std::string& id) {
  auto it = pages_.find(id);
  if (it == pages_.end()) return;
  DropSettings(id);
  DropAgent(id);
  RemoveLocalView(it->second);
  if (common_) common_->Release(id);
  auto view = std::exchange(it->second->view, nullptr);
  if (view && view->IsValid() && view->IsAttached()) panel_->RemoveChildView(view);
}

void Window::Closed(const std::string& id) {
  auto it = pages_.find(id);
  if (it == pages_.end()) return;
  DropSettings(id);
  DropAgent(id);
  RemoveLocalView(it->second);
  auto view = it->second->view;
  pages_.erase(it);
  const auto tab = id;
  OnUI([self = Ref<Window>(this), view, tab] {
    if (!self->window_) return;
    if (self->common_) self->common_->Release(tab);
    if (view && view->IsValid() && view->IsAttached()) self->panel_->RemoveChildView(view);
    if (self->closing_) {
      self->CloseNext();
    } else {
      self->Run("tab.close", Param("tabId", tab));
    }
  });
}

void Window::OnWindowDestroyed(Ref<CefWindow>) {
  closing_ = true;
  if (auto answer = std::exchange(permission_, {})) answer(false);
  for (auto& entry : pages_) entry.second->DisconnectPage();
  pages_.clear();
  commands_.clear();
  connection->Stop();
  state_ = nullptr;
  custom_home_ = nullptr;
  desktop_home_ = nullptr;
  home_context_ = nullptr;
  files_context_ = nullptr;
  agent_tabs_.clear();
  settings_tabs_.clear();
  agent_context_ = nullptr;
  prompt_ = nullptr;
  send_ = nullptr;
  composer_ = nullptr;
  context_ = nullptr;
  menu_ = nullptr;
  address_ = nullptr;
  input_ = nullptr;
  up_ = back_ = forward_ = reload_ = star_ = settings_ = profile_ = menu_button_ = nullptr;
  tabs_ = status_ = incoming_ = edit_title_ = confirm_ = nullptr;
  strip_ = bar_ = panel_ = home_ = edit_ = nullptr;
  window_ = nullptr;
  if (common_) {
    common_.reset();
    CommonUI::Finish(true);
  } else CefQuitMessageLoop();
}
}  // namespace gargantua
