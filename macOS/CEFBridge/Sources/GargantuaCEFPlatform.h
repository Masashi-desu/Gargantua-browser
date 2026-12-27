#pragma once

#import <Foundation/Foundation.h>

#include <functional>
#include <map>
#include <string>
#include <utility>

#include "include/cef_browser.h"
#include "include/cef_download_handler.h"
#include "include/cef_permission_handler.h"

// This client runs on the CEF UI thread. Only the native host receives these
// events. No command is registered in the renderer or page message router.
class GargantuaCEFPlatform final : public CefPermissionHandler,
                                   public CefDownloadHandler {
 public:
  using Emit = std::function<void(NSDictionary*)>;

  GargantuaCEFPlatform(bool allow_download, Emit emit)
      : allow_download_(allow_download), emit_(std::move(emit)) {}

  bool OnRequestMediaAccessPermission(
      CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
      const CefString& origin, uint32_t flags,
      CefRefPtr<CefMediaAccessCallback> callback) override {
    constexpr uint32_t audio = CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE;
    constexpr uint32_t video = CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE;
    NSString* sender = Text(origin);
    if (!emit_ || media_ || !browser || browser->IsPopup() || !frame ||
        !frame->IsMain() || !frame->IsValid() || !flags ||
        (flags & ~(audio | video)) || ![sender hasPrefix:@"https://"]) {
      callback->Cancel();
      return true;
    }
    media_id_ = NSUUID.UUID.UUIDString;
    media_ = callback;
    media_flags_ = flags;
    emit_(@{ @"type" : @"mediaRequest", @"requestId" : media_id_,
             @"origin" : sender, @"url" : Text(frame->GetURL()),
             @"camera" : @((flags & video) != 0),
             @"microphone" : @((flags & audio) != 0) });
    return true;
  }

  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser>, uint64_t, const CefString&,
                              uint32_t, CefRefPtr<CefPermissionPromptCallback> callback) override {
    callback->Continue(CEF_PERMISSION_RESULT_DENY);
    return true;
  }

  bool CanDownload(CefRefPtr<CefBrowser> browser, const CefString& url,
                   const CefString&) override {
    if (!emit_ || !allow_download_ || !browser || browser->IsPopup()) return false;
    NSURLComponents* parts = [NSURLComponents componentsWithString:Text(url)];
    return parts.host.length > 0 && !parts.user && !parts.password &&
           ([parts.scheme isEqual:@"https"] || [parts.scheme isEqual:@"http"]);
  }

  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> item,
                        const CefString& suggested,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    if (!item->IsValid() || !CanDownload(browser, item->GetURL(), "") ||
        downloads_.size() >= 8 || downloads_.contains(item->GetId())) {
      return false;
    }
    NSString* request = NSUUID.UUID.UUIDString;
    downloads_.emplace(item->GetId(), Download{request, callback, nullptr});
    emit_(@{ @"type" : @"downloadRequest", @"requestId" : request,
             @"filename" : Text(suggested), @"url" : Text(item->GetURL()),
             @"mimeType" : Text(item->GetMimeType()), @"total" : @(item->GetTotalBytes()) });
    return true;
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    if (!emit_ || !item->IsValid()) return;
    const auto entry = downloads_.find(item->GetId());
    if (entry == downloads_.end()) return;
    auto& job = entry->second;
    job.control = callback;
    NSString* status = item->IsComplete() ? @"completed"
        : item->IsCanceled() ? @"cancelled"
        : item->IsInterrupted() ? @"failed" : @"downloading";
    NSString* request = job.identifier;
    if (item->IsInProgress()) {
      if (job.before) return;
    } else {
      downloads_.erase(entry);
    }
    emit_(@{ @"type" : @"downloadState", @"requestId" : request,
             @"state" : status, @"received" : @(item->GetReceivedBytes()),
             @"total" : @(item->GetTotalBytes()) });
  }

  bool Handle(NSDictionary* command) {
    NSString* name = command[@"command"];
    if ([name isEqual:@"mediaDecision"]) {
      if (media_ && [media_id_ isEqual:command[@"requestId"]]) {
        auto callback = std::move(media_);
        media_id_ = nil;
        if ([command[@"approved"] isEqual:@YES]) callback->Continue(media_flags_);
        else callback->Cancel();
      }
      return true;
    }
    if (![name isEqual:@"downloadDecision"]) return false;
    for (auto iter = downloads_.begin(); iter != downloads_.end(); ++iter) {
      auto& job = iter->second;
      if (!job.before || ![job.identifier isEqual:command[@"requestId"]]) continue;
      auto callback = std::move(job.before);
      NSString* staging = command[@"stagingPath"];
      // Swift obtains this unique staging file from the profile broker only
      // after the native save panel has completed. Never use CEF's default path.
      if ([staging isKindOfClass:NSString.class] && staging.isAbsolutePath) {
        callback->Continue(staging.UTF8String, false);
      } else {
        downloads_.erase(iter);
      }
      return true;
    }
    return true;
  }

  void InvalidateDocument() {
    if (media_) {
      auto callback = std::move(media_);
      media_id_ = nil;
      callback->Cancel();
    }
    // Reject an unanswered file dialog, but let an accepted transfer finish.
    std::erase_if(downloads_, [](const auto& entry) { return !!entry.second.before; });
  }

  void Close() {
    emit_ = nullptr;
    InvalidateDocument();
    auto downloads = std::move(downloads_);
    for (auto& entry : downloads) {
      if (entry.second.control) entry.second.control->Cancel();
    }
  }

 private:
  static NSString* Text(const CefString& value) {
    return [NSString stringWithUTF8String:value.ToString().c_str()] ?: @"";
  }

  struct Download {
    __strong NSString* identifier;
    CefRefPtr<CefBeforeDownloadCallback> before;
    CefRefPtr<CefDownloadItemCallback> control;
  };

  const bool allow_download_;
  Emit emit_;
  __strong NSString* media_id_ = nil;
  uint32_t media_flags_ = 0;
  CefRefPtr<CefMediaAccessCallback> media_;
  std::map<uint32_t, Download> downloads_;

  IMPLEMENT_REFCOUNTING(GargantuaCEFPlatform);
  DISALLOW_COPY_AND_ASSIGN(GargantuaCEFPlatform);
};
