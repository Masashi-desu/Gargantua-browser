#include "platform.h"

#include <array>
#include <chrono>
#include <cstdlib>
#include <utility>

#ifdef _WIN32
#include <windows.h>
#include <bcrypt.h>
#else
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <poll.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace gargantua {

double UnixMillis() {
  return static_cast<double>(std::chrono::duration_cast<std::chrono::milliseconds>(
      std::chrono::system_clock::now().time_since_epoch()).count());
}

std::string NewId() {
  std::array<unsigned char, 16> bytes{};
#ifdef _WIN32
  if (BCryptGenRandom(nullptr, bytes.data(), static_cast<ULONG>(bytes.size()),
                      BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
    std::abort();
  }
#else
  ssize_t n;
  do {
    n = getrandom(bytes.data(), bytes.size(), 0);
  } while (n < 0 && errno == EINTR);
  if (n != static_cast<ssize_t>(bytes.size())) std::abort();
#endif
  bytes[6] = (bytes[6] & 0xf) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  std::string id;
  constexpr char digits[] = "0123456789abcdef";
  for (size_t i = 0; i < bytes.size(); ++i) {
    if (i == 4 || i == 6 || i == 8 || i == 10) id += '-';
    id += digits[bytes[i] >> 4];
    id += digits[bytes[i] & 15];
  }
  return id;
}

#ifdef _WIN32
Pipes::~Pipes() {
  if (input_) CloseHandle(input_);
  if (output_) CloseHandle(output_);
}

bool Pipes::Acquire() {
  const auto source = GetStdHandle(STD_INPUT_HANDLE);
  const auto sink = GetStdHandle(STD_OUTPUT_HANDLE);
  if (GetFileType(source) != FILE_TYPE_PIPE || GetFileType(sink) != FILE_TYPE_PIPE) return false;
  auto duplicate = [](HANDLE handle, HANDLE* copy) {
    return DuplicateHandle(GetCurrentProcess(), handle, GetCurrentProcess(), copy,
                           0, FALSE, DUPLICATE_SAME_ACCESS);
  };
  if (!duplicate(source, &input_) || !duplicate(sink, &output_)) return false;
  SetHandleInformation(source, HANDLE_FLAG_INHERIT, 0);
  SetHandleInformation(sink, HANDLE_FLAG_INHERIT, 0);
  SetStdHandle(STD_INPUT_HANDLE, nullptr);
  SetStdHandle(STD_OUTPUT_HANDLE, nullptr);
  return true;
}
#else
Pipes::~Pipes() {
  if (input_ >= 0) close(input_);
  if (output_ >= 0) close(output_);
}
bool Pipes::Acquire() {
  struct stat in{}, out{};
  if (fstat(STDIN_FILENO, &in) || fstat(STDOUT_FILENO, &out) ||
      !S_ISFIFO(in.st_mode) || !S_ISFIFO(out.st_mode)) return false;
  input_ = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3);
  output_ = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3);
  int null_fd = open("/dev/null", O_RDWR | O_CLOEXEC);
  if (null_fd < 0 || input_ < 0 || output_ < 0) return false;
  bool ok = dup2(null_fd, STDIN_FILENO) >= 0 && dup2(null_fd, STDOUT_FILENO) >= 0;
  close(null_fd);
  std::signal(SIGPIPE, SIG_IGN);
  return ok;
}
#endif

bool Pipes::Read(void* destination, size_t size, const std::atomic<bool>& stopped) {
  auto* data = static_cast<uint8_t*>(destination);
  while (size > 0) {
    if (stopped) return false;
#ifdef _WIN32
    DWORD available = 0;
    if (!PeekNamedPipe(input_, nullptr, 0, nullptr, &available, nullptr)) return false;
    if (!available) {
      Sleep(10);
      continue;
    }
    DWORD n = 0;
    if (!ReadFile(input_, data, available < size ? available : static_cast<DWORD>(size), &n, nullptr)) return false;
#else
    pollfd fd{input_, POLLIN, 0};
    int ready = poll(&fd, 1, 100);
    if (!ready || (ready < 0 && errno == EINTR)) continue;
    if (ready < 0 || !(fd.revents & POLLIN)) return false;
    ssize_t n = read(input_, data, size);
    if (n < 0 && errno == EINTR) continue;
#endif
    if (n <= 0) return false;
    data += n;
    size -= n;
  }
  return true;
}

bool Pipes::Write(const void* source, size_t size) {
  const auto* data = static_cast<const uint8_t*>(source);
  while (size > 0) {
#ifdef _WIN32
    DWORD n = 0;
    if (!WriteFile(output_, data, static_cast<DWORD>(size), &n, nullptr)) return false;
#else
    ssize_t n = write(output_, data, size);
    if (n < 0 && errno == EINTR) continue;
#endif
    if (n <= 0) return false;
    data += n;
    size -= n;
  }
  return true;
}

}  // namespace gargantua
