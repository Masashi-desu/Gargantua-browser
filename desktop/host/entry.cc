#include "connection.h"
#include "common_ui.h"
#include "window.h"

#include "include/cef_api_hash.h"
#include "include/cef_app.h"
#include "include/cef_version.h"
#include "include/cef_version_info.h"
#ifdef _WIN32
#include "include/cef_sandbox_win.h"
#endif
#include <cstdio>
#include <cstdlib>
#include <cstring>

namespace gargantua {
namespace {

class Application final : public CefApp, public CefBrowserProcessHandler {
 public:
  explicit Application(std::shared_ptr<Connection> connection) : connection_(std::move(connection)) {}
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }
  void OnContextInitialized() override { OpenWindow(connection_); }
  void OnScheduleMessagePumpWork(int64_t delay_ms) override { CommonUI::Schedule(delay_ms); }
 private:
  std::shared_ptr<Connection> connection_;
  IMPLEMENT_REFCOUNTING(Application);
};

bool MatchesLibrary() {
  const char* hash = cef_api_hash(CEF_API_VERSION, 0);
  if (!hash || std::strcmp(hash, CEF_API_HASH_PLATFORM) != 0) return false;
  const char* commit = cef_api_hash(CEF_API_VERSION, 2);
  if (!commit || std::strcmp(commit, CEF_COMMIT_HASH) != 0) return false;
  return cef_version_info(0) == CEF_VERSION_MAJOR && cef_version_info(1) == CEF_VERSION_MINOR &&
         cef_version_info(2) == CEF_VERSION_PATCH && cef_version_info(4) == CHROME_VERSION_MAJOR &&
         cef_version_info(5) == CHROME_VERSION_MINOR && cef_version_info(6) == CHROME_VERSION_BUILD &&
         cef_version_info(7) == CHROME_VERSION_PATCH;
}

int Run(const CefMainArgs& arguments, void* sandbox) {
  if (!MatchesLibrary()) {
    std::fputs("Gargantua: incompatible CEF library.\n", stderr);
    return 70;
  }
  const int code = CefExecuteProcess(arguments, nullptr, sandbox);
  if (code >= 0) {
#ifdef __linux__
    // The zygote changes its stack guard on fork. After CefExecuteProcess has
    // shut down a child, do not unwind frames from before the fork.
    std::_Exit(code);
#else
    return code;
#endif
  }
  auto connection = std::make_shared<Connection>();
  if (!connection->Handshake()) {
    std::fputs("Gargantua: host handshake rejected.\n", stderr);
    return 71;
  }
  const bool common = !connection->home.empty() && CommonUI::Load();
  CefSettings settings;
  settings.external_message_pump = common;
  settings.no_sandbox = false;
  settings.command_line_args_disabled = true;
  settings.log_severity = LOGSEVERITY_DISABLE;
  settings.persist_session_cookies = false;
  settings.background_color = CefColorSetARGB(255, 247, 248, 253);
  CefString(&settings.root_cache_path) = connection->root;
  if (!connection->ephemeral) {
#ifdef _WIN32
    CefString(&settings.cache_path) = connection->root + "\\Default";
#else
    CefString(&settings.cache_path) = connection->root + "/Default";
#endif
  }
  CefRefPtr<Application> app = new Application(connection);
  if (!CefInitialize(arguments, settings, app, sandbox)) return CefGetExitCode();
  int status = 0;
  if (common) status = CommonUI::Run(connection->home);
  else CefRunMessageLoop();
  connection->Stop();
  CefShutdown();
  return status;
}
}  // namespace
}  // namespace gargantua

#ifdef _WIN32
CEF_BOOTSTRAP_EXPORT int RunWinMain(HINSTANCE instance, LPWSTR, int, void* sandbox,
                                    cef_version_info_t* bootstrap) {
  if (!sandbox || !bootstrap || bootstrap->size < offsetof(cef_version_info_t, sandbox_compat_hash) +
      sizeof(bootstrap->sandbox_compat_hash) ||
      std::strncmp(bootstrap->sandbox_compat_hash, CEF_SANDBOX_COMPAT_HASH,
                   sizeof(bootstrap->sandbox_compat_hash)) != 0) return 72;
  return gargantua::Run(CefMainArgs(instance), sandbox);
}
#else
int main(int argc, char* argv[]) {
  return gargantua::Run(CefMainArgs(argc, argv), nullptr);
}
#endif
