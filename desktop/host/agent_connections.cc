#include "agent_tab.h"

#include <algorithm>
#include <map>
#include <set>

namespace gargantua {
namespace {
struct ConnectionOption {
  std::string id, name, state;
  bool accepts_key, cli_login, guided;
};

// The core returns connections in name order. Dedicated key and terms
// links use only built-in IDs and never affect a provider's position.
std::vector<ConnectionOption> OptionsFor(Dict status) {
  static const std::map<std::string, std::string> guides = {
      {"google", "Google AI Studio"}, {"groq", "Groq"}, {"openrouter", "OpenRouter"}};
  std::vector<ConnectionOption> items;
  const auto active = status->GetDictionary("connections");
  const auto all = status->GetList("integrations");
  std::set<std::string> seen;
  auto add = [&](const std::string& id, const std::string& name, bool key, bool cli) {
    if (id.empty() || !seen.insert(id).second) return;
    auto guide = guides.find(id);
    const bool guided = guide != guides.end();
    items.push_back({id, guided ? guide->second : name, Text(active, id.c_str()), key, cli, guided});
  };
  for (size_t i = 0; all && i < all->GetSize(); ++i) {
    auto row = all->GetDictionary(i);
    if (row) add(Text(row, "id"), Text(row, "name"), row->GetBool("acceptsKey"), row->GetBool("cliLogin"));
  }
  if (items.empty()) {
    for (const auto& [id, name] : guides) add(id, name, true, false);
  }
  // Keep key removal accessible if an integration disappears.
  if (active) {
    CefDictionaryValue::KeyList keys;
    active->GetKeys(keys);
    for (const auto& key : keys) add(key.ToString(), key.ToString(), false, true);
  }
  return items;
}
bool Ready(Dict status) {
  const auto error = Text(status, "error");
  return !Text(status, "path").empty() && (error.empty() || error == "noModels");
}
}  // namespace

bool AgentTab::ConnectionCommand(const std::string& action, const std::string& service) {
  if (action == "findConnection") {
    owner_->AskProviderValue("connectionFilter", "接続先の名前または ID で検索", connection_filter_);
    return true;
  }
  if (action == "clearConnection") { connection_filter_.clear(); Display(); return true; }
  auto open = [&](const char* url) { owner_->OpenTab(url); return true; };
  if (action == "opencodeTerms") return open("https://opencode.ai/legal/terms-of-service");
  if (action == "connectGuide") return open("https://opencode.ai/docs/cli/providers/");
  if (service == "google") {
    if (action == "keys") return open("https://aistudio.google.com/apikey");
    if (action == "terms") return open("https://ai.google.dev/gemini-api/terms");
    if (action == "modelTerms") return open("https://developers.google.com/terms");
    if (action == "pricing") return open("https://ai.google.dev/gemini-api/docs/pricing");
    if (action == "regions") return open("https://ai.google.dev/gemini-api/docs/available-regions");
  } else if (service == "groq" || service == "openrouter") {
    const bool groq = service == "groq";
    if (action == "keys") return open(groq ? "https://console.groq.com/keys" : "https://openrouter.ai/settings/keys");
    if (action == "terms") return open(groq ? "https://console.groq.com/docs/legal/services-agreement" : "https://openrouter.ai/terms");
    if (action == "pricing") return open(groq ? "https://console.groq.com/docs/models" : "https://openrouter.ai/pricing");
    if (groq && action == "limits") return open("https://console.groq.com/docs/rate-limits");
    if (action == "modelTerms") return open(groq ? "https://huggingface.co/openai/gpt-oss-120b/blob/main/USAGE_POLICY" :
                                                   "https://openrouter.ai/docs/guides/privacy/data-collection");
  }
  if (action != "login" && action != "disconnect") return false;
  auto status = statuses_[provider_];
  if (!status) return true;
  const auto items = OptionsFor(status);
  auto item = std::find_if(items.begin(), items.end(), [&](const auto& row) { return row.id == service; });
  if (item == items.end()) return true;
  std::string question = item->guided ? item->name : service;
  if (action == "login") {
    if (!Ready(status) || !item->accepts_key || !item->state.empty()) return true;
    if (service == "google") question += " の両規約に同意して本人のキーを登録しますか？（18 歳以上・提供地域内・業務用）";
    else if (service == "groq") question += " の規約に同意して本人のキーを登録しますか？（18 歳以上・開発業務用）";
    else if (service == "openrouter") question += " とモデルの規約に同意して本人のキーを登録しますか？（18 歳以上）";
    else question += " とモデルの規約、料金、データの扱いに同意して本人のキーを登録しますか？";
  } else {
    if (item->state != "managed") return true;
    question += " のキーを OpenCode から削除しますか？ 他のアプリにも影響します。";
  }
  // Only the native confirmation can set termsAccepted. The separate
  // password dialog belongs to the supervisor, outside the CEF renderer.
  owner_->AskProvider(question, [weak = weak_from_this(), generation = generation_, action, service](bool ok) {
    auto tab = weak.lock();
    if (!ok || !tab || !tab->visible_ || !tab->settings_ || !tab->OpenCode() ||
        tab->busy_ || generation != tab->generation_) return;
    tab->Setup("opencode", action, false, service);
  });
  return true;
}

void AgentTab::DescribeConnections(SettingsDocument& doc, Dict status) {
  doc.Group("connections", "OpenCode の接続先", "接続先はこの PC の OpenCode で共有します。", "agent");
  doc.Row("接続方法", "CLI では /connect で接続先を選択し、完了後に再確認してください。", {
    SettingLink(doc, "接続手順", {"connectGuide"}, "link"),
    SettingLink(doc, "OpenCode の利用規約", {"opencodeTerms"}, "link")
  });
  doc.Row("提供元", {}, {
    doc.Button(adding_connection_ ? "設定済みのみ表示" : "接続先を追加", [this] {
      adding_connection_ = !adding_connection_;
      connection_filter_.clear();
      Display();
    }, "link", {}, !busy_)
  });
  if (adding_connection_) doc.Row("接続先の検索", {}, {
    doc.Search(connection_filter_, [this](const std::string& text) { EditPreference("connectionFilter", text); }, !busy_),
    doc.Button("クリア", [this] { EditPreference("connectionFilter", ""); }, "link", {}, !busy_ && !connection_filter_.empty())
  });
  bool found = false;
  for (const auto& item : OptionsFor(status)) {
    const auto& service = item.id;
    const auto search = service + " " + item.name + (service == "google" ? " Gemini API" : "");
    if (adding_connection_ ? !MatchesAgentSearch(search, connection_filter_) : item.state.empty()) continue;
    found = true;
    std::vector<Dict> actions;
    auto link = [&](const std::string& name, const std::string& command) {
      actions.push_back(SettingLink(doc, name, {command, service}, "link"));
    };
    if (item.guided) {
      link(item.state.empty() ? "キーを発行" : "キーを管理", "keys");
      link(service == "google" ? "Gemini API 追加規約" : "利用規約", "terms");
      link(service == "google" ? "Google API 規約" : service == "groq" ? "GPT-OSS の条件" : "データの扱い", "modelTerms");
      link("料金", "pricing");
      if (service == "groq") link("利用上限", "limits");
      if (service == "google") link("提供地域", "regions");
    }
    if (item.state == "managed") {
      actions.push_back(SettingLink(doc, "キーを削除…", {"disconnect", service}, "secure"));
    } else if (item.state.empty()) {
      if (item.accepts_key && Ready(status))
        actions.push_back(SettingLink(doc, "キーを登録…", {"login", service}, "secure"));
      if (item.cli_login || !item.accepts_key) link("接続手順", "connectGuide");
    }
    const auto state = item.state == "managed" ? "キー登録済み" : item.state == "external" ? "OpenCode で設定済み" : "未接続";
    doc.Row(item.name, service + " · " + state, std::move(actions));
  }
  if (!found) doc.Row(adding_connection_ ? "一致する接続先がありません" : "設定済みの接続先はありません");
}

std::string AgentTab::Connections(Dict status) {
  std::string html = "<div class=\"row\"><h3>接続先</h3>";
  if (status->GetList("models")) html += LinkTo("チャットを開く", {"chat"}, "primary");
  html += "</div><p>接続先はこの PC の OpenCode で共有します。接続後は「モデルと会話」で既定のモデルと表示する候補を選びます。</p>";
  auto render = [&](const ConnectionOption& item) {
    const auto& service = item.id;
    html += "<div class=\"row choice\"><span><b>" + SourceIcon(service) + Escape(item.name) + "</b><br><small>";
    if (service == "google") html += "Gemini API　";
    if (!item.guided) html += Escape(service) + "　";
    if (item.state == "managed") html += "キー登録済み";
    else if (item.state == "external") html += "OpenCode で設定済み";
    else html += "未接続";
    html += "</small></span><div class=\"options\">";
    if (item.guided) html += LinkTo(item.state.empty() ? "キーを発行 ↗" : "キーを管理 ↗", {"keys", service});
    if (item.state == "managed") html += LinkTo("キーを削除…", {"disconnect", service});
    if (item.state.empty()) {
      if (item.accepts_key && Ready(status)) html += LinkTo("キーを登録…", {"login", service}, "selected");
      if (item.cli_login || !item.accepts_key) html += LinkTo("接続手順 ↗", {"connectGuide"});
    }
    html += "</div></div>";
    if (!item.guided) return;
    html += "<details><summary>利用条件と料金</summary><small>";
    if (service == "google") {
      html += "18 歳以上の開発者の業務・専門用途向けです。18 歳未満が利用する可能性のあるアプリは対象外です。"
              "EEA・英国・スイスの利用者に提供する場合は有料サービスに限られます。無料枠ではコード、会話や回答がサービス改善や人による確認に使われる場合があります。機密情報や個人情報を送信しないでください。";
    } else if (service == "groq") {
      html += "開発者・事業者向けです。一般消費者としては利用できません。料金や利用上限はモデルとプランによって異なります。";
    } else html += "料金やデータの取り扱いはモデルと転送先によって異なります。";
    html += "</small><nav>" + LinkTo(service == "google" ? "Gemini API 追加規約 ↗" : "利用規約 ↗", {"terms", service}) +
            LinkTo(service == "google" ? "Google API 規約 ↗" : service == "groq" ? "GPT-OSS の条件 ↗" : "データの扱い ↗", {"modelTerms", service}) +
            LinkTo("料金 ↗", {"pricing", service});
    if (service == "groq") html += LinkTo("利用上限 ↗", {"limits", service});
    if (service == "google") html += LinkTo("提供地域 ↗", {"regions", service});
    html += "</nav>";
    if (service == "groq")
      html += "<small>Groq は Groq LLC またはその関連会社の商標です。掲載は同社との提携や推奨を意味しません。</small>";
    html += "</details>";
  };
  const auto items = OptionsFor(status);
  size_t count = 0;
  for (const auto& item : items) {
    if (!item.state.empty()) render(item);
    else ++count;
  }
  if (count) {
    html += count == items.size() || !connection_filter_.empty() ? "<details open>" : "<details>";
    html += "<summary>接続先を追加（" + std::to_string(count) + "）</summary>";
    html += "<nav>" + LinkTo(connection_filter_.empty() ? "名前または ID で検索…" : "検索　" + connection_filter_, {"findConnection"});
    if (!connection_filter_.empty()) html += LinkTo("クリア", {"clearConnection"});
    html += "</nav><div class=\"choices\">";
    bool matches = false;
    for (const auto& item : items) {
      if (!item.state.empty()) continue;
      const auto search = item.id + " " + item.name + (item.id == "google" ? " Gemini API" : "");
      if (!MatchesAgentSearch(search, connection_filter_)) continue;
      render(item);
      matches = true;
    }
    if (!matches) html += "<p>一致する接続先がありません。</p>";
    html += "</div></details>";
  }
  if (!status->GetList("integrations"))
    html += "<p>接続先の一覧を取得できませんでした。一覧にない接続先は OpenCode で設定し、「再確認」を押してください。</p>";
  html += "<p>OAuth や追加設定が必要な場合は、この PC の OpenCode で /connect を入力し、接続先を選んで認証後に「再確認」を押してください。</p>";
  html += LinkTo("OpenCode での認証と接続手順 ↗", {"connectGuide"}) + LinkTo("OpenCode の利用規約 ↗", {"opencodeTerms"});
  return html;
}
}  // namespace gargantua
