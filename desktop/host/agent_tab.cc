#include "agent_tab.h"
#include "common_ui.h"
#include "static_view.h"

#include <algorithm>
#include <utility>

namespace gargantua {
std::string AgentTab::Escape(const std::string& text) { return EscapeText(text); }
namespace {
constexpr auto kRoot = "https://agents.gargantua.invalid/";

Dict Action(const std::string& kind, const std::string& session = {}) {
  auto action = Object();
  action->SetString("kind", kind);
  if (!session.empty()) action->SetString("session", session);
  return action;
}
void ReplaceText(Ref<CefTextfield> field, const std::string& value) {
  if (value.empty()) {
    field->SelectAll(false);
    field->ExecuteCommand(CEF_TFC_DELETE);
  } else field->SetText(value);
  field->ClearEditHistory();
}
template <class F>
void Each(List values, F f) {
  if (!values) return;
  for (size_t i = 0; i < values->GetSize(); ++i) {
    if (auto item = values->GetDictionary(i)) f(item);
  }
}
}  // namespace

AgentTab::AgentTab(Window* owner, std::string tab, bool settings)
    : id(std::move(tab)), owner_(owner), files_(Object()), settings_(settings) {}
AgentTab::AgentTab(Window* owner)
    : id("settings"), owner_(owner), settings_(true), inline_editor_(true),
      visible_(true) {}
AgentTab::~AgentTab() = default;

void AgentTab::Start() {
  if (started_) return;
  started_ = true;
  if (owner_->common_) { Reload(); return; }
  static const unsigned char codex[] = {
#include "provider_codex.inc"
  }, grok[] = {
#include "provider_grok.inc"
  }, opencode[] = {
#include "provider_opencode.inc"
  }, groq[] = {
#include "provider_groq.inc"
  }, openrouter[] = {
#include "provider_openrouter.inc"
  }, chip[] = {
#include "provider_chip.inc"
  };
  files_->SetBinary("codex.png", CefBinaryValue::Create(codex, sizeof codex));
  files_->SetBinary("grok.png", CefBinaryValue::Create(grok, sizeof grok));
  files_->SetBinary("opencode.png", CefBinaryValue::Create(opencode, sizeof opencode));
  files_->SetBinary("groq.png", CefBinaryValue::Create(groq, sizeof groq));
  files_->SetBinary("chip.png", CefBinaryValue::Create(chip, sizeof chip));
  files_->SetBinary("openrouter.png", CefBinaryValue::Create(openrouter, sizeof openrouter));
  Display();
  Reload();
}

void AgentTab::DropView() {
  ++generation_;
  if (view && view->IsValid() && view->IsAttached()) owner_->panel_->RemoveChildView(view);
  view = nullptr;
}

void AgentTab::Show(bool visible) {
  if (view && view->IsValid()) view->SetVisible(visible);
  if (visible_ && !visible) {
    draft_ = owner_->prompt_->GetText().ToString();
    owner_->composer_->SetVisible(false);
  }
  const bool entered = !visible_ && visible;
  if (entered) ReplaceText(owner_->prompt_, draft_);
  visible_ = visible;
  UpdateControls();
  if (entered && started_ && !busy_) Reload();
}

void AgentTab::UpdateControls() {
  if (!visible_ || inline_editor_) return;
  owner_->composer_->SetVisible(!settings_ && !project_.empty());
  const auto hint = ProviderName() + " にメッセージを送る";
  owner_->prompt_->SetPlaceholderText(hint);
  owner_->prompt_->SetAccessibleName(hint);
  const std::string action = observing_ ? "実行中" : turn_.empty() ? "送信" : "停止";
  owner_->send_->SetText(action);
  owner_->send_->SetAccessibleName(action);
  owner_->send_->SetTooltipText(action);
  owner_->send_->SetEnabled(!busy_ && !observing_ && (!turn_.empty() || (error_.empty() && !NeedsModel())));
  if (owner_->window_) owner_->window_->Layout();
  if (owner_->common_ && visible_) owner_->PublishDesktop();
}

std::string AgentTab::DesktopKey(const std::string& project, const std::string& session) const {
  return provider_ + (session.empty() ? "/project/" + project : "/session/" + session);
}

// The UI gets display text and session references. Approvals, login and
// key entry stay in trusted prompts. Settings are rendered by Tauri.
Dict AgentTab::Desktop() const {
  auto state = Object();
  auto items = CefListValue::Create();
  auto messages = CefListValue::Create();
  std::string title = Title();
  auto add = [&](const std::string& key, const std::string& label, const std::string& kind) {
    auto item = Object();
    item->SetString("id", key);
    item->SetString("title", label);
    item->SetString("kind", kind);
    items->SetDictionary(items->GetSize(), item);
  };
  for (const auto& project : projects_) {
    if (hidden_.contains(project.id)) continue;
    add(DesktopKey(project.id, {}), project.name, "project");
    if (project.id == project_) title = project.name;
    for (const auto& chat : project.sessions) {
      if (hidden_.contains("s-" + chat.id)) continue;
      add(DesktopKey(project.id, chat.id), chat.title, "conversation");
      if (chat.id == session_) title = chat.title;
    }
  }
  for (const auto* list : {&history_, &messages_}) {
    for (const auto& message : *list) {
      auto item = Object();
      item->SetString("role", message.role);
      item->SetString("text", message.text);
      messages->SetDictionary(messages->GetSize(), item);
    }
  }
  state->SetList("items", items);
  state->SetList("messages", messages);
  state->SetString("title", title);
  state->SetString("session", DesktopKey(project_, session_));
  state->SetString("draftSession", DesktopKey(project_, {}));
  auto choices = CefListValue::Create();
  for (const auto* provider : providers) {
    auto option = Object();
    option->SetString("id", provider);
    option->SetString("title", Name(provider));
    choices->SetDictionary(choices->GetSize(), option);
  }
  state->SetList("providers", choices);
  state->SetString("provider", provider_);
  const bool idle = !settings_ && !busy_ && !observing_ && turn_.empty() && approval_.empty();
  state->SetBool("canChooseProvider", idle);
  state->SetBool("canLoadMore", idle && !cursor_.empty());
  state->SetBool("canLoadEarlier", idle && !session_.empty() && !before_.empty() && history_.size() + messages_.size() < 600);
  state->SetBool("canReviewApproval", !settings_ && !busy_ && !observing_ && !approval_.empty());
  const bool ready = !settings_ && !busy_ && !observing_ && !project_.empty();
  auto models = CefListValue::Create();
  if (!models_.empty()) {
    const auto& current = session_.empty() ? default_model_ : model_;
    std::string initial = OpenCode() ? "モデルを選択" : "既定のモデル";
    if (!current.empty()) initial = "変更しない（" + current + "）";
    auto option = Object();
    option->SetString("id", "");
    option->SetString("title", initial);
    models->SetDictionary(0, option);
    for (const auto& model : models_) {
      auto choice = Object();
      choice->SetString("id", model.id);
      choice->SetString("title", model.name);
      choice->SetString("provider", model.provider_name);
      models->SetDictionary(models->GetSize(), choice);
    }
  }
  state->SetList("models", models);
  state->SetString("model", selected_model_);
  state->SetBool("canChooseModel", idle && !models_.empty());
  state->SetBool("canSend", ready && turn_.empty() && error_.empty() && !NeedsModel());
  state->SetBool("canStop", ready && !turn_.empty());
  state->SetString("status", !approval_.empty() ? "承認待ちの操作があります。" :
      !error_.empty() ? error_ : settings_ ? "「エージェント設定」でプロバイダーを設定してください。" :
      busy_ ? "読み込み中…" : !turn_.empty() ? "実行中" : project_.empty() ?
      "プロジェクトを選択するか、「エージェント設定」から追加してください。" :
      NeedsModel() ? "送信するモデルを選択してください。" : ProviderName());
  return state;
}

void AgentTab::DesktopAction(Dict event) {
  const auto kind = Text(event, "kind");
  const auto key = Text(event, "id");
  if (!visible_) return;
  if (Text(event, "session") != DesktopKey(project_, session_) || busy_) return;
  if (kind == "reviewApproval") {
    if (settings_ || observing_ || approval_.empty()) return;
    const auto pending = approval_;
    const bool allowed = CommonUI::Confirm(ProviderName() + " からの確認\n\n" + description_ + "\n\n今回のみ許可しますか？");
    if (visible_ && owner_->AgentSelected() && approval_ == pending)
      Follow({allowed ? "accept" : "decline", {}, pending});
    return;
  }
  if (kind == "refreshAgent") { Reload(); return; }
  if (settings_) { Mode(false); return; }
  if (kind == "chooseProvider") {
    if (Desktop()->GetBool("canChooseProvider")) SwitchProvider(key);
  } else if (kind == "loadMore") {
    if (Desktop()->GetBool("canLoadMore")) ListProjects(true);
  } else if (kind == "loadEarlier") {
    if (Desktop()->GetBool("canLoadEarlier")) Read(true);
  } else if (kind == "chooseModel") {
    if (!Desktop()->GetBool("canChooseModel")) return;
    if (!key.empty() && std::none_of(models_.begin(), models_.end(),
          [&](const auto& model) { return model.id == key; })) return;
    selected_model_ = key;
    Display();
  } else if (kind == "send" || kind == "stop") {
    auto state = Desktop();
    if (kind == "send" && state->GetBool("canSend")) {
      ReplaceText(owner_->prompt_, Text(event, "value"));
      Submit(false);
    } else if (kind == "stop" && state->GetBool("canStop")) Submit(true);
  } else if (kind == "newConversation") {
    if (!project_.empty()) { Choose(project_, {}); Display(); }
    else owner_->OpenProviderSettings();
  } else if (kind == "conversation") {
    for (const auto& project : projects_) {
      if (hidden_.contains(project.id)) continue;
      if (key == DesktopKey(project.id, {})) {
        Choose(project.id, {});
        Display();
        return;
      }
      for (const auto& chat : project.sessions) {
        if (DesktopKey(project.id, chat.id) == key && !hidden_.contains("s-" + chat.id)) {
          Choose(project.id, chat.id);
          return;
        }
      }
    }
  }
}

// A delayed reply is scoped to this tab and operation. No request here runs
// in a renderer process, including the isolated static transcript view.
void AgentTab::Call(const std::string& name, Dict params, Done callback, int wait) {
  // Release orphaned poll tickets when changing the selection, even if
  // the start reply arrives after closing the tab. The turn itself continues.
  auto discard = [connection = std::weak_ptr(owner_->connection), start = name == "harness.start" || name == "harness.setup",
                  ticket = Text(params, "ticket")](Dict reply) {
    auto pending = start && reply ? Text(reply, "ticket") : ticket;
    auto client = connection.lock();
    if (!client || pending.empty()) return;
    auto cancel = Object();
    cancel->SetString("ticket", pending);
    client->Call("harness.cancel", cancel);
  };
  auto weak = weak_from_this();
  OnUI([weak, name, params, callback = std::move(callback), generation = generation_, discard] {
    auto self = weak.lock();
    if (!self || self->owner_->Exiting() || generation != self->generation_) return discard(nullptr);
    self->owner_->connection->Call(name, params, [weak, callback, generation, discard](Dict reply) {
      auto tab = weak.lock();
      if (!tab || tab->owner_->Exiting() || generation != tab->generation_) return discard(reply);
      if (reply->HasKey("failure")) tab->Error(Text(reply, "failure"));
      else callback(*tab, reply);
    });
  }, wait);
}

void AgentTab::Request(Dict action, Done callback, bool observe) {
  if (!observe) {
    ++generation_;
    busy_ = true;
    error_.clear();
    UpdateControls();
  }
  auto request = Object();
  request->SetString("provider", provider_);
  request->SetDictionary("action", action);
  auto params = Object();
  params->SetDictionary("request", request);
  Call("harness.start", params, [callback = std::move(callback), observe](AgentTab& tab, Dict start) {
    const auto ticket = Text(start, "ticket");
    if (ticket.empty()) tab.Error("unavailable");
    else tab.Poll(ticket, callback, observe);
  });
}

void AgentTab::Poll(const std::string& ticket, Done callback, bool observe) {
  auto params = Object();
  params->SetString("ticket", ticket);
  Call("harness.poll", params, [ticket, callback = std::move(callback), observe](AgentTab& tab, Dict poll) {
    auto result = poll->GetDictionary("result");
    if (!result) {
      tab.Poll(ticket, callback, observe);
      return;
    }
    tab.busy_ = false;
    const auto error = Text(result, "error");
    if (!error.empty()) tab.Error(error);
    else if (observe && tab.last_chat_ && tab.last_chat_->IsEqual(result)) tab.Watch();
    else callback(tab, result);
  }, 50);
}

void AgentTab::Watch() {
  if (turn_.empty() || !visible_ || busy_) return;
  OnUI([weak = weak_from_this(), generation = generation_] {
    auto tab = weak.lock();
    if (!tab || tab->owner_->Exiting() || !tab->visible_ || tab->busy_ ||
        generation != tab->generation_ || tab->turn_.empty()) return;
    tab->Request(Action("read", tab->session_), [](AgentTab& self, Dict latest) {
      self.Receive(latest);
    }, true);
  }, 650);
}

void AgentTab::Error(const std::string& code) {
  busy_ = false;
  pending_text_.clear();
  setup_operation_.clear();
  // Settings are global. A different window may have disabled this
  // harness since we last displayed its transcript and approval controls.
  if (!settings_ && (code == "disabled" || code == "signIn" || code == "notInstalled" || code == "denied")) {
    ClearWorkspace();
  }
  if (code == "notInstalled") error_ = ProviderName() + " が見つかりません。ハーネス設定からインストールしてください。";
  else if (code == "disabled") error_ = "ハーネス設定で " + ProviderName() + " をオンにしてください。";
  else if (code == "signIn") error_ = "この PC で " + ProviderName() +
      (OpenCode() ? " の接続先を確認してください。" : " にログインしてください。");
  else if (code == "invalidModel") {
    selected_model_.clear();
    error_ = "選んだモデルや設定を利用できません。再読み込みするか、ハーネス設定を確認してください。";
  } else if (settings_ && (code == "InvalidRequest" || code == "InvalidParams"))
    error_ = "ハーネスの設定値を確認してください。";
  else if (code == "invalidProject" || code == "InvalidRequest" || code == "InvalidParams")
    error_ = "プロジェクトフォルダの絶対パスを確認してください。";
  else if (code == "stale") error_ = "セッションが変更されました。一覧を更新してください。";
  else if (code == "denied") error_ = "この操作は許可されていません。";
  else if (code == "unconfirmed") error_ = "送信結果を確認できません。再送する前に履歴を更新してください。";
  else if (code == "unsupported") error_ = ProviderName() + " を更新してください。";
  else if (code == "busy" || code == "Busy") error_ = "処理中です。少し待ってからもう一度お試しください。";
  else error_ = ProviderName() + " に接続できません。インストールとログインの状態を確認してください。";
  Display();
}

void AgentTab::Settings(Dict options, bool load) {
  ++generation_;
  busy_ = true;
  UpdateControls();
  options->SetString("provider", provider_);
  Call("harness.visibility", options, [load](AgentTab& tab, Dict result) {
    tab.busy_ = false;
    tab.shared_ = result->GetBool("shared");
    tab.hidden_.clear();
    if (auto hidden = result->GetList("hidden")) {
      for (size_t i = 0; i < hidden->GetSize(); ++i) tab.hidden_.insert(hidden->GetString(i).ToString());
    }
    if (tab.hidden_.contains(tab.project_) || tab.hidden_.contains("s-" + tab.session_)) tab.Choose("", "");
    if (load) tab.ListProjects(false);
    else {
      tab.Display();
      tab.Watch();
    }
  });
}

void AgentTab::Reload() {
  if (!started_ || busy_) return;
  if (settings_) Setup(providers[0], "check", true);
  else Settings(Object(), true);
}

void AgentTab::Add(const std::string& path) {
  if (busy_) return;
  if (path.size() > 4096) { Error("invalidProject"); return; }
  ++generation_;
  busy_ = true;
  auto options = Object();
  options->SetString("path", path);
  Call("harness.project", options, [](AgentTab& tab, Dict result) {
    tab.added_ = Text(result, "project");
    tab.managing_ = false;
    auto show = Object();
    show->SetString("item", tab.added_);
    show->SetBool("hidden", false);
    tab.Settings(show, true);
  });
}

void AgentTab::ListProjects(bool more) {
  auto action = Action("list");
  if (more && !cursor_.empty()) action->SetString("cursor", cursor_);
  Request(action, [more](AgentTab& tab, Dict list) {
    // A paginated refresh need not include the selected older session.
    std::vector<Project> previous;
    if (!more) {
      previous.swap(tab.projects_);
      tab.models_.clear();
      tab.default_model_ = Text(list, "defaultModel");
      Each(list->GetList("models"), [&](Dict item) {
        tab.models_.emplace_back(Text(item, "id"), item);
      });
      if (std::none_of(tab.models_.begin(), tab.models_.end(),
          [&](const auto& m) { return m.id == tab.selected_model_; })) tab.selected_model_.clear();
    }
    tab.cursor_ = Text(list, "cursor");
    Each(list->GetList("projects"), [&](Dict item) {
      const auto key = Text(item, "id");
      auto it = std::find_if(tab.projects_.begin(), tab.projects_.end(),
                             [&](const auto& project) { return project.id == key; });
      auto& group = it != tab.projects_.end() ? *it : tab.projects_.emplace_back(
          Project{key, Text(item, "name"), Text(item, "location"), {}});
      Each(item->GetList("sessions"), [&](Dict chat) {
        const auto session = Text(chat, "id");
        if (std::none_of(group.sessions.begin(), group.sessions.end(),
                         [&](const auto& s) { return s.id == session; })) {
          group.sessions.push_back({session, Text(chat, "title"), chat->GetBool("running")});
        }
      });
    });
    if (!more && !tab.cursor_.empty() && !tab.project_.empty()) {
      auto old = std::find_if(previous.begin(), previous.end(), [&](const auto& p) { return p.id == tab.project_; });
      if (old != previous.end()) {
        auto next = std::find_if(tab.projects_.begin(), tab.projects_.end(), [&](const auto& p) { return p.id == tab.project_; });
        if (next == tab.projects_.end()) {
          tab.projects_.push_back(Project{old->id, old->name, old->location, {}});
          next = tab.projects_.end() - 1;
        }
        for (const auto& session : old->sessions) {
          if (session.id == tab.session_ && std::none_of(next->sessions.begin(), next->sessions.end(),
              [&](const auto& s) { return s.id == session.id; })) next->sessions.push_back(session);
        }
      }
    }
    if (!tab.added_.empty()) tab.Choose(std::exchange(tab.added_, {}), "");
    if (!more && !tab.project_.empty()) {
      auto found = std::find_if(tab.projects_.begin(), tab.projects_.end(), [&](const auto& p) {
        return p.id == tab.project_ && (tab.session_.empty() || std::any_of(p.sessions.begin(), p.sessions.end(),
            [&](const auto& s) { return s.id == tab.session_; }));
      });
      if (found == tab.projects_.end()) tab.Choose("", "");
      else if (!tab.session_.empty()) { tab.Read(); return; }
    }
    tab.Display();
    tab.Watch();
  });
}

void AgentTab::Choose(const std::string& project, const std::string& session) {
  ++generation_;
  const auto key = session_.empty() ? project_ : session_;
  if (visible_) draft_ = owner_->prompt_->GetText().ToString();
  if (!key.empty()) drafts_[provider_ + "/" + key] = draft_;
  project_ = project;
  session_ = session;
  draft_ = drafts_[provider_ + "/" + (session.empty() ? project : session)];
  if (visible_) ReplaceText(owner_->prompt_, draft_);
  messages_.clear();
  history_.clear();
  before_.clear();
  model_.clear();
  selected_model_.clear();
  chat_filter_.clear();
  open_models_ = false;
  turn_.clear();
  approval_.clear();
  observing_ = false;
  description_.clear();
  error_.clear();
  last_chat_ = nullptr;
  collapsed_.erase(project_);
  if (!session_.empty()) Read();
  else if (!project_.empty() && visible_) {
    UpdateControls();
    owner_->prompt_->RequestFocus();
  }
}

void AgentTab::Read(bool earlier) {
  auto action = Action("read", session_);
  if (earlier) action->SetString("before", before_);
  Request(action, [earlier](AgentTab& tab, Dict result) { tab.Receive(result, earlier); });
}

void AgentTab::Receive(Dict result, bool earlier) {
  std::vector<Message> messages;
  Each(result->GetList("messages"), [&](Dict item) {
    messages.push_back({Text(item, "role"), Text(item, "text")});
  });
  if (earlier) history_.insert(history_.begin(), messages.begin(), messages.end());
  else {
    last_chat_ = result->Copy(false);
    messages_ = std::move(messages);
    turn_ = Text(result, "turn");
    observing_ = result->GetBool("observing");
    model_ = Text(result, "model");
    auto approval = result->GetDictionary("approval");
    approval_ = Text(approval, "id");
    description_ = Text(approval, "description");
    session_ = Text(result, "session");
    for (auto& p : projects_) {
      if (p.id != project_) continue;
      auto it = std::find_if(p.sessions.begin(), p.sessions.end(), [&](const auto& s) { return s.id == session_; });
      if (it == p.sessions.end()) {
        const auto cut = pending_text_.find_first_of("\r\n");
        p.sessions.insert(p.sessions.begin(), Chat{session_, pending_text_.substr(0, cut), !turn_.empty()});
      } else it->running = !turn_.empty();
    }
    if (!pending_text_.empty()) {
      if (draft_ == pending_text_) draft_.clear();
      if (visible_ && owner_->prompt_->GetText().ToString() == pending_text_) ReplaceText(owner_->prompt_, "");
      drafts_.erase(provider_ + "/" + project_);
      pending_text_.clear();
      selected_model_.clear();
    }
  }
  if (earlier || history_.empty()) before_ = Text(result, "before");
  Display();
  Watch();
}

const std::string& AgentTab::ActiveModel() const {
  if (!selected_model_.empty()) return selected_model_;
  return session_.empty() ? default_model_ : model_;
}

bool AgentTab::NeedsModel() const {
  return OpenCode() && ActiveModel().empty();
}

void AgentTab::Submit(bool allow_stop) {
  if (!visible_ || settings_ || busy_ || project_.empty()) return;
  if (!turn_.empty()) {
    if (!allow_stop || observing_) return;
    auto action = Action("interrupt", session_);
    action->SetString("turn", turn_);
    Request(action, [](AgentTab& tab, Dict result) { tab.Receive(result); });
    return;
  }
  auto text = owner_->prompt_->GetText().ToString();
  if (NeedsModel()) {
    owner_->Status("送信するモデルを選択してください。");
    return;
  }
  if (text.find_first_not_of(" \r\n\t") == std::string::npos || !error_.empty()) return;
  if (text.size() > 65536 || std::any_of(text.begin(), text.end(), [](unsigned char c) { return c < 32 && c != '\t' && c != '\n' && c != '\r'; })) {
    owner_->Status("メッセージの長さと制御文字を確認してください。");
    return;
  }
  auto action = Action("send", session_);
  action->SetString("project", project_);
  action->SetString("text", text);
  const auto& requested = OpenCode() ? ActiveModel() : selected_model_;
  if (!requested.empty()) action->SetString("model", requested);
  pending_text_ = text;
  history_.clear();
  Request(action, [](AgentTab& tab, Dict result) { tab.Receive(result); });
}

std::string AgentTab::ProviderIcon(const std::string& key) {
  if (key == "opencode")
    return "<img alt=\"\" src=\"opencode.png\" style=\"width:32px;height:32px;vertical-align:middle;margin:-5px 0 -5px -6px\">";
  return "<img alt=\"\" src=\"" + Escape(key) + ".png\" style=\"width:2.2em;height:2.2em;"
         "vertical-align:middle;margin:-.45em .04em -.4em -.5em\">";
}

std::string AgentTab::LinkTo(const std::string& label, Link link, const std::string& style,
                             const AgentModel* model) {
  auto icon = link.command == "select" ? ProviderIcon(link.project) : std::string{};
  const auto url = std::string(kRoot) + "action/" + std::to_string(render_) + "/" + std::to_string(links_.size());
  links_.emplace(url, std::move(link));
  std::string toggle;
  if (style == "common" || style == "enabled" || style == "enabled on" || style == "enabled off") {
    const bool checked = style == "common" ? shared_ : style == "enabled" ?
        statuses_[provider_]->GetBool("enabled") : style == "enabled on";
    toggle = std::string(" role=\"switch\" aria-checked=\"") + (checked ? "true" : "false") + "\"";
  }
  return "<a class=\"" + style + "\"" + toggle + " href=\"" + url + "\">" + icon + (model ? ModelTitle(*model) : Escape(label)) + "</a>";
}

void AgentTab::Follow(const Link& link) {
  if (!visible_ || owner_->Exiting() ||
      (inline_editor_ ? !owner_->ManagingProviders() : !owner_->AgentSelected())) return;
  const auto& command = link.command;
  if (inline_editor_ && command == "chat") {
    owner_->OpenAgents(false, provider_);
    return;
  }
  if (settings_ && command == "cancel" && setup_operation_ == "login") {
    ++generation_;
    busy_ = false;
    setup_operation_.clear();
    notice_ = "ログインをキャンセルしました。";
    Display();
    return;
  }
  if (busy_) return;
  if (command == "select") { SwitchProvider(link.project); return; }
  if (command == "settings" || command == "chat") { Mode(command == "settings"); return; }
  if (settings_) {
    owner_->DismissEdit();
    if (command == "pref") PreferenceCommand(link);
    else ProviderCommand(command, link.project);
    return;
  }
  if (command == "modelSearch" && OpenCode() && turn_.empty()) {
    owner_->AskProviderValue("chatFilter", "モデル名、提供元、ID で検索", chat_filter_);
    return;
  }
  if (command == "modelClear" && OpenCode()) {
    chat_filter_.clear();
    open_models_ = true;
    Display();
    return;
  }
  if (command == "model" && turn_.empty()) {
    chat_filter_.clear();
    open_models_ = false;
    selected_model_ = link.project;
    Display();
    owner_->prompt_->RequestFocus();
    return;
  }
  if (command == "add") owner_->AskProject();
  else if (command == "reload") Reload();
  else if (command == "more") ListProjects(true);
  else if (command == "older") Read(true);
  else if (command == "manage") {
    managing_ = !managing_;
    if (managing_) collapsed_.clear();
    Display();
  } else if (command == "common" || command == "hide") {
    auto p = Object();
    if (command == "common") p->SetBool("shared", !shared_);
    else {
      p->SetString("item", link.project);
      p->SetBool("hidden", !hidden_.contains(link.project));
    }
    Settings(p, false);
  } else if (command == "fold") {
    if (!collapsed_.erase(link.project)) collapsed_.insert(link.project);
    Display();
  } else if (command == "choose") {
    Choose(link.project, link.session);
    Display();
  } else if ((command == "accept" || command == "decline") && !approval_.empty() && link.session == approval_) {
    auto action = Action("decide", session_);
    action->SetString("approval", approval_);
    action->SetBool("accept", command == "accept");
    Request(action, [](AgentTab& tab, Dict result) { tab.Receive(result); });
  }
}

void AgentTab::Display() {
  if (inline_editor_) {
    if (!visible_ || !owner_->ManagingProviders() || owner_->Settings().providers.get() != this) return;
    auto& management = owner_->Settings();
    auto doc = std::make_unique<SettingsDocument>();
    DescribeProviders(*doc);
    ++management.revision;
    management.document = std::move(doc);
    owner_->PublishDesktop();
    return;
  }
  if (owner_->common_) {
    if (owner_->ManagingProviders() && owner_->Settings().providers) owner_->Settings().providers->Display();
    UpdateControls();
    return;
  }
  ++render_;
  links_.clear();
  if (settings_) { ShowProviders(); return; }
  std::string html = R"HTML(<!doctype html><html lang="ja"><meta charset="utf-8">
<style>
*{box-sizing:border-box}body{margin:0;display:flex;height:100vh;font:14px/1.6 system-ui,sans-serif;color:#1b2239}
aside,main{display:flex;flex-direction:column;min-width:0}aside{width:28%;min-width:266px;max-width:350px;
background:#f5f7fc;border-right:1px solid #dfe4f1}
header,footer{padding:12px 14px;flex:none}
header,.row,.buttons{display:flex;align-items:center;gap:6px}
header{border-bottom:1px solid #dfe4f1}footer{border-top:1px solid #dfe4f1}
header strong,.grow{flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
header strong{font-weight:650;font-size:15px}a{display:block;min-width:0;color:#3457c9;text-decoration:none;
padding:6px 9px;border-radius:7px;cursor:pointer;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
a:hover,a:focus-visible,.selected{background:#e2e9ff;color:#2348ba}.tree{overflow:auto;padding:10px;flex:1}
.row{margin-bottom:3px;border-radius:8px}.folder{font-weight:650;color:#1b2239}.chat{padding-left:25px;color:#4a5873}
.common{display:flex;align-items:center;gap:9px;color:#263553}
.common:before{content:"";width:28px;height:16px;border-radius:8px;background:
radial-gradient(circle at 8px 8px,white 5px,transparent 6px),#838da4}
.common[aria-checked=true]:before{background:radial-gradient(circle at 20px 8px,white 5px,transparent 6px),#3457c9}
.dim,small{color:#68748e;font-size:12px}.dim{padding:8px;display:block}main{flex:1}
.stream{display:flex;flex-direction:column-reverse;overflow:auto;flex:1}.conversation{margin:0 auto;padding:22px 26px;
width:min(100%,900px);overflow-wrap:anywhere}.msg,pre{white-space:pre-wrap;overflow-wrap:anywhere;margin:0 0 20px}
.msg{line-height:1.8;font-size:15px}.user{background:#e9efff;border-radius:14px;padding:10px 15px;margin-left:auto;
width:fit-content;max-width:88%}.activity{color:#586584;font-size:13px}.error{color:#963727}
.confirm,.alert{padding:12px 16px;background:#fff6df;max-height:45%;overflow:auto}
.primary{color:white;background:#3457c9}.buttons{justify-content:flex-end}
details{position:relative;max-width:42%;min-width:0}summary{cursor:pointer;color:#3457c9;overflow:hidden;
text-overflow:ellipsis;white-space:nowrap;padding:6px 8px}details div{position:absolute;right:0;top:100%;
background:#fff;box-shadow:0 4px 20px #1b223928;border:1px solid #dfe4f1;border-radius:10px;padding:6px;
width:max-content;max-width:min(44vw,420px);max-height:52vh;overflow:auto;z-index:2}
details div a{display:block;white-space:normal;overflow-wrap:anywhere}
details.harness{max-width:none;margin:0 10px}details.harness div{left:0;right:0;width:auto}
details.harness summary{display:flex;align-items:center;justify-content:space-between;font-weight:600}
details.harness summary:after{content:"⌄"}details div small{display:block;padding:6px 9px}
details div nav{position:sticky;top:-6px;background:white}
.empty{margin:auto;text-align:center;padding:24px;color:#586584}.empty h2{font-weight:600;color:#1b2239}
.llm{background:#f0f3fa;margin:5px 0;padding:8px 10px;border-radius:7px;color:#253453;overflow-wrap:anywhere}
.llm span{float:right;font-size:12px;font-weight:400;color:#586584}
summary:has(.route){display:flex;align-items:center;gap:7px}
summary:has(.route):before{content:"▸"}details[open]>summary:has(.route):before{content:"▾"}
.route{display:inline-block;vertical-align:middle;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
.active-model .model-name{display:flex;min-width:0;white-space:pre}
.active-model .model-name>span{min-width:0;overflow:hidden;text-overflow:ellipsis}
.active-model .model-name>span:last-child{flex-shrink:0}
.llm-group{margin:0;display:block}.llm-group>a{display:block}
details div nav{display:flex;z-index:1;height:33px}details div nav a{white-space:nowrap}
details div nav a:last-child{flex-shrink:0}details div .llm{position:sticky;top:27px}
details div:has(.llm){min-width:min(38vw,335px)}
</style><aside><header><strong>プロジェクト</strong>)HTML";
  html += LinkTo("追加", {"add"}) + LinkTo("更新", {"reload"}) + "</header>";
  html += "<details class=\"harness\"><summary title=\"ハーネスを選択\"><span>" +
          ProviderIcon(provider_) + ProviderName() + "</span></summary><div>";
  for (const auto* key : providers) {
    html += LinkTo(Name(key), {"select", key}, provider_ == key ? "selected grow" : "grow");
  }
  html += "</div></details><div class=\"tree\">";
  auto eye = [this](const std::string& key) {
    return LinkTo(hidden_.contains(key) ? "表示" : "非表示", {"hide", key});
  };
  std::string heading, project_name, location;
  bool any = false;
  for (const auto& project : projects_) {
    if (!managing_ && hidden_.contains(project.id)) continue;
    any = true;
    if (project.id == project_) {
      project_name = project.name;
      location = project.location;
    }
    const bool closed = collapsed_.contains(project.id);
    html += "<div class=\"row\" title=\"" + Escape(project.location) + "\">";
    html += LinkTo((closed ? "›  " : "⌄  ") + project.name, {"fold", project.id}, "folder grow");
    html += managing_ ? eye(project.id) : LinkTo("＋ 新規", {"choose", project.id});
    html += "</div>";
    if (closed && project.id != project_) continue;
    for (const auto& session : project.sessions) {
      const auto key = "s-" + session.id;
      if (!managing_ && hidden_.contains(key)) continue;
      const bool selected = session.id == session_;
      if (selected) heading = session.title;
      if (closed) continue;
      html += selected ? "<div class=\"row selected\">" : "<div class=\"row\">";
      const auto title = (session.running ? "●  " : "") + session.title;
      if (managing_) html += "<span class=\"grow dim\">" + Escape(title) + "</span>" + eye(key);
      else html += LinkTo(title, {"choose", project.id, session.id}, "chat grow");
      html += "</div>";
    }
  }
  if (!any) html += "<span class=\"dim\">" + std::string(busy_ ? "読み込み中…" :
      projects_.empty() ? "PC のプロジェクトを追加してください。" : "表示設定で再表示できます。") + "</span>";
  if (!cursor_.empty()) html += LinkTo("さらに読み込む", {"more"});
  html += "</div><footer>";
  if (managing_) {
    html += LinkTo("全プロフィールで共通", {"common"}, "common");
    html += "<span class=\"dim\">表示を変更しても外部操作の権限は変わりません。</span>";
  }
  html += LinkTo(managing_ ? "完了" : "表示設定", {"manage"}) + LinkTo("ハーネス設定", {"settings"}) + "</footer></aside><main>";
  if (!error_.empty()) html += "<div class=\"alert\">" + Escape(error_) + LinkTo("再読み込み", {"reload"}) + "</div>";
  if (project_.empty()) {
    html += "<div class=\"empty\"><h2>" + ProviderIcon(provider_) + ProviderName() + "</h2>プロジェクトの「＋ 新規」から会話を始めるか、<br>セッションを選んで続きを開けます。</div>";
  } else {
    html += "<header><strong>" + Escape(project_name) + "　/　" + Escape(heading.empty() ? "新しいセッション" : heading) +
            "</strong>";
    const auto& current = ActiveModel();
    const auto match = std::find_if(models_.begin(), models_.end(), [&](const auto& m) { return m.id == current; });
    const AgentModel* route = match == models_.end() ? nullptr : &*match;
    std::string caption;
    if (OpenCode()) {
      caption = current.empty() ? (models_.empty() ? "PC の設定でモデルを表示してください" : "モデルを選択")
                                : ModelSelection(current, route);
    } else {
      const auto label = current.empty() ? ProviderName() + " の設定" : route ? route->name : current;
      caption = ProviderIcon(provider_) + Escape(label);
    }
    if (models_.empty() || !turn_.empty()) html += "<small>" + caption + "</small>";
    else {
      html += open_models_ ? "<details open>" : "<details>";
      open_models_ = false;
      html += "<summary title=\"モデルを選択\">" + caption + "</summary><div>";
      if (OpenCode()) {
        html += "<nav>" + LinkTo(chat_filter_.empty() ? "モデルを絞り込む…" : "検索　" + chat_filter_, {"modelSearch"});
        if (!chat_filter_.empty()) html += LinkTo("クリア", {"modelClear"});
        html += "</nav><small>選んだ提供元に会話履歴を送信します。料金はモデルと契約によって異なります。</small>";
      } else {
        html += LinkTo(session_.empty() ? "既定のモデル" : "現在のモデルを継続", {"model"},
                       selected_model_.empty() ? "selected" : "");
      }
      html += ModelMenu(models_, OpenCode() ? current : selected_model_);
      html += "</div></details>";
    }
    html += LinkTo("＋ 新規", {"choose", project_}) + "</header>";
    if (session_.empty()) {
      html += "<div class=\"empty\"><h2>何を進めますか？</h2>" + Escape(location) + "</div>";
    } else {
      html += "<div class=\"stream\"><div class=\"conversation\">";
      if (!before_.empty()) html += LinkTo("以前のメッセージを読み込む", {"older"});
      const auto append = [&html, this](const Message& message) {
        if (message.role == "assistant") html += "<small>" + ProviderIcon(provider_) + ProviderName() + "</small>";
        html += "<div class=\"msg " + Escape(message.role) + "\">" + Escape(message.text) + "</div>";
      };
      for (const auto& msg : history_) append(msg);
      for (const auto& msg : messages_) append(msg);
      if (!turn_.empty()) html += observing_ ? "<span class=\"dim\">●  別の端末で実行中</span>" :
          approval_.empty() ? "<span class=\"dim\">●  実行中</span>" : "<span class=\"dim\">承認待ち</span>";
      html += "</div></div>";
    }
    if (!approval_.empty()) {
      html += "<div class=\"confirm\"><b>" + ProviderIcon(provider_) + ProviderName() + " からの確認</b><pre>" + Escape(description_) + "</pre><div class=\"buttons\">";
      html += LinkTo("拒否", {"decline", {}, approval_}) + LinkTo("今回のみ許可", {"accept", {}, approval_}, "primary");
      html += "</div></div>";
    }
  }
  html += "</main></html>";
  Publish(html);
}

void AgentTab::FollowURL(const std::string& url) {
  auto found = links_.find(url);
  if (found == links_.end()) return;
  const auto link = found->second;
  Follow(link);
}

void AgentTab::Publish(const std::string& html) {
  files_->SetBinary("index.html", CefBinaryValue::Create(html.data(), html.size()));
  if (!view) {
    view = StaticView(owner_->agent_context_, kRoot, files_, [weak = weak_from_this()](const std::string& url) {
      OnUI([weak, url] {
        if (auto tab = weak.lock()) tab->FollowURL(url);
      });
    });
    if (!view) { owner_->Status("エージェント画面を開けません。"); return; }
    owner_->panel_->AddChildView(view);
    owner_->ShowContent();
  } else if (view->IsValid()) {
    if (auto browser = view->GetBrowser()) browser->Reload();
  }
  UpdateControls();
}
}  // namespace gargantua
