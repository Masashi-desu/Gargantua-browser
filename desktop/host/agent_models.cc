#include "agent_tab.h"

#include <algorithm>
#include <charconv>
#include <sstream>

namespace gargantua {
AgentModel::AgentModel(const std::string& key, Dict model)
    : id(key), name(model ? Text(model, "name") : key) {
  if (auto source = model ? model->GetDictionary("llmProvider") : nullptr) {
    service = Text(source, "id");
    provider_name = Text(source, "name");
    name_space = Text(model, "namespace");
  }
}

namespace {
// The PC owns the complete catalog. Custom entries only identify models that
// the CLI is already configured to use. No endpoints or credentials are set.
struct Entry : AgentModel {
  Dict details;
  bool visible, custom;
};

std::vector<Entry> Catalog(Dict status, Dict preferences) {
  std::vector<Entry> entries;
  auto overrides = preferences->GetDictionary("visibility");
  auto add = [&](const std::string& id, Dict model, bool custom) {
    bool visible = overrides->HasKey(id) ? overrides->GetBool(id) : !model || !model->GetBool("hidden");
    entries.push_back({AgentModel(id, model), model, visible, custom});
  };
  if (auto models = status->GetList("models")) {
    for (size_t i = 0; i < models->GetSize(); ++i) {
      auto model = models->GetDictionary(i);
      if (model) add(Text(model, "id"), model, false);
    }
  }
  auto custom = preferences->GetList("custom");
  for (size_t i = 0; i < custom->GetSize(); ++i) {
    auto id = custom->GetString(i).ToString();
    auto it = std::find_if(entries.begin(), entries.end(), [&](const Entry& entry) { return entry.id == id; });
    if (it == entries.end()) add(id, nullptr, true);
    else it->custom = true;
  }
  return entries;
}

void Select(Dict prefs, const std::string& id) {
  if (Text(prefs, "model") == id) return;
  if (id.empty()) prefs->SetNull("model");
  else prefs->SetString("model", id);
  for (auto key : {"effort", "serviceTier", "contextWindow"}) prefs->SetNull(key);
}

void SetVisible(Dict prefs, const Entry& entry, bool visible) {
  auto overrides = prefs->GetDictionary("visibility");
  if (visible == (!entry.details || !entry.details->GetBool("hidden"))) overrides->Remove(entry.id);
  else overrides->SetBool(entry.id, visible);
  if (!visible && Text(prefs, "model") == entry.id) Select(prefs, "");
}

std::string Lower(std::string value) {
  for (auto& c : value) if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
  return value;
}
bool ValidId(const std::string& id) {
  constexpr auto letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
  return !id.empty() && id.size() <= 192 && id.find_first_of(letters) == 0 &&
      id.find_first_not_of(std::string(letters) + "-_./:@+") == std::string::npos &&
      id.find("..") == std::string::npos && id.find("//") == std::string::npos;
}
}  // namespace

void AgentTab::SavePreferences(Dict prefs) {
  owner_->AskProvider(ProviderName() + " のモデルと会話の設定をこの PC に保存しますか？",
      [weak = weak_from_this(), generation = generation_, prefs](bool ok) {
    auto self = weak.lock();
    if (!ok || !self || !self->visible_ || !self->settings_ || self->busy_ || generation != self->generation_) return;
    auto params = Object();
    params->SetString("provider", self->provider_);
    params->SetBool("confirmed", true);
    params->SetDictionary("preferences", prefs->Copy(false));
    self->busy_ = true;
    self->Display();
    self->Call("harness.configure", params, [prefs](AgentTab& tab, Dict) {
      tab.statuses_[tab.provider_]->SetDictionary("preferences", prefs->Copy(false));
      tab.preference_drafts_.erase(tab.provider_);
      tab.busy_ = false;
      tab.notice_ = "保存しました。次の新しい会話から適用します。";
      tab.Display();
    });
  });
}

bool AgentModel::Matches(const std::string& search) const {
  return MatchesAgentSearch(id + " " + name + " " + provider_name, search);
}

bool MatchesAgentSearch(std::string text, const std::string& search) {
  if (search.empty()) return true;
  text = Lower(std::move(text));
  std::istringstream query(Lower(search));
  for (std::string word; query >> word;) {
    auto pos = text.find(word);
    // "20B" should not select a 120B model as well.
    if (word.size() > 1 && word.back() == 'b' && word.front() >= '0' && word.front() <= '9') {
      while (pos != std::string::npos && pos > 0 && text[pos - 1] >= '0' && text[pos - 1] <= '9')
        pos = text.find(word, pos + 1);
    }
    if (pos == std::string::npos) return false;
  }
  return true;
}

std::string AgentTab::SourceIcon(const std::string& service) {
  if (service == "openai") return ProviderIcon("codex");
  if (service == "groq" || service == "openrouter" || service == "opencode") return ProviderIcon(service);
  // Google and catalog entries without approved artwork use the neutral chip.
  return ProviderIcon("chip");
}

std::string AgentTab::ModelSource(const AgentModel& model) {
  return SourceIcon(model.service) + Escape(model.provider_name);
}

std::string AgentTab::ModelTitle(const AgentModel& model, bool compact) {
  auto label = Escape(model.name);
  if (compact) {
    // Keep both ends of every long model name visible in narrow headers.
    // Split before escaping, at a UTF-8 character boundary.
    size_t cut = model.name.size() > 9 ? model.name.size() - 9 : 0;
    while (cut && (static_cast<unsigned char>(model.name[cut]) & 0xc0) == 0x80) --cut;
    if (cut) {
      label = "<span>" + Escape(model.name.substr(0, cut)) + "</span><span>" +
              Escape(model.name.substr(cut)) + "</span>";
    }
  }
  auto title = "<span class=\"model-name\">" + label + "</span>";
  if (!model.name_space.empty()) {
    if (!compact) title += "<br>";
    title += "<small>" + Escape(model.name_space) + "</small>";
  }
  return title;
}

std::string AgentTab::ModelHeading(const AgentModel& model, size_t count) {
  if (model.service.empty()) return {};
  return "<h4 class=\"llm\">" + ModelSource(model) + "<span>" + std::to_string(count) + " 件</span></h4>";
}

std::string AgentTab::ModelSelection(const std::string& id, const AgentModel* model) {
  // A hidden model can still be active on a conversation started elsewhere.
  AgentModel hidden(id, nullptr);
  if (!model) {
    if (auto slash = id.find('/'); slash != std::string::npos) {
      hidden.service = id.substr(0, slash);
      hidden.provider_name = hidden.service == "groq" ? "Groq" : hidden.service == "openrouter" ? "OpenRouter" :
                             hidden.service == "opencode" ? "OpenCode" : hidden.service == "google" ? "Google" : hidden.service;
      auto last = id.rfind('/');
      hidden.name = id.substr(last + 1);
      if (last > slash) hidden.name_space = id.substr(slash + 1, last - slash - 1);
    }
    model = &hidden;
  }
  const auto source = model->service.empty() ? std::string{} : "<small>" + ModelSource(*model) + "</small><br>";
  return "<span class=\"route\" title=\"" + Escape(model->name) + "\">" + source +
         "<span class=\"active-model\">" + ModelTitle(*model, true) + "</span></span>";
}

// Settings and chat share the same filtered, one-click list. Heading labels
// are not actions and never retain an executable capability.
std::string AgentTab::ModelMenu(const std::vector<AgentModel>& models, const std::string& current) {
  std::map<std::string, std::vector<const AgentModel*>> groups;
  for (const auto& item : models) {
    if ((settings_ && !OpenCode()) || item.Matches(settings_ ? model_filter_ : chat_filter_))
      groups[item.service].push_back(&item);
  }
  std::string html;
  for (const auto& [_, rows] : groups) {
    html += "<section class=\"llm-group\">" + ModelHeading(*rows.front(), rows.size());
    for (const auto* row : rows) {
      auto link = settings_ ? Link{"pref", "model", row->id} : Link{"model", row->id};
      html += LinkTo(row->name, link, row->id == current ? "selected" : "", row);
    }
    html += "</section>";
  }
  if (html.empty()) html += "<small>一致するモデルがありません。</small>";
  return html;
}

void AgentTab::EditPreference(const std::string& field, const std::string& value) {
  if (field == "connectionFilter" && visible_ && settings_ && !show_models_ && !busy_ && OpenCode()) {
    if (value.size() > 512) { owner_->Status("検索語を短くしてください。"); return; }
    connection_filter_ = value;
    Display();
    return;
  }
  if (field == "chatFilter" && visible_ && !settings_ && !busy_ && OpenCode() && turn_.empty()) {
    if (value.size() > 512) { owner_->Status("検索語を短くしてください。"); return; }
    chat_filter_ = value;
    open_models_ = true;
    Display();
    return;
  }
  if (!visible_ || !settings_ || !show_models_ || busy_ || !statuses_[provider_]) return;
  auto trimmed = value;
  trimmed.erase(0, trimmed.find_first_not_of(" \n\r\t"));
  trimmed.erase(trimmed.find_last_not_of(" \n\r\t") + 1);
  PreferenceCommand({"pref", field, trimmed});
}

void AgentTab::PreferenceCommand(const Link& link) {
  auto status = statuses_[provider_];
  if (!status || !show_models_ || !status->GetDictionary("preferences")) return;
  auto saved = status->GetDictionary("preferences");
  auto draft = preference_drafts_.find(provider_);
  auto prefs = (draft == preference_drafts_.end() ? saved : draft->second)->Copy(false);
  const auto& field = link.project;
  const auto& value = link.session;
  notice_.clear();
  error_.clear();
  if (field == "save") { SavePreferences(prefs); return; }
  if (field == "edit") {
    if (value == "custom" && !OpenCode()) owner_->AskProviderValue(value, "CLI のモデル ID", "");
    if (value == "filter") owner_->AskProviderValue(value, "モデルを絞り込む", model_filter_);
    if (value == "rules" && provider_ == "grok")
      owner_->AskProviderValue(value, "新しい会話への追加指示", Text(prefs, "rules"));
    return;
  }
  auto entries = Catalog(status, prefs);
  if (field == "filter") {
    if (value.size() > 512) error_ = "検索語を短くしてください。";
    else model_filter_ = value;
  } else if (field == "discard") prefs = saved->Copy(false);
  else if (field == "reset") {
    for (auto key : {"model", "effort", "serviceTier", "contextWindow", "webSearch", "summary", "rules", "mode"})
      prefs->SetNull(key);
    prefs->SetDictionary("visibility", Object());
    prefs->SetList("custom", CefListValue::Create());
    model_filter_.clear();
  } else if (field == "model") {
    Select(prefs, value);
  } else if (field == "toggle" || field == "all") {
    for (const auto& entry : entries) {
      if (field == "toggle" && entry.id == value) SetVisible(prefs, entry, !entry.visible);
      if (field == "all" && entry.Matches(model_filter_)) SetVisible(prefs, entry, value == "show");
    }
  } else if (field == "custom" && !OpenCode()) {
    auto custom = prefs->GetList("custom");
    if (!ValidId(value) || custom->GetSize() >= 64) error_ = "モデル ID を確認してください。登録できるのは最大 64 件です。";
    else if (std::any_of(entries.begin(), entries.end(), [&](const Entry& e) { return e.id == value; }))
      error_ = "このモデルはすでに一覧にあります。";
    else {
      custom->SetString(custom->GetSize(), value);
      prefs->GetDictionary("visibility")->Remove(value);
      model_filter_.clear();
    }
  } else if (field == "remove") {
    auto custom = prefs->GetList("custom");
    for (size_t i = 0; i < custom->GetSize(); ++i) {
      if (custom->GetString(i) == value) {
        custom->Remove(i);
        prefs->GetDictionary("visibility")->Remove(value);
        if (Text(prefs, "model") == value) Select(prefs, "");
        break;
      }
    }
  } else if (field == "contextWindow") {
    if (value.empty()) prefs->SetNull(field);
    else {
      int tokens = 0;
      auto number = std::from_chars(value.data(), value.data() + value.size(), tokens);
      if (number.ec != std::errc() || tokens <= 0) return;
      prefs->SetInt(field, tokens);
    }
  } else if (field == "mode" || field == "rules" || field == "effort" || field == "webSearch" || field == "serviceTier" || field == "summary") {
    if (value.size() > 8192) error_ = "追加指示は UTF-8 で 8,192 バイト以内にしてください。";
    else if (value.empty()) prefs->SetNull(field);
    else prefs->SetString(field, value);
  } else return;
  if (saved->IsEqual(prefs)) preference_drafts_.erase(provider_);
  else preference_drafts_[provider_] = prefs;
  Display();
}

void AgentTab::DescribeModels(SettingsDocument& doc, Dict status) {
  auto prefs = status->GetDictionary("preferences");
  if (!prefs) { doc.Row("ハーネスの設定を再確認してください。"); return; }
  doc.Group("preferences", "モデルの設定", "保存すると新しい会話に反映されます。", "agent");
  if (auto draft = preference_drafts_.find(provider_); draft != preference_drafts_.end()) {
    prefs = draft->second;
    doc.Row("未保存の変更", {}, {
      SettingLink(doc, "保存", {"pref", "save"}, "primary"),
      SettingLink(doc, "変更を破棄", {"pref", "discard"})
    });
  }
  const auto entries = Catalog(status, prefs);
  const auto current = Text(prefs, "model");
  using Options = SettingsDocument::Options;
  Options models;
  Dict selected;
  for (const auto& entry : entries) {
    if (entry.id == current) selected = entry.details;
    if (entry.visible) {
      const auto label = entry.provider_name.empty() ? entry.name : entry.provider_name + " · " + entry.name;
      models.emplace_back(entry.id, label);
    }
  }
  auto choose = [&](const std::string& title, const std::string& field, Options options) {
    const bool model = field == "model";
    const bool mode = field == "mode";
    auto value = Text(prefs, field.c_str());
    if (prefs->GetType(field) == VTYPE_INT) value = std::to_string(prefs->GetInt(field));
    if (options.empty() && value.empty() && !model) return;
    if (!mode) options.emplace(options.begin(), "", model && OpenCode() ? "会話ごとに選択" : "CLI の設定を使用");
    else if (value.empty()) value = "build";
    if (std::none_of(options.begin(), options.end(), [&](const auto& option) { return option.first == value; }))
      options.emplace_back(value, "利用できません（" + value + "）");
    doc.Row(title, {}, {doc.Select(title, value, options, [this, field](const std::string& key) {
      Follow({"pref", field, key});
    }, !busy_)});
  };
  auto supported = [&](const char* key) {
    Options options;
    if (auto values = selected ? selected->GetList(key) : nullptr) {
      for (size_t i = 0; i < values->GetSize(); ++i) {
        auto item = values->GetDictionary(i);
        options.emplace_back(Text(item, "id"), Text(item, "name"));
      }
    }
    return options;
  };
  choose("既定のモデル", "model", std::move(models));
  choose("推論の強度", "effort", supported("efforts"));
  if (provider_ == "codex") {
    choose("サービス階層", "serviceTier", supported("tiers"));
    choose("推論の要約", "summary", {{"auto", "自動"}, {"concise", "簡潔"}, {"detailed", "詳細"}, {"none", "なし"}});
    choose("ウェブ検索", "webSearch", {{"cached", "キャッシュのみ"}, {"live", "ライブ検索"}, {"disabled", "オフ"}});
  } else if (OpenCode()) {
    choose("作業モード", "mode", {{"build", "Build（実装）"}, {"plan", "Plan（計画）"}});
    doc.Row("選んだ提供元に会話履歴と作業に必要なコードを送信します。料金と利用条件を確認し、秘密情報は含めないでください。");
  } else {
    Options windows;
    if (auto values = selected ? selected->GetList("windows") : nullptr) {
      for (size_t i = 0; i < values->GetSize(); ++i) {
        auto size = std::to_string(values->GetInt(i));
        windows.emplace_back(size, size + " トークン");
      }
    }
    if (windows.size() > 1 || prefs->GetInt("contextWindow")) choose("コンテキスト容量", "contextWindow", windows);
    else if (selected && selected->GetInt("context") > 0)
      doc.Row("コンテキスト容量", std::to_string(selected->GetInt("context")) + " トークン");
    doc.Row("追加指示", "新しい会話で Grok Build に渡します。秘密情報を入力しないでください。", {
      doc.Input("変更に追加", Text(prefs, "rules"), "8,192バイト以内",
                [this](const std::string& value) { EditPreference("rules", value); }, true, !busy_)
    });
  }
  doc.Row("管理", {}, {SettingLink(doc, "初期設定に戻す", {"pref", "reset"}),
                     SettingLink(doc, "モデルの設定方法", {"modelGuide"}, "link")});
  doc.Group("models", "モデルの表示", "この PC と登録端末のモデル選択メニューに反映します。");
  if (!OpenCode()) {
    doc.Row("カスタムモデル", {}, {doc.Input("モデルを追加", {}, "CLI のモデル ID",
            [this](const std::string& value) { EditPreference("custom", value); }, false, !busy_)});
  }
  doc.Row("モデルの検索", {}, {
    doc.Search(model_filter_, [this](const std::string& text) { EditPreference("filter", text); }, !busy_),
    doc.Button("クリア", [this] { EditPreference("filter", ""); }, "link", {}, !busy_ && !model_filter_.empty())
  });
  size_t count = 0;
  bool any = false;
  for (const auto& entry : entries) {
    if (!entry.Matches(model_filter_)) continue;
    ++count;
    any = any || entry.visible;
  }
  if (!count) doc.Row("一致するモデルがありません");
  else doc.Row(std::to_string(count) + " / " + std::to_string(entries.size()) + " 件", {}, {
    SettingLink(doc, any ? "該当するモデルを非表示" : "該当するモデルを表示", {"pref", "all", any ? "hide" : "show"})
  });
  for (const auto& entry : entries) {
    if (!entry.Matches(model_filter_)) continue;
    std::vector<Dict> actions;
    actions.push_back(doc.Toggle("表示", entry.visible, [this, key = entry.id] { Follow({"pref", "toggle", key}); }, {}, !busy_));
    if (entry.visible) actions.push_back(doc.Button(entry.id == current ? "既定" : "既定にする",
        [this, key = entry.id] { Follow({"pref", "model", key}); }, "action", {}, !busy_ && entry.id != current));
    if (entry.custom) actions.push_back(SettingLink(doc, "登録を外す", {"pref", "remove", entry.id}, "danger"));
    doc.Row(entry.name, entry.provider_name.empty() ? entry.id : entry.provider_name + " · " + entry.id, std::move(actions));
  }
}

std::string AgentTab::ShowModels(Dict status) {
  auto prefs = status->GetDictionary("preferences");
  if (!prefs) return "<p>ハーネスの設定を再確認してください。</p>";
  std::string html;
  if (auto draft = preference_drafts_.find(provider_); draft != preference_drafts_.end()) {
    prefs = draft->second;
    html += "<nav class=\"staged\"><strong>未保存の変更</strong><span class=\"end\"></span>";
    html += LinkTo("取り消す", {"pref", "discard"}) + LinkTo("保存", {"pref", "save"}, "primary") + "</nav>";
  }
  const auto entries = Catalog(status, prefs);
  const auto current = Text(prefs, "model");
  std::string name = current.empty() ? "CLI の設定を使用" : "利用できません（" + current + "）";
  Dict selected;
  const AgentModel* route = nullptr;
  for (const auto& entry : entries) {
    if (entry.id == current) { name = entry.name; selected = entry.details; route = &entry; }
    if (current.empty() && entry.details && entry.details->GetBool("isDefault")) name = "自動（" + entry.name + "）";
  }
  if (OpenCode()) {
    if (current.empty()) name = "会話ごとに選択";
    html += "<p>選んだ提供元に会話履歴と作業に必要なコードを送信します。料金と利用条件を確認し、秘密情報は含めないでください。</p>";
  }
  auto summary = OpenCode() && !current.empty() ? ModelSelection(current, route) : Escape(name);
  html += "<h3>新しい会話の設定</h3><details><summary>既定のモデル　" + summary + "</summary><div class=\"choices\">";
  html += LinkTo(OpenCode() ? "会話ごとに選択" : "CLI の設定を使用", {"pref", "model"}, current.empty() ? "selected" : "");
  std::vector<AgentModel> visible;
  for (const auto& entry : entries) if (entry.visible) visible.push_back(entry);
  html += ModelMenu(visible, current);
  html += "</div></details>";
  if (current.empty()) html += "<p>モデルを指定すると、そのモデルが対応する項目を設定できます。</p>";
  else if (OpenCode() && !route) html += "<p>既定のモデルが見つかりません。利用できるモデルを選び直してください。</p>";
  using Options = std::vector<std::pair<std::string, std::string>>;
  auto choices = [&](const std::string& label, const char* field, const Options& values, const std::string& default_value = {}) {
    std::string value = Text(prefs, field);
    if (prefs->GetType(field) == VTYPE_INT) value = std::to_string(prefs->GetInt(field));
    if (values.empty() && value.empty()) return;
    html += "<div class=\"row choice\"><span>" + label + "</span><div class=\"options\">";
    if (default_value.empty()) html += LinkTo("指定なし", {"pref", field}, value.empty() ? "selected" : "");
    else if (value.empty()) value = default_value;
    for (const auto& [key, title] : values) {
      html += LinkTo(title, {"pref", field, key}, key == value ? "selected" : "");
    }
    html += "</div></div>";
    if (!value.empty() && std::none_of(values.begin(), values.end(), [&](const auto& v) { return v.first == value; }))
      html += "<p>前回の設定は利用できません。選び直してください。</p>";
  };
  auto supported = [&](const char* key) {
    Options options;
    if (auto values = selected ? selected->GetList(key) : nullptr) {
      for (size_t i = 0; i < values->GetSize(); ++i) {
        auto row = values->GetDictionary(i);
        options.emplace_back(Text(row, "id"), Text(row, "name"));
      }
    }
    return options;
  };
  const auto efforts = supported("efforts");
  const bool thinking = std::any_of(efforts.begin(), efforts.end(), [](const auto& row) { return row.first == "thinking"; });
  choices(thinking ? "思考モード" : "推論の強さ", "effort", efforts);
  if (provider_ == "codex") {
    choices("サービス階層", "serviceTier", supported("tiers"));
    if (!Text(prefs, "serviceTier").empty()) html += "<small>高速処理を選ぶと、使用量が増える場合があります。</small>";
    choices("推論の要約", "summary", {{"auto", "自動"}, {"concise", "簡潔"}, {"detailed", "詳細"}, {"none", "なし"}});
    choices("ウェブ検索", "webSearch", {{"cached", "キャッシュのみ"}, {"live", "ライブ検索"}, {"disabled", "オフ"}});
    html += "<small>要約と検索はモデルや組織の設定に従います。</small>";
  } else if (OpenCode()) {
    choices("作業モード", "mode", {{"build","Build（実装）"},{"plan","Plan（計画）"}}, "build");
    html += "<small>新しい会話に適用します。ツールの実行時に承認を求めることがあります。</small>";
  } else {
    Options windows;
    if (auto values = selected ? selected->GetList("windows") : nullptr) {
      for (size_t i = 0; i < values->GetSize(); ++i) {
        auto count = std::to_string(values->GetInt(i));
        windows.emplace_back(count, count + " トークン");
      }
    }
    if (windows.size() > 1 || prefs->GetInt("contextWindow")) choices("コンテキスト容量", "contextWindow", windows);
    else if (selected && selected->GetInt("context") > 0)
      html += "<p>コンテキスト容量　" + std::to_string(selected->GetInt("context")) + " トークン</p>";
    html += "<div class=\"row\">追加指示" + LinkTo("編集…", {"pref", "edit", "rules"}) + "</div>";
    const auto rules = Text(prefs, "rules");
    if (!rules.empty()) html += "<code style=\"white-space:pre-wrap\">" + Escape(rules) + "</code>";
    html += "<small>新しい会話で Grok Build に渡します。秘密情報を入力しないでください。</small>";
  }

  size_t matches = 0, hidden = 0;
  for (const auto& entry : entries) {
    if (!entry.Matches(model_filter_)) continue;
    ++matches;
    if (!entry.visible) ++hidden;
  }
  html += "<hr><div class=\"row\"><h3>モデル</h3>";
  if (!OpenCode()) html += LinkTo("＋ カスタムモデルを追加", {"pref", "edit", "custom"});
  html += "</div>";
  html += "<p>オンにしたモデルがチャットの選択メニューに表示されます。非表示にしても既存の会話は続けられます。</p>";
  if (!OpenCode()) html += "<small>カスタムモデルは CLI で利用できる ID を指定します。接続先や API キーは " + ProviderName() + " 側で設定します。</small>";
  html += "<nav>" + LinkTo(model_filter_.empty() ? "モデルを絞り込む…" : "検索　" + model_filter_, {"pref", "edit", "filter"});
  if (!model_filter_.empty()) html += LinkTo("クリア", {"pref", "filter"});
  html += "<small>" + std::to_string(matches) + " 個のモデル · " + std::to_string(hidden) + " 件を非表示</small></nav>";
  if (matches) {
    const bool any_visible = hidden != matches;
    std::string scope = model_filter_.empty() ? "すべて" : "検索結果を";
    html += LinkTo(scope + (any_visible ? "非表示" : "表示"), {"pref", "all", any_visible ? "hide" : "show"});
  } else if (!model_filter_.empty()) html += "<p>一致するモデルがありません。</p>";
  else html += "<p>モデルを取得できませんでした。セットアップとログインを確認してください。</p>";
  std::map<std::string, std::vector<const Entry*>> groups;
  for (const auto& e : entries) {
    if (!e.Matches(model_filter_)) continue;
    groups[OpenCode() ? e.service : (e.visible ? "1" : "2")].push_back(&e);
  }
  for (const auto& [_, rows] : groups) {
    if (!OpenCode() && !rows.front()->visible) html += "<hr><p>選択メニューに非表示</p>";
    html += "<section class=\"llm-group\">" + ModelHeading(*rows.front(), rows.size());
    for (const auto* item : rows) {
      const auto& e = *item;
      html += "<div class=\"row choice\"><span>" + ModelTitle(e) + "<small>";
      if (current == e.id) html += "　既定";
      if (e.custom) html += "　カスタム";
      if (e.details && e.details->GetBool("isDefault")) html += "　CLI 既定";
      if (e.details && e.details->GetInt("context") > 0)
        html += "　" + std::to_string(e.details->GetInt("context")) + " トークン";
      html += "</small></span>";
      if (e.custom) html += LinkTo("登録を外す", {"pref", "remove", e.id});
      html += LinkTo(e.visible ? "表示" : "非表示", {"pref", "toggle", e.id}, e.visible ? "enabled on" : "enabled off");
      html += "</div>";
    }
    html += "</section>";
  }
  html += "<hr>" + LinkTo("初期設定に戻す", {"pref", "reset"}) + LinkTo("モデルの設定方法 ↗", {"modelGuide"});
  return html;
}
}  // namespace gargantua
