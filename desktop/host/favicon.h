#pragma once

#include "include/cef_browser.h"
#include "include/cef_parser.h"

#include <functional>
#include <memory>
#include <string>
#include <utility>
#include <vector>

namespace gargantua {
// One loader per CEF browser. Downloads stay in its request context, with
// is_favicon set so CEF neither sends nor accepts cookies for these requests.
class FaviconLoader {
 public:
  using Changed = std::function<void(const std::string&)>;

  void Reset() {
    pending_.reset();
    fallback_.clear();
    candidates_.clear();
    changed_ = {};
  }

  void Begin(const CefString& page, Changed changed) {
    Reset();
    CefString root;
    if (!CefResolveURL(page, "/favicon.ico", root)) return;
    auto url = root.ToString();
    if (!url.starts_with("https://") && !url.starts_with("http://")) return;
    fallback_ = url;
    changed_ = std::move(changed);
  }

  void Finish(CefRefPtr<CefBrowser> browser) {
    if (candidates_.empty()) Update(browser, {});
  }

  void Update(CefRefPtr<CefBrowser> browser, const std::vector<CefString>& urls) {
    if (!changed_) return;
    std::vector<std::string> candidates;
    for (const auto& item : urls) {
      if (item.length() > 131072) continue;
      auto url = item.ToString();
      if (!url.starts_with("https://") && !url.starts_with("data:image/") &&
          !(url.starts_with("http://") && fallback_.starts_with("http://"))) continue;
      if (url != fallback_) candidates.push_back(std::move(url));
      if (candidates.size() == 4) break;
    }
    candidates.push_back(fallback_);
    if (candidates == candidates_) return;
    candidates_ = std::move(candidates);
    pending_ = std::make_shared<int>(browser->GetIdentifier());
    Load(browser, 0);
  }

 private:
  class Download final : public CefDownloadImageCallback {
   public:
    explicit Download(Changed completion) : completion_(std::move(completion)) {}
    void OnDownloadImageFinished(const CefString&, int status, CefRefPtr<CefImage> image) override {
      int width = 0, height = 0;
      auto png = image && status < 400 ? image->GetAsPNG(1, true, width, height) : nullptr;
      if (!png || width <= 0 || height <= 0 || width > 128 || height > 128 ||
          !png->GetSize() || png->GetSize() > 32768) return completion_({});
      std::string bytes(png->GetSize(), '\0');
      if (png->GetData(bytes.data(), bytes.size(), 0) != bytes.size()) return completion_({});
      completion_(CefBase64Encode(bytes.data(), bytes.size()).ToString());
    }
   private:
    Changed completion_;
    IMPLEMENT_REFCOUNTING(Download);
  };

  void Load(CefRefPtr<CefBrowser> browser, size_t index) {
    // Navigating, changing the icon list or closing the tab invalidates all
    // outstanding callbacks. CEF runs the callbacks on this same UI thread.
    std::weak_ptr<int> pending = pending_;
    browser->GetHost()->DownloadImage(candidates_[index], true, 32, false,
        new Download([this, pending, index](const std::string& png) {
          const auto id = pending.lock();
          if (!id) return;
          if (png.empty() && index + 1 < candidates_.size()) {
            if (auto owner = CefBrowserHost::GetBrowserByIdentifier(*id)) Load(owner, index + 1);
          } else {
            changed_(png);
          }
        }));
  }

  std::shared_ptr<int> pending_;
  std::string fallback_;
  std::vector<std::string> candidates_;
  Changed changed_;
};
}  // namespace gargantua
