#include "GargantuaCEFProcessApp.h"

#include "include/cef_app.h"
#include "include/cef_command_line.h"
#include "include/cef_sandbox_mac.h"
#include "include/wrapper/cef_library_loader.h"

int main(int argc, char* argv[]) {
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }

  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }

  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefCommandLine> command_line = CefCommandLine::CreateCommandLine();
  command_line->InitFromArgv(argc, argv);
  CefRefPtr<CefApp> app;
  if (command_line->GetSwitchValue("type") == "renderer") {
    app = new GargantuaCEFProcessApp();
  }
  return CefExecuteProcess(main_args, app, nullptr);
}
