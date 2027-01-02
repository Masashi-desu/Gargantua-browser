#include "connection.h"

#include "include/cef_api_hash.h"
#include "include/cef_parser.h"
#include "include/cef_task.h"
#include "include/cef_version.h"

#include <array>
#include <cstdio>
#include <utility>

namespace gargantua {
namespace {
constexpr size_t kMaxReply = 32 * 1024 * 1024;
constexpr size_t kMaxRequest = 256 * 1024;

class Work final : public CefTask {
 public:
  explicit Work(std::function<void()> body) : body_(std::move(body)) {}
  void Execute() override { body_(); }
 private:
  std::function<void()> body_;
  IMPLEMENT_REFCOUNTING(Work);
};

Dict Parse(const std::string& text) {
  auto root = CefParseJSON(text.data(), text.size(), JSON_PARSER_RFC);
  if (!root || root->GetType() != VTYPE_DICTIONARY) return nullptr;
  auto message = root->GetDictionary();
  return Text(message, "jsonrpc") == "2.0" ? message : nullptr;
}

std::string Request(const std::string& id, const std::string& method, Dict params) {
  auto request = Object();
  request->SetString("jsonrpc", "2.0");
  request->SetString("id", id);
  request->SetString("method", method);
  request->SetDictionary("params", params);
  auto meta = Object();
  meta->SetString("requestId", id);
  meta->SetString("traceId", NewId());
  meta->SetDouble("deadlineUnixMs", UnixMillis() + 30000);
  meta->SetInt("protocolVersion", 1);
  if (method == "tab.open" || method == "files.openTab" || method == "profile.create") {
    meta->SetString("idempotencyKey", id);
  }
  request->SetDictionary("meta", meta);
  auto root = CefValue::Create();
  root->SetDictionary(request);
  return CefWriteJSON(root, JSON_WRITER_OMIT_DOUBLE_TYPE_PRESERVATION).ToString();
}
}  // namespace

void OnUI(std::function<void()> action, int delay_ms) {
  if (delay_ms) CefPostDelayedTask(TID_UI, new Work(std::move(action)), delay_ms);
  else CefPostTask(TID_UI, new Work(std::move(action)));
}

void OnFileThread(std::function<void()> action) {
  CefPostTask(TID_FILE_USER_VISIBLE, new Work(std::move(action)));
}

bool Connection::WriteFrame(const std::string& data) {
  if (data.empty() || data.size() > kMaxRequest) return false;
  const uint32_t n = static_cast<uint32_t>(data.size());
  const std::array<uint8_t, 4> bytes{
      static_cast<uint8_t>(n >> 24), static_cast<uint8_t>(n >> 16),
      static_cast<uint8_t>(n >> 8), static_cast<uint8_t>(n)};
  return pipes_.Write(bytes.data(), 4) && pipes_.Write(data.data(), data.size());
}

bool Connection::ReadFrame(std::string& data) {
  std::array<uint8_t, 4> bytes{};
  if (!pipes_.Read(bytes.data(), bytes.size(), stopped_)) return false;
  size_t n = 0;
  for (auto b : bytes) n = (n << 8) | b;
  if (n == 0 || n > kMaxReply) return false;
  data.resize(n);
  return pipes_.Read(data.data(), data.size(), stopped_);
}

// Runs before Chromium opens the profile's data directory. No page exists yet.
bool Connection::Handshake() {
  if (!pipes_.Acquire()) return false;
  auto id = NewId();
  auto nonce = NewId();
  auto hello = Object();
  hello->SetInt("minVersion", 1);
  hello->SetInt("maxVersion", 1);
  hello->SetString("nonce", nonce);
  hello->SetString("cefVersion", CEF_VERSION);
  hello->SetInt("apiVersion", CEF_API_VERSION);
  std::string response;
  if (!WriteFrame(Request(id, "system.hello", hello)) || !ReadFrame(response)) return false;
  auto message = Parse(response);
  if (!message || Text(message, "id") != id) return false;
  auto result = message->GetDictionary("result");
  if (!result || result->GetInt("version") != 1 || Text(result, "nonce") != nonce ||
      Text(result, "engineId") != "org.gargantua.engine.chromium") return false;
  profile = Text(result, "profileId");
  root = Text(result, "root");
  home = Text(result, "home");
  ephemeral = result->GetBool("isEphemeral");
  return !root.empty() && !profile.empty();
}

void Connection::Start(Notice notify) {
  notify_ = std::move(notify);
  const auto weak = weak_from_this();
  auto closed = [weak] {
    OnUI([weak] { if (auto self = weak.lock()) self->Lost(); });
  };
  reader_ = std::thread([this, weak, closed] {
    std::string data;
    while (!stopped_ && ReadFrame(data)) {
      OnUI([weak, message = std::move(data)]() mutable {
        if (auto self = weak.lock()) self->Receive(std::move(message));
      });
    }
    if (!stopped_) closed();
  });
  writer_ = std::thread([this, closed] {
    while (!stopped_) {
      std::unique_lock lock(mutex_);
      changed_.wait(lock, [this] { return stopped_ || !outgoing_.empty(); });
      if (stopped_) break;
      auto message = std::move(outgoing_.front());
      outgoing_.pop_front();
      lock.unlock();
      if (!WriteFrame(message)) { closed(); break; }
    }
  });
}

void Connection::Call(const std::string& method, Dict params, Reply then) {
  if (stopped_ || lost_) return;
  if (pending_.size() >= 128) { Lost(); return; }
  auto id = NewId();
  auto message = Request(id, method, params);
  if (message.empty() || message.size() > kMaxRequest) {
    if (notify_) notify_("error.FrameTooLarge");
    return;
  }
  pending_.emplace(id, std::move(then));
  {
    std::lock_guard lock(mutex_);
    outgoing_.push_back(std::move(message));
  }
  changed_.notify_one();
}

void Connection::Receive(std::string data) {
  if (stopped_ || lost_) return;
  auto message = Parse(data);
  if (!message) { Lost(); return; }
  if (!message->HasKey("id")) {
    const auto name = Text(message, "method");
    if (notify_ && (name == "window.focus" || name == "window.changed" ||
                    name == "window.close" || name == "error.Unavailable")) notify_(name);
    return;
  }
  auto found = pending_.find(Text(message, "id"));
  if (found == pending_.end()) { Lost(); return; }
  auto reply = std::move(found->second);
  pending_.erase(found);
  if (auto error = message->GetDictionary("error")) {
    const auto kind = Text(error->GetDictionary("data"), "kind");
    if (notify_ && kind != "StaleContext" && kind != "UnknownTab") notify_("error." + kind);
    return;
  }
  auto result = message->GetDictionary("result");
  if (!result) { Lost(); return; }
  if (result->GetBool("close")) {
    if (notify_) notify_("window.close");
  } else if (reply) {
    // Nested CefValues are borrowed from the parsed message. UI and
    // session callbacks keep their snapshots past the end of this dispatch.
    reply(result->Copy(false));
  }
}

void Connection::Lost() {
  if (lost_ || stopped_) return;
  lost_ = true;
  pending_.clear();
  if (notify_) notify_("window.disconnected");
}

void Connection::Stop() {
  {
    std::lock_guard lock(mutex_);
    stopped_ = true;
  }
  changed_.notify_all();
  if (reader_.joinable()) reader_.join();
  if (writer_.joinable()) writer_.join();
  pending_.clear();
  notify_ = {};
}

Connection::~Connection() { Stop(); }

}  // namespace gargantua
