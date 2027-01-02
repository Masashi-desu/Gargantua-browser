#include "agent_tab.h"

#include <algorithm>
#include <iterator>

namespace gargantua {
std::string AgentTab::Name(const std::string& key) {
  if (key == "opencode") return "OpenCode";
  return key == "grok" ? "Grok Build" : "Codex";
}
namespace {
std::string Summary(Dict item) {
  if (!item) return "未確認";
  if (!item->GetBool("enabled")) return "オフ";
  if (item->GetBool("canInstall")) return "未インストール";
  if (!Text(item, "error").empty()) return "要確認";
  if (Text(item, "provider") == "opencode" && item->GetList("models"))
    return std::to_string(item->GetList("models")->GetSize()) + " 件のモデル";
  if (item->GetType("signedIn") == VTYPE_BOOL) {
    return item->GetBool("signedIn") ? "サインイン済み" : "未ログイン";
  }
  return Text(item, "accountLabel").empty() ? "インストール済み" : Text(item, "accountLabel");
}
std::string Failure(const std::string& error) {
  if (error.empty()) return {};
  if (error == "verification") return "公式インストーラーの内容が変わったため、実行しませんでした。公式手順をご利用ください。";
  if (error == "invalidKey") return "発行元と推論用 API キーの形式をご確認ください。";
  if (error == "cancelled") return "操作をキャンセルしました。";
  if (error == "missing") return "実行ファイルの指定を確認してください。";
  if (error == "noModels") return "モデルが見つかりません。OpenCode の接続先とバージョンを確認してください。";
  if (error == "unsupported") return "この CLI の動作を確認できません。バージョンと実行ファイルを確認してください。";
  if (error == "busy") return "実行中の処理が終了してから、もう一度お試しください。";
  if (error == "timeout") return "処理がタイムアウトしました。再確認してください。";
  return "操作が完了しませんでした。接続と公式手順をご確認ください。";
}
}  // namespace

std::string AgentTab::Address() const {
  return settings_ ? "gargantua://settings/providers" : "gargantua://agents";
}
std::string AgentTab::Title() const {
  return settings_ ? "エージェントハーネス" : "エージェント";
}
std::string AgentTab::ProviderName() const { return Name(provider_); }

void AgentTab::Mode(bool settings) {
  if (busy_) return;
  if (settings == settings_) { if (visible_) Reload(); return; }
  owner_->DismissEdit();
  ++generation_;
  settings_ = settings;
  notice_.clear();
  error_.clear();
  if (started_) Display();
  if (visible_) {
    owner_->Update(true);
    Reload();
  }
  owner_->Refresh();
}

void AgentTab::ClearWorkspace() {
  Choose("", "");
  projects_.clear();
  hidden_.clear();
  collapsed_.clear();
  added_.clear();
  cursor_.clear();
  pending_text_.clear();
  notice_.clear();
  managing_ = false;
  shared_ = true;
  models_.clear();
  default_model_.clear();
  model_filter_.clear();
  connection_filter_.clear();
  adding_connection_ = false;
  show_models_ = false;
}

void AgentTab::SwitchProvider(const std::string& key) {
  if (busy_ || provider_ == key || std::find(std::begin(providers), std::end(providers), key) == std::end(providers)) return;
  owner_->DismissEdit();
  ClearWorkspace();
  provider_ = key;
  Display();
  if (!settings_) Reload();
}

void AgentTab::SetExecutable(const std::string& path) {
  if (!visible_ || !settings_ || busy_ || !statuses_[provider_]) return;
  Configure(statuses_[provider_]->GetBool("enabled"), path);
}

void AgentTab::Configure(bool enabled, const std::string& path) {
  auto options = Object();
  options->SetBool("enabled", enabled);
  if (!path.empty()) options->SetString("executable", path);
  auto p = Object();
  p->SetString("provider", provider_);
  p->SetBool("confirmed", true);
  p->SetDictionary("options", options);
  ClearWorkspace();
  busy_ = true;
  setup_operation_ = "check";
  Display();
  Call("harness.configure", p, [](AgentTab& tab, Dict) {
    tab.Setup(tab.provider_, "check");
  });
}

void AgentTab::ProviderCommand(const std::string& action, const std::string& service) {
  if (action == "reload") { Reload(); return; }
  if (action == "models" || action == "overview") {
    show_models_ = action == "models";
    notice_.clear();
    Display();
    return;
  }
  if (OpenCode()) {
    if (ConnectionCommand(action, service)) return;
    if (action == "guide" || action == "modelGuide") {
      owner_->OpenTab(action == "guide" ? "https://opencode.ai/docs/" : "https://opencode.ai/docs/models/");
      return;
    }
  }
  if (action == "modelGuide") {
    owner_->OpenTab(provider_ == "grok" ?
        "https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-pager/docs/user-guide/11-custom-models.md" :
        "https://developers.openai.com/codex/config-reference/");
    return;
  }
  if (action == "guide") {
    owner_->OpenTab(provider_ == "grok" ? "https://x.ai/build" : "https://developers.openai.com/codex/cli/");
    return;
  }
  auto status = statuses_[provider_];
  if (!status) return;
  if (action == "path") { owner_->AskExecutable(Text(status, "path")); return; }
  std::string question = ProviderName();
  if (OpenCode() && action == "install") {
    question = "OpenCode をこの PC にインストールしますか？";
  } else if (OpenCode() && action == "update") {
    question = "OpenCode CLI を更新しますか？ ほかのアプリにも影響する場合があります。";
  } else if (action == "login") question += " のログイン画面をブラウザで開きますか？";
  else if (action == "install") {
    question += provider_ == "grok" ? " を x.ai からインストールしますか？" :
                                     " を chatgpt.com からインストールしますか？";
  } else if (action == "update") question += " を更新しますか？ ほかのアプリの処理にも影響する場合があります。";
  else if (action == "toggle") question += status->GetBool("enabled") ?
      " をオフにして実行中の会話を中断しますか？" : " のモデルと会話をこの PC の全プロフィールと外部操作を許可した「自分の端末」で使いますか？ モデルによって料金が発生します。";
  else if (action == "auto") question += " の実行ファイルを自動検出に戻しますか？";
  else return;
  // Installation and changes need a separate native confirmation. A document
  // link alone cannot initiate them, or choose an executable or CLI arguments.
  owner_->AskProvider(question, [weak = weak_from_this(), generation = generation_, action, service, status](bool ok) {
    auto tab = weak.lock();
    if (!ok || !tab || !tab->visible_ || !tab->settings_ || tab->busy_ || generation != tab->generation_) return;
    if (action == "toggle") tab->Configure(!status->GetBool("enabled"), Text(status, "executable"));
    else if (action == "auto") tab->Configure(status->GetBool("enabled"), "");
    else tab->Setup(tab->provider_, action, false, service);
  });
}

void AgentTab::Setup(const std::string& key, const std::string& operation, bool refresh_all, const std::string& service) {
  ++generation_;
  busy_ = true;
  setup_operation_ = operation;
  error_.clear();
  notice_.clear();
  Display();
  auto p = Object();
  p->SetString("provider", key);
  p->SetString("operation", operation);
  if (key == "opencode" && (operation == "login" || operation == "disconnect")) {
    p->SetString("connection", service);
    if (operation == "login") p->SetBool("termsAccepted", true);
    p->SetString("expectedPath", Text(statuses_[key], "path"));
  }
  p->SetBool("confirmed", operation != "check");
  Call("harness.setup", p, [key, refresh_all](AgentTab& tab, Dict start) {
    const auto ticket = Text(start, "ticket");
    if (ticket.empty()) tab.Error("unavailable");
    else tab.PollSetup(key, ticket, refresh_all);
  });
}

void AgentTab::PollSetup(const std::string& key, const std::string& ticket, bool refresh_all) {
  auto p = Object();
  p->SetString("ticket", ticket);
  Call("harness.poll", p, [key, refresh_all, ticket](AgentTab& tab, Dict poll) {
    auto result = poll->GetDictionary("result");
    if (!result) { tab.PollSetup(key, ticket, refresh_all); return; }
    const auto previous = tab.statuses_[key];
    const auto error = Text(result, "error");
    if (previous && (error == "busy" || error == "cancelled" || error == "invalidKey")) tab.error_ = Failure(error);
    else tab.statuses_[key] = result->Copy(false);
    if (refresh_all) {
      const auto found = std::find(std::begin(providers), std::end(providers), key);
      if (found != std::end(providers) && std::next(found) != std::end(providers)) {
        tab.Setup(*std::next(found), "check", true);
        return;
      }
    }
    if (error.empty()) {
      if (tab.setup_operation_ == "update") {
        tab.notice_ = Text(previous, "version") == Text(result, "version") ?
            "アップデートを確認しました。バージョンに変更はありません。" : "アップデートしました。";
      } else if (tab.setup_operation_ == "login") tab.notice_ = tab.OpenCode() ?
          "キーを登録しました。最初の送信時に接続を確認します。" : "ログインを完了しました。";
      else if (tab.setup_operation_ == "disconnect") tab.notice_ = "OpenCode からキーを削除しました。";
      else if (tab.setup_operation_ == "install") tab.notice_ = "インストールしました。";
    }
    tab.setup_operation_.clear();
    tab.busy_ = false;
    tab.Display();
  }, setup_operation_ == "check" ? 90 : 300);
}

Dict AgentTab::SettingLink(SettingsDocument& doc, const std::string& title, Link link, const std::string& kind) {
  bool enabled = !busy_ || link.command == "cancel";
  return doc.Button(title, [self = shared_from_this(), link] { self->Follow(link); }, kind, {}, enabled);
}

void AgentTab::DescribeProviders(SettingsDocument& doc) {
  doc.Group("harness", "ハーネス", "この PC のすべてのプロフィールで共通です。", "agent");
  SettingsDocument::Options choices;
  for (const auto* key : providers) choices.emplace_back(key, Name(key));
  doc.Row("使用するハーネス", {}, {
    doc.Select("ハーネス", provider_, choices, [this](const auto& key) { SwitchProvider(key); }, !busy_),
    SettingLink(doc, "再確認", {"reload"}, "link")
  });
  auto item = statuses_[provider_];
  if (busy_) {
    if (setup_operation_ == "login")
      doc.Row("ログインを完了してください。", {}, {SettingLink(doc, "キャンセル", {"cancel"})});
    else doc.Row(setup_operation_ == "install" ? "インストール中…" : setup_operation_ == "update" ? "更新中…" : "確認中…");
  } else {
    const auto issue = error_.empty() ? Failure(Text(item, "error")) : error_;
    if (!issue.empty()) doc.Row(issue);
    if (!notice_.empty()) doc.Row(notice_);
  }
  if (!item) return;
  auto info = Summary(item);
  if (!Text(item, "version").empty()) info += " · v" + Text(item, "version");
  if (!OpenCode() && item->GetBool("signedIn") && !Text(item, "accountLabel").empty())
    info += " · " + Text(item, "accountLabel");
  const bool enabled = item->GetBool("enabled");
  doc.Row(ProviderName(), info, {
    doc.Toggle("この PC で使用", enabled, [this] { Follow({"toggle"}); }, {}, !busy_)
  });
  if (!enabled) {
    doc.Row("有効にすると、この PC のモデルと会話を利用できます。");
    return;
  }
  const bool can_select = !OpenCode() || item->GetList("models");
  if (!can_select) show_models_ = false;
  if (show_models_) {
    doc.Row("モデルと会話", {}, {SettingLink(doc, "セットアップに戻る", {"overview"}, "link")});
    DescribeModels(doc, item);
    return;
  }
  std::vector<Dict> setup;
  if (can_select) setup.push_back(SettingLink(doc, "モデルと会話", {"models"}, "link"));
  if (item->GetBool("canInstall")) {
    setup.push_back(SettingLink(doc, "インストール…", {"install"}, "secure"));
  } else if (!Text(item, "path").empty()) {
    const bool signed_in = item->GetBool("signedIn");
    if (OpenCode() ? item->GetList("models") != nullptr :
        (Text(item, "error").empty() && (signed_in || item->GetType("signedIn") != VTYPE_BOOL)))
      setup.push_back(SettingLink(doc, "チャットを開く", {"chat"}, "link"));
    if (!OpenCode()) setup.push_back(SettingLink(doc, signed_in ? "再ログイン…" : "ログイン…", {"login"}, "secure"));
    setup.push_back(SettingLink(doc, "アップデート…", {"update"}, "secure"));
  }
  setup.push_back(SettingLink(doc, "公式のセットアップ手順", {"guide"}, "link"));
  doc.Row("セットアップ", {}, std::move(setup));

  const auto custom = Text(item, "executable");
  std::vector<Dict> paths;
  paths.push_back(doc.Input("設定", custom, "信頼できる CLI の絶対パス", [this](const std::string& path) {
    if (path.empty()) return;
    owner_->AskProvider(ProviderName() + " で次の実行ファイルを使用しますか？\n" + path,
                        [weak = weak_from_this(), path](bool ok) {
      if (auto self = weak.lock(); self && ok) self->SetExecutable(path);
    });
  }, false, !busy_));
  if (!custom.empty()) paths.push_back(SettingLink(doc, "自動検出に戻す", {"auto"}, "secure"));
  doc.Row("実行ファイル", Text(item, "path"), std::move(paths));
  if (!Text(item, "config").empty()) doc.Row("設定フォルダ", Text(item, "config"));
  if (owner_->SourceAgent() && owner_->SourceAgent()->provider_ == provider_) DescribeProjects(doc);
  if (OpenCode() && !Text(item, "path").empty()) DescribeConnections(doc, item);
}

void AgentTab::DescribeProjects(SettingsDocument& doc) {
  auto chat = owner_->SourceAgent();
  const bool ready = !busy_ && !chat->busy_ && chat->approval_.empty();
  doc.Group("projects", "プロジェクトと会話", chat->error_, "conversation");
  doc.Row("プロジェクトを追加", {}, {
    doc.Input("追加", {}, "フォルダの絶対パス", [this, chat](const std::string& path) {
      if (path.empty() || owner_->SourceAgent() != chat || chat->busy_) return;
      owner_->AskProvider(ProviderName() + " でこのフォルダを使用しますか？\n" + path,
                          [this, chat, path](bool ok) {
        if (ok && owner_->SourceAgent() == chat) {
          chat->Add(path);
          owner_->Select(chat->id);
        }
      });
    }, false, ready)
  });
  doc.Row("表示設定の範囲", "非表示にしてもアクセス権は変わりません。", {
    doc.Toggle("全プロフィールで共通", chat->shared_, [chat] {
      auto options = Object();
      options->SetBool("shared", !chat->shared_);
      chat->Settings(options, false);
    }, {}, ready)
  });
  if (!chat->models_.empty()) {
    SettingsDocument::Options choices = {{"", "既定のモデル"}};
    for (const auto& model : chat->models_) choices.emplace_back(model.id, model.name);
    doc.Row("現在の会話", {}, {
      doc.Select("使用するモデル", chat->selected_model_, choices, [chat, this](const std::string& model) {
        chat->selected_model_ = model;
        Display();
      }, ready && chat->turn_.empty())
    });
  }
  auto visibility = [&](const std::string& key) {
    const bool hidden = chat->hidden_.contains(key);
    return doc.Toggle("表示", !hidden, [chat, key, hidden] {
      auto options = Object();
      options->SetString("item", key);
      options->SetBool("hidden", !hidden);
      chat->Settings(options, false);
    }, {}, ready);
  };
  for (const auto& project : chat->projects_) {
    doc.Row(project.name, project.location, {visibility(project.id)});
    for (const auto& session : project.sessions)
      doc.Row(session.title, project.name, {visibility("s-" + session.id)});
  }
  if (!chat->cursor_.empty()) {
    doc.Row("過去の会話", {}, {doc.Button("さらに読み込む", [chat] { chat->ListProjects(true); }, "link", {}, ready)});
  }
}

void AgentTab::ShowProviders() {
  std::string html = R"HTML(<!doctype html><html lang="ja"><meta charset="utf-8">
<style>
*{box-sizing:border-box}body{margin:0;background:#f5f7fc;color:#1b2239;font:14px/1.6 system-ui,sans-serif}
main{margin:32px auto;padding:0 24px;max-width:990px}h1,h2,h3,p{margin:0 0 8px}h1{font-size:22px}
h2{font-size:19px}h3{font-size:15px}.row{display:flex;align-items:center;justify-content:space-between;gap:8px}
main>section{margin:20px 0 12px;display:grid;grid-template-columns:220px minmax(0,1fr);background:white;
border:1px solid #dfe4f1;border-radius:14px}aside{padding:10px;border-right:1px solid #dfe4f1}article{padding:24px}
a{text-decoration:none;display:inline-block;padding:6px 10px;border-radius:8px;color:#284ab5;cursor:pointer}
a:hover,a:focus-visible,.selected{color:#2348ba;background:#e7edff}.primary{color:white;background:#3457c9}
.primary:hover{color:white;background:#2743a2}aside a{display:block;padding:12px;margin-bottom:6px}
.enabled{display:flex;align-items:center;gap:9px;color:#263553}
.enabled:after{content:"";width:34px;height:20px;border-radius:10px;background:
radial-gradient(circle at 10px 10px,white 7px,transparent 8px),#838da4}
.enabled[aria-checked=true]:after{background:radial-gradient(circle at 24px 10px,white 7px,transparent 8px),#3457c9}
strong{color:#1b2239;font-size:15px}small,p{color:#586584}small{font-size:13px}
hr{border:0;border-top:1px solid #e3e7f1;margin:18px 0}.on{color:#087850}.off{color:#a06013}
code{display:block;overflow-wrap:anywhere;padding:9px 12px;margin:4px 0 12px;background:#f5f7fc;border-radius:7px}
.options{display:flex;flex-wrap:wrap;justify-content:flex-end;gap:2px}.options a{padding:4px 7px}
nav{display:flex;align-items:center;gap:6px;flex-wrap:wrap;margin:8px 0 14px}nav .end{margin-left:auto}
.staged{position:sticky;top:0;background:white;padding:8px 0;border-bottom:1px solid #e3e7f1;z-index:1}
.choice{padding:9px 0;border-bottom:1px solid #eef1f7}.choice>span{flex:1;overflow-wrap:anywhere}
.choice .enabled{flex-shrink:0}details{margin-bottom:12px}summary{cursor:pointer;color:#284ab5}
details .choices{display:flex;flex-direction:column;max-height:270px;overflow:auto;overflow-wrap:anywhere}
article{min-width:0;overflow-wrap:anywhere}.provider-list{position:sticky;top:10px}.provider-list>div:first-child{padding-top:4px}
.alert{color:#923b19;background:#fff6df;padding:10px;border-radius:7px;margin-top:12px}
@media(max-width:675px){main>section{display:block}aside{border:none}.provider-list{position:static;display:grid;grid-template-columns:1fr 1fr}.provider-list>div{flex:1}
main{margin:15px auto;padding:0 12px}article{padding:16px}}
.llm{background:#f0f3fa;margin:5px 0;padding:8px 10px;border-radius:7px;color:#253453;overflow-wrap:anywhere}
.llm span{float:right;font-size:12px;font-weight:400;color:#586584}
summary:has(.route){display:flex;align-items:center;gap:7px}
summary:has(.route):before{content:"▸"}details[open]>summary:has(.route):before{content:"▾"}
.route{display:inline-block;vertical-align:middle;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}
.active-model .model-name{display:flex;min-width:0;white-space:pre}
.active-model .model-name>span{min-width:0;overflow:hidden;text-overflow:ellipsis}
.active-model .model-name>span:last-child{flex-shrink:0}
.llm-group{margin:0;display:block}.llm-group>a{display:block}
.choices .llm{position:sticky;top:0}.choices>*{flex-shrink:0}
article>.llm-group>.llm{position:sticky;top:0}article:has(.staged)>.llm-group>.llm{top:50px}
</style>)HTML";
  html += "<main>";
  html += "<div class=\"row\"><h1>エージェントハーネス</h1>";
  html += LinkTo("再確認", {"reload"}) + "</div><p>この PC のすべてのプロフィールで共通です。</p><section><aside><div class=\"provider-list\">";
  for (const auto* key : providers) {
    const auto item = statuses_[key];
    const auto version = Text(item, "version");
    const bool via_open_code = std::string(key) == "opencode";
    const auto changed = preference_drafts_.contains(key) ? "  •" : "";
    html += "<div>" + LinkTo(Name(key) + (version.empty() ? "" : "  v" + version) + changed, {"select", key},
                           key == provider_ ? "selected" : "");
    html += item && (item->GetBool("signedIn") || (via_open_code && item->GetList("models"))) && Text(item, "error").empty() ? "<small class=\"on\">" : "<small class=\"off\">";
    const auto label = Text(item, "accountLabel");
    html += "　●  " + Escape(label.empty() || via_open_code ? Summary(item) : label) + "</small><hr></div>";
  }
  auto item = statuses_[provider_];
  html += "</div></aside><article><div class=\"row\"><h2>" + ProviderIcon(provider_) + ProviderName() + "</h2>";
  if (item) html += LinkTo("この PC で使用", {"toggle"}, "enabled");
  html += "</div>";
  if (busy_) {
    html += "<div class=\"alert\">";
    if (setup_operation_ == "login" && OpenCode()) html += "キーの登録をネイティブ画面で完了してください。";
    else if (setup_operation_ == "login") html += "ブラウザでログインを完了してください。" + LinkTo("キャンセル", {"cancel"});
    else if (setup_operation_ == "install") html += "インストール中…";
    else if (setup_operation_ == "update") html += "アップデート中…";
    else html += "確認中…";
    html += "</div>";
  } else {
    auto failure = error_.empty() ? Failure(Text(item, "error")) : error_;
    if (!failure.empty()) html += "<div class=\"alert\">" + Escape(failure) + "</div>";
    if (!notice_.empty()) html += "<p>" + Escape(notice_) + "</p>";
  }
  if (item) {
    html += "<small>" + Escape(Summary(item));
    if (OpenCode() && !Text(item, "version").empty()) html += " · v" + Escape(Text(item, "version"));
    if (!OpenCode() && item->GetBool("signedIn") && !Text(item, "accountLabel").empty()) {
      html += " · " + Escape(Text(item, "accountLabel"));
    }
    html += "</small><nav>";
    const bool can_select_models = item->GetBool("enabled") && (!OpenCode() || item->GetList("models"));
    if (!can_select_models) show_models_ = false;
    html += LinkTo("セットアップ", {"overview"}, show_models_ ? "" : "selected");
    if (can_select_models) html += LinkTo("モデルと会話", {"models"}, show_models_ ? "selected" : "");
    html += "</nav>";
    if (show_models_) html += ShowModels(item);
    else {
      if (!item->GetBool("enabled")) {
        html += "<p>有効にすると、この PC の " + ProviderName() +
                " を検出し、設定済みのモデルやセッションを利用できます。未導入の場合はインストール手順を表示します。</p>";
        html += LinkTo(ProviderName() + " を有効にする…", {"toggle"}, "primary") + "<hr>";
      } else {
        if (item->GetBool("canInstall")) {
          if (OpenCode()) html += "<h3>OpenCode のセットアップ</h3><p>OpenCode 2.7 以降の対応する 2.x 版を使用します。</p>";
          else html += "<h3>セットアップ</h3><p>公式インストーラーを検証し、この PC のユーザー環境にインストールします。シェルの設定が変わる場合があります。</p>";
          html += LinkTo("インストール…", {"install"}, "primary");
        } else if (!Text(item, "path").empty()) {
          const bool signed_in = item->GetBool("signedIn");
          if (OpenCode()) {
            html += Connections(item);
          } else {
            html += "<h3>アカウント</h3><p>";
            if (signed_in) html += "この PC の " + ProviderName() + " のログインを使います。";
            else if (!Text(item, "error").empty()) html += "ログイン状態を確認できませんでした。";
            else if (item->GetType("signedIn") != VTYPE_BOOL) html += "この PC の設定を使用します。";
            else html += "ログインはブラウザで完了します。";
            html += "</p>";
            if (Text(item, "error").empty() && (signed_in || item->GetType("signedIn") != VTYPE_BOOL)) {
              html += LinkTo("チャットを開く", {"chat"}, "primary");
            }
            html += LinkTo(signed_in ? "再ログイン…" : "ログイン…", {"login"}, signed_in ? "" : "primary");
          }
          html += "<hr><div class=\"row\"><span>バージョン　" + Escape(Text(item, "version")) + "</span>";
          html += LinkTo("アップデート…", {"update"});
          html += "</div>";
        }
        html += "<hr>";
      }
      html += "<h3>起動設定</h3><div class=\"row\">実行ファイル" + LinkTo("絶対パスを指定…", {"path"}) + "</div>";
      const auto path = Text(item, "path");
      const auto custom = Text(item, "executable");
      html += "<code>" + Escape(!custom.empty() ? custom : path.empty() ? "自動検出（" + (OpenCode() ? std::string("opencode") : provider_) + "）" : path) + "</code>";
      if (!custom.empty()) html += LinkTo("自動検出に戻す", {"auto"});
      if (!Text(item, "config").empty()) html += "設定フォルダ<code>" + Escape(Text(item, "config")) + "</code>";
    }
  }
  if (!show_models_) html += LinkTo("公式のセットアップ手順 ↗", {"guide"});
  html += "</article></section>";
  html += "<p>有効なエージェントハーネスは「自分の端末」からも使えます。一時共有はファイルのみです。</p>";
  html += LinkTo("エージェントタブに戻る", {"chat"});
  html += "</main></html>";
  Publish(html);
}
}  // namespace gargantua
