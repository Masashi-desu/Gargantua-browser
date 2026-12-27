#pragma once
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <string>

namespace gargantua {

// These are inherited anonymous pipes, never a public server or a named pipe.
// The native handles are non-inheritable before CEF spawns child processes.
class Pipes final {
 public:
  Pipes() = default;
  Pipes(const Pipes&) = delete;
  Pipes& operator=(const Pipes&) = delete;
  ~Pipes();

  bool Acquire();
  bool Read(void* destination, size_t size, const std::atomic<bool>& stopped);
  bool Write(const void* source, size_t size);

 private:
#ifdef _WIN32
  void* input_ = nullptr;
  void* output_ = nullptr;
#else
  int input_ = -1;
  int output_ = -1;
#endif
};

std::string NewId();
double UnixMillis();

}  // namespace gargantua
