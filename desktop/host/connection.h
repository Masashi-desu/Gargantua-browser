#pragma once

#include "platform.h"
#include "include/cef_values.h"

#include <condition_variable>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <thread>

namespace gargantua {

using Dict = CefRefPtr<CefDictionaryValue>;
using List = CefRefPtr<CefListValue>;
inline Dict Object() { return CefDictionaryValue::Create(); }
inline std::string Text(Dict value, const char* key) {
  return value ? value->GetString(key).ToString() : std::string();
}
void OnUI(std::function<void()> action, int delay_ms = 0);
void OnFileThread(std::function<void()> action);

class Connection final : public std::enable_shared_from_this<Connection> {
 public:
  using Reply = std::function<void(Dict)>;
  using Notice = std::function<void(const std::string&)>;

  ~Connection();
  bool Handshake();
  void Start(Notice notify);
  void Call(const std::string& method, Dict params, Reply then = {});
  void Stop();
  std::string profile;
  std::string root, home;
  bool ephemeral = false;

 private:
  void Receive(std::string message);
  void Lost();
  bool WriteFrame(const std::string& data);
  bool ReadFrame(std::string& data);
  Pipes pipes_;
  std::thread reader_;
  std::thread writer_;
  std::atomic<bool> stopped_{false};
  std::condition_variable changed_;
  std::mutex mutex_;
  std::deque<std::string> outgoing_;
  std::map<std::string, Reply> pending_;
  Notice notify_;
  bool lost_ = false;
};
}  // namespace gargantua
