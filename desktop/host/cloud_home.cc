#include "window.h"
#include "browser.h"
#include "static_view.h"

namespace gargantua {
namespace {
constexpr auto kRoot = "https://home.gargantua.invalid/";

}  // namespace

void Window::SyncHome(Dict cloud) {
  const std::string version = cloud && cloud->GetBool("approved")
      ? Text(cloud->GetDictionary("home"), "version") : "";
  if (version == home_version_) return;
  home_version_ = version;
  if (custom_home_) {
    if (custom_home_->IsValid() && custom_home_->IsAttached()) panel_->RemoveChildView(custom_home_);
    custom_home_ = nullptr;
  }
  if (version.empty()) return;
  auto request = Object();
  request->SetString("version", version);
  connection->Call("cloud.assets", request, [self = Ref<Window>(this), version](Dict data) {
    if (self->closing_ || version != self->home_version_) return;
    auto files = data->GetDictionary("files");
    if (!files || !files->HasKey("index.html")) return;
    auto create = [self, version, files = files->Copy(false)](Ref<CefRequestContext> context) {
      if (self->closing_ || version != self->home_version_ || self->custom_home_) return;
      self->custom_home_ = StaticView(context, kRoot, files, [self, version](const std::string& target) {
        if (!self->closing_ && self->home_version_ == version && WebURL(target) && !target.starts_with(kRoot)) {
          self->OpenTab(target);
        }
      });
      if (!self->custom_home_) return;
      self->panel_->AddChildView(self->custom_home_);
      self->ShowContent();
    };
    if (self->home_context_) {
      create(self->home_context_);
      return;
    }
    auto cache = Text(data, "cache");
    if (cache.empty() || self->connection->ephemeral) return;
    self->home_context_ = StaticContext(cache, std::move(create));
  });
}
}  // namespace gargantua
