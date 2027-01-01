#include "window.h"
#include "browser.h"
#include "common_ui.h"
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
  const auto generation = ++home_generation_;
  home_slot_.clear();
  if (desktop_home_ && desktop_home_->IsValid()) desktop_home_->GetHost()->CloseBrowser(true);
  desktop_home_ = nullptr;
  if (custom_home_) {
    if (custom_home_->IsValid() && custom_home_->IsAttached()) panel_->RemoveChildView(custom_home_);
    custom_home_ = nullptr;
  }
  if (version.empty()) return;
  auto request = Object();
  request->SetString("version", version);
  connection->Call("cloud.assets", request, [self = Ref<Window>(this), generation](Dict data) {
    if (self->closing_ || generation != self->home_generation_) return;
    auto files = data->GetDictionary("files");
    if (!files || !files->HasKey("index.html")) return;
    auto create = [self, generation, files = files->Copy(false)](Ref<CefRequestContext> context) {
      if (self->closing_ || generation != self->home_generation_ || self->custom_home_) return;
      auto open = [self, generation](const std::string& target) {
        if (!self->closing_ && self->home_generation_ == generation && WebURL(target) && !target.starts_with(kRoot))
          self->OpenTab(target);
      };
      if (self->common_) {
        // Approved files belong to a non-scriptable CEF surface, never a
        // Tauri document. Keep each parent alive until its child has closed.
        const auto slot = "home/" + std::to_string(generation);
        CefWindowInfo info;
        self->common_->Bind(slot, info);
        self->home_slot_ = slot;
        ++self->home_children_;
        StaticChild events{
          [self, slot](Ref<CefBrowser> browser) {
            if (self->closing_ || self->home_slot_ != slot) {
              browser->GetHost()->CloseBrowser(true);
              return;
            }
            self->desktop_home_ = browser;
            self->PublishDesktop();
          },
          [self, slot] {
            OnUI([self, slot] {
              if (!self->common_) return;
              if (self->home_slot_ == slot) {
                self->desktop_home_ = nullptr;
                self->home_slot_.clear();
                self->PublishDesktop();
              }
              self->common_->Release(slot);
              --self->home_children_;
              if (self->closing_ && self->pages_.empty() && !self->home_children_) self->CloseNext();
            });
          },
          [self, slot](const CefKeyboardInputEvent& event) {
            return !self->closing_ && self->home_slot_ == slot &&
                   self->common_->Active() && self->common_->HandleKey(event);
          }
        };
        if (!OpenStaticChild(info, context, kRoot, files, std::move(open), std::move(events))) {
          --self->home_children_;
          self->home_slot_.clear();
          self->common_->Release(slot);
          self->Status("ホームを表示できませんでした。");
        }
        return;
      }
      self->custom_home_ = StaticView(context, kRoot, files, std::move(open));
      if (!self->custom_home_) return;
      self->panel_->AddChildView(self->custom_home_);
      self->ShowContent();
      self->PublishDesktop();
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
