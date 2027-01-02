#include "window.h"
#include "agent_tab.h"

#include <algorithm>
#include <utility>

namespace gargantua {
void SettingsDocument::Group(const std::string& id, const std::string& title,
                             const std::string& detail, const std::string& icon) {
  auto group = Object();
  group->SetString("id", id);
  group->SetString("title", title);
  group->SetString("detail", detail);
  group->SetString("icon", icon);
  group->SetList("items", CefListValue::Create());
  groups_->SetDictionary(groups_->GetSize(), group);
}

void SettingsDocument::Row(const std::string& title, const std::string& detail, std::vector<Dict> controls, bool current,
                           Dict avatar) {
  auto row = Object();
  if (current) row->SetBool("current", true);
  if (avatar) row->SetDictionary("avatar", avatar->Copy(false));
  row->SetString("title", title);
  row->SetString("detail", detail);
  auto list = CefListValue::Create();
  for (auto& item : controls) list->SetDictionary(list->GetSize(), item);
  row->SetList("controls", list);
  auto items = groups_->GetDictionary(groups_->GetSize() - 1)->GetList("items");
  items->SetDictionary(items->GetSize(), row);
}

Dict SettingsDocument::Register(const std::string& title, const std::string& kind, Handler run, bool enabled) {
  auto control = Object();
  const auto id = std::to_string(actions_.size());
  control->SetString("id", id);
  control->SetString("title", title);
  control->SetString("kind", kind);
  control->SetBool("disabled", !enabled);
  actions_.emplace(id, enabled ? std::move(run) : Handler{});
  return control;
}

Dict SettingsDocument::Button(const std::string& title, std::function<void()> run, const std::string& kind,
                              const std::string& confirm, bool enabled) {
  auto control = Register(title, kind, [run = std::move(run)](const std::string&) { run(); }, enabled);
  if (!confirm.empty()) control->SetString("confirm", confirm);
  return control;
}

Dict SettingsDocument::Toggle(const std::string& title, bool active, std::function<void()> run,
                              const std::string& confirm, bool enabled) {
  auto control = Button(title, std::move(run), "toggle", confirm, enabled);
  control->SetBool("active", active);
  return control;
}

Dict SettingsDocument::Select(const std::string& title, const std::string& value, const Options& choices,
                              Handler run, bool enabled) {
  auto control = Register(title, "select", [choices, run = std::move(run)](const std::string& value) {
    if (std::any_of(choices.begin(), choices.end(), [&](const auto& item) { return item.first == value; })) run(value);
  }, enabled && !choices.empty());
  auto options = CefListValue::Create();
  for (const auto& [id, label] : choices) {
    auto option = Object();
    option->SetString("id", id);
    option->SetString("title", label);
    options->SetDictionary(options->GetSize(), option);
  }
  control->SetString("value", value);
  control->SetList("options", options);
  return control;
}

Dict SettingsDocument::Input(const std::string& title, const std::string& value, const std::string& placeholder,
                             Handler run, bool multiline, bool enabled) {
  auto control = Register(title, multiline ? "multiline" : "text", std::move(run), enabled);
  control->SetString("value", value);
  control->SetString("placeholder", placeholder);
  return control;
}

Dict SettingsDocument::Search(const std::string& value, Handler run, bool enabled) {
  auto control = Input("絞り込む", value, "名前や ID で検索", std::move(run), false, enabled);
  control->SetString("kind", "search");
  return control;
}

SettingsDocument::Handler SettingsDocument::Resolve(const std::string& id) const {
  const auto found = actions_.find(id);
  // Copy first. The handler can navigate or invalidate the whole document.
  return found == actions_.end() ? Handler{} : found->second;
}

void Window::DropSettings(const std::string& id) {
  auto found = settings_tabs_.find(id);
  if (found == settings_tabs_.end()) return;
  auto& view = found->second;
  if (view.providers && view.providers == provider_editor_.lock()) DismissEdit();
  settings_tabs_.erase(found);
}
}  // namespace gargantua
