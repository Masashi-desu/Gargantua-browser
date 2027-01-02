#pragma once

#include "connection.h"

#include <vector>

namespace gargantua {

// A single host-owned revision of the controls displayed in the settings
// webview. A theme may place parts but never supplies handlers or targets.
class SettingsDocument {
 public:
  using Handler = std::function<void(const std::string&)>;
  using Options = std::vector<std::pair<std::string, std::string>>;
  void Group(const std::string& id, const std::string& title, const std::string& detail = {},
             const std::string& icon = "settings");
  void Row(const std::string& title, const std::string& detail = {}, std::vector<Dict> controls = {},
           bool current = false, Dict avatar = nullptr);
  Dict Button(const std::string& title, std::function<void()> run, const std::string& kind = "action",
              const std::string& confirm = {}, bool enabled = true);
  Dict Toggle(const std::string& title, bool active, std::function<void()> run,
              const std::string& confirm = {}, bool enabled = true);
  Dict Select(const std::string& title, const std::string& value, const Options& choices, Handler run,
              bool enabled = true);
  Dict Input(const std::string& title, const std::string& value, const std::string& placeholder,
             Handler run, bool multiline = false, bool enabled = true);
  Dict Search(const std::string& value, Handler run, bool enabled);
  List Groups() const { return groups_->Copy(); }
  Handler Resolve(const std::string& id) const;

 private:
  Dict Register(const std::string& title, const std::string& kind, Handler run, bool enabled);
  List groups_ = CefListValue::Create();
  std::map<std::string, Handler> actions_;
};
}  // namespace gargantua
