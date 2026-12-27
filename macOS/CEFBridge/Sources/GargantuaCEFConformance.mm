#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>

#include "GargantuaCEFBridge.h"
#include "include/cef_application_mac.h"

#include <cstdio>
#include <string>

namespace {

constexpr NSTimeInterval kTimeoutSeconds = 60.0;

enum class Phase {
  kStarting,
  kWaitingProfileAReady,
  kWaitingPreflightNavigation,
  kWaitingEnable,
  kWaitingEnabledNavigation,
  kWaitingEnabledEvaluation,
  kWaitingProfileBReady,
  kWaitingIsolationNavigation,
  kWaitingIsolationEvaluation,
  kWaitingDisable,
  kWaitingDisabledNavigation,
  kWaitingDisabledEvaluation,
  kWaitingReenable,
  kWaitingReenabledNavigation,
  kWaitingReenabledEvaluation,
  kWaitingReset,
  kWaitingResetNavigation,
  kWaitingResetEvaluation,
  kWaitingTransfer,
  kWaitingEmbeddedClose,
  kFinished,
};

NSString* RequiredArgument(NSDictionary<NSString*, NSString*>* arguments,
                           NSString* name) {
  NSString* value = arguments[name];
  if (![value isKindOfClass:[NSString class]] || value.length == 0) {
    return nil;
  }
  return value;
}

NSDictionary<NSString*, NSString*>* ParseArguments(int argc, char* argv[]) {
  NSMutableDictionary<NSString*, NSString*>* result = [NSMutableDictionary dictionary];
  int index = 1;
  while (index < argc) {
    NSString* argument = [NSString stringWithUTF8String:argv[index]];
    if (![argument hasPrefix:@"--"] || argument.length <= 2) {
      return nil;
    }
    NSString* keyValue = [argument substringFromIndex:2];
    NSRange separator = [keyValue rangeOfString:@"="];
    if (separator.location != NSNotFound) {
      if (separator.location == 0) {
        return nil;
      }
      result[[keyValue substringToIndex:separator.location]] =
          [keyValue substringFromIndex:separator.location + 1];
      index += 1;
      continue;
    }
    if (index + 1 >= argc) {
      return nil;
    }
    NSString* value = [NSString stringWithUTF8String:argv[index + 1]];
    if (!value) {
      return nil;
    }
    result[keyValue] = value;
    index += 2;
  }
  return result;
}

}  // namespace

@interface GargantuaCEFConformanceApplication : NSApplication <CefAppProtocol> {
 @private
  BOOL _handlingSendEvent;
}
@end

@implementation GargantuaCEFConformanceApplication

- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}

- (void)sendEvent:(NSEvent*)event {
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}

@end

@interface EmbeddedParentWindow : NSWindow
@property(nonatomic) BOOL closeRequested;
@property(nonatomic) BOOL visibleBeforeClose;
@property(nonatomic) NSInteger numberBeforeClose;
@property(nonatomic, weak) NSView* embeddedContainer;
@end

@implementation EmbeddedParentWindow
- (void)performClose:(id)sender {
  self.closeRequested = YES;
  [super performClose:sender];
}
- (void)close {
  self.closeRequested = YES;
  [super close];
}
@end

@interface GargantuaCEFConformanceController : NSObject {
 @private
  GargantuaCEFHost* _host;
  GargantuaCEFSession* _profileASession;
  GargantuaCEFSession* _profileBSession;
  EmbeddedParentWindow* _profileAWindow;
  EmbeddedParentWindow* _profileBWindow;
  NSString* _frameworkPath;
  NSString* _helperPath;
  NSString* _extensionRoot;
  NSString* _testURL;
  NSString* _rootCachePath;
  NSString* _extensionID;
  Phase _phase;
  BOOL _lifecycleOnly;
  BOOL _done;
  int _exitCode;
}

- (instancetype)initWithArguments:(NSDictionary<NSString*, NSString*>*)arguments;
- (BOOL)start;
- (void)shutDown;
- (void)receiveEventForSession:(NSString*)sessionID payload:(NSDictionary*)payload;
@property(nonatomic, readonly) int exitCode;

@end

static void ReceiveCEFEvent(const char* session_id,
                            const uint8_t* json,
                            uint64_t json_length,
                            void* context) {
  if (!session_id || !json || !context || json_length == 0 ||
      json_length > 1024 * 1024) {
    return;
  }
  NSData* data = [NSData dataWithBytes:json length:static_cast<NSUInteger>(json_length)];
  id payload = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  if (![payload isKindOfClass:[NSDictionary class]]) {
    return;
  }
  auto* controller = (__bridge GargantuaCEFConformanceController*)context;
  NSString* sessionID = [NSString stringWithUTF8String:session_id];
  [controller receiveEventForSession:sessionID payload:payload];
}

@implementation GargantuaCEFConformanceController

- (instancetype)initWithArguments:(NSDictionary<NSString*, NSString*>*)arguments {
  self = [super init];
  if (self) {
    _frameworkPath = RequiredArgument(arguments, @"framework");
    _helperPath = RequiredArgument(arguments, @"helper");
    _extensionRoot = RequiredArgument(arguments, @"extension");
    _testURL = RequiredArgument(arguments, @"url");
    _rootCachePath = RequiredArgument(arguments, @"root-cache");
    _lifecycleOnly = [arguments[@"mode"] isEqualToString:@"lifecycle"];
    _phase = Phase::kStarting;
    _exitCode = 1;
    if (!_frameworkPath || !_helperPath || !_rootCachePath ||
        !_testURL || (!_lifecycleOnly && !_extensionRoot)) {
      return nil;
    }
  }
  return self;
}

- (int)exitCode {
  return _exitCode;
}

- (void)send:(NSDictionary*)command toSession:(GargantuaCEFSession*)session {
  if (_done || !session || ![NSJSONSerialization isValidJSONObject:command]) {
    return;
  }
  NSDictionary* queuedCommand = [command copy];
  dispatch_async(dispatch_get_main_queue(), ^{
    if (self->_done) {
      return;
    }
    NSData* data =
        [NSJSONSerialization dataWithJSONObject:queuedCommand options:0 error:nil];
    if (!data || gargantua_cef_send_json(
                     session, static_cast<const uint8_t*>(data.bytes), data.length) != 0) {
      [self fail:@"bridge rejected a conformance command"];
    }
  });
}

- (void)navigate:(NSString*)phase session:(GargantuaCEFSession*)session {
  NSString* separator = [_testURL containsString:@"?"] ? @"&" : @"?";
  NSString* url = [NSString stringWithFormat:@"%@%@phase=%@&nonce=%@", _testURL,
                                             separator, phase,
                                             NSUUID.UUID.UUIDString];
  [self send:@{ @"command" : @"navigate", @"url" : url } toSession:session];
}

- (void)evaluateMarker:(NSString*)requestID session:(GargantuaCEFSession*)session {
  [self send:@{
    @"command" : @"evaluate",
    @"requestId" : requestID,
    @"source" : @"document.documentElement.dataset.gargantuaExtension || null"
  } toSession:session];
}

- (EmbeddedParentWindow*)windowForSession:(GargantuaCEFSession*)session {
  NSView* view = (__bridge NSView*)gargantua_cef_native_view(session);
  if (!view) {
    return nil;
  }
  EmbeddedParentWindow* window = [[EmbeddedParentWindow alloc]
      initWithContentRect:NSMakeRect(-10000, -10000, 800, 600)
                styleMask:NSWindowStyleMaskBorderless
                  backing:NSBackingStoreBuffered
                    defer:NO];
  window.releasedWhenClosed = NO;
  view.frame = window.contentView.bounds;
  view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  [window.contentView addSubview:view];
  // Keep the isolated window off-screen and non-activating, but ordered in so
  // CEF exercises the same native-view lifecycle as the shipping app.
  [window orderFront:nil];
  window.embeddedContainer = view;
  return window;
}

- (GargantuaCEFSession*)createSession:(NSString*)identifier
                             cacheName:(NSString*)cacheName {
  NSString* cachePath = [_rootCachePath stringByAppendingPathComponent:cacheName];
  NSError* error = nil;
  if (![NSFileManager.defaultManager createDirectoryAtPath:cachePath
                               withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:&error]) {
    [self fail:[NSString stringWithFormat:@"cannot create profile cache: %@",
                                           error.localizedDescription]];
    return nullptr;
  }
  GargantuaCEFSession* session = nullptr;
  GargantuaCEFSessionConfiguration configuration = {};
  configuration.size = sizeof(configuration);
  configuration.session_id = identifier.UTF8String;
  configuration.profile_id = identifier.UTF8String;
  configuration.cache_path = cachePath.UTF8String;
  configuration.ephemeral = 0;
  configuration.enables_developer_tools = 0;
  configuration.java_script_enabled = 1;
  configuration.images_enabled = 1;
  configuration.local_storage_enabled = 1;
  configuration.extensions_enabled = 1;
  const int result = gargantua_cef_create_session(_host, &configuration, &session);
  if (result != 0 || !session) {
    [self fail:[NSString stringWithFormat:@"cannot create Chrome profile session (%d)",
                                           result]];
    return nullptr;
  }
  return session;
}

- (BOOL)start {
  NSError* error = nil;
  if (![NSFileManager.defaultManager createDirectoryAtPath:_rootCachePath
                               withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:&error]) {
    [self fail:[NSString stringWithFormat:@"cannot create root cache: %@",
                                           error.localizedDescription]];
    return NO;
  }
  NSString* logPath = [_rootCachePath stringByAppendingPathComponent:@"conformance.log"];
  GargantuaCEFHostConfiguration configuration = {};
  configuration.size = sizeof(configuration);
  configuration.abi_version = GARGANTUA_CEF_ABI_VERSION;
  configuration.framework_path = _frameworkPath.UTF8String;
  configuration.subprocess_path = _helperPath.UTF8String;
  configuration.root_cache_path = _rootCachePath.UTF8String;
  configuration.locale = "en-US";
  configuration.log_file = logPath.UTF8String;
  const int result = gargantua_cef_create_host(
      &configuration, ReceiveCEFEvent, (__bridge void*)self, &_host);
  if (result != 0 || !_host) {
    [self fail:[NSString stringWithFormat:@"cannot initialize custom CEF (%d)", result]];
    return NO;
  }

  _profileASession = [self createSession:@"profile-a" cacheName:@"profile-a"];
  if (!_profileASession || _done) {
    return NO;
  }
  _profileAWindow = [self windowForSession:_profileASession];
  if (!_profileAWindow) {
    [self fail:@"custom CEF did not create a native profile view"];
    return NO;
  }
  _phase = Phase::kWaitingProfileAReady;
  [self send:@{ @"command" : @"initialize" } toSession:_profileASession];

  __weak auto weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                               static_cast<int64_t>(kTimeoutSeconds * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
    auto strongSelf = weakSelf;
    if (strongSelf && !strongSelf->_done) {
      [strongSelf fail:[NSString
          stringWithFormat:@"custom CEF conformance timed out in phase %d",
                           static_cast<int>(strongSelf->_phase)]];
    }
  });
  return YES;
}

- (void)enableProfileAWithRequest:(NSString*)requestID {
  [self send:@{
    @"command" : @"setUnpackedExtensionEnabled",
    @"requestId" : requestID,
    @"extensionRoot" : _extensionRoot,
    @"enabled" : @YES
  } toSession:_profileASession];
}

- (void)receiveEventForSession:(NSString*)sessionID payload:(NSDictionary*)payload {
  if (_done) {
    return;
  }
  NSString* type = payload[@"type"];
  if ([type isEqualToString:@"processTerminated"]) {
    [self fail:[NSString stringWithFormat:@"Chrome process terminated: %@",
                                           payload[@"message"] ?: @"unknown"]];
    return;
  }
  if ([type isEqualToString:@"navigationFailed"]) {
    [self fail:[NSString
        stringWithFormat:@"test navigation failed for %@ (%@): %@",
                         payload[@"url"] ?: @"unknown URL",
                         payload[@"errorCode"] ?: @"unknown code",
                         payload[@"message"] ?: @"unknown error"]];
    return;
  }
  if (_lifecycleOnly && _phase == Phase::kWaitingTransfer &&
      [sessionID isEqualToString:@"profile-b"]) {
    NSString* path = [_rootCachePath stringByAppendingPathComponent:@"fixture.data"];
    if ([type isEqualToString:@"downloadRequest"]) {
      if (![payload[@"filename"] isEqual:@"fixture.txt"] ||
          ![payload[@"requestId"] isKindOfClass:NSString.class]) {
        [self fail:@"invalid download metadata"];
        return;
      }
      [self send:@{ @"command" : @"downloadDecision",
                    @"requestId" : payload[@"requestId"], @"stagingPath" : path }
          toSession:_profileBSession];
      return;
    }
    if ([type isEqualToString:@"downloadState"] &&
        ![payload[@"state"] isEqual:@"downloading"]) {
      NSData* file = [NSData dataWithContentsOfFile:path];
      if (![payload[@"state"] isEqual:@"completed"] ||
          ![file isEqualToData:[@"CEF download" dataUsingEncoding:NSUTF8StringEncoding]]) {
        [self fail:@"download did not arrive in the designated staging area"];
        return;
      }
      [self closeProfileB];
      return;
    }
  }

  if ([type isEqualToString:@"closed"] &&
      _phase == Phase::kWaitingEmbeddedClose &&
      [sessionID isEqualToString:@"profile-b"]) {
    EmbeddedParentWindow* parent = _profileBWindow;
    NSView* container = parent.embeddedContainer;
    // A prohibited, off-screen application may be hidden by AppKit as soon as
    // the run loop starts. Compare with the state immediately before close.
    if (parent.closeRequested || parent.windowNumber != parent.numberBeforeClose ||
        parent.isVisible != parent.visibleBeforeClose || container.window != parent ||
        container.superview != parent.contentView || container.subviews.count != 0) {
      [self fail:@"closing a browser invalidated its parent or left a child view"];
      return;
    }
    if (_lifecycleOnly) {
      std::printf("{\"embeddedClosePreservedParentWindow\":true,\"profileIsolation\":true,\"download\":true}\n");
      std::fflush(stdout);
      _exitCode = 0;
      [self finish];
      return;
    }
    [self succeed];
    return;
  }

  if ([type isEqualToString:@"ready"] &&
      _phase == Phase::kWaitingProfileAReady &&
      [sessionID isEqualToString:@"profile-a"]) {
    _phase = Phase::kWaitingPreflightNavigation;
    [self navigate:@"preflight" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingPreflightNavigation &&
      [sessionID isEqualToString:@"profile-a"]) {
    if (_lifecycleOnly) {
      _phase = Phase::kWaitingEnabledEvaluation;
      _extensionID = @"A|owner=A|A";
      [self send:@{
        @"command" : @"evaluate", @"requestId" : @"evaluate-enabled",
        @"source" : @"document.title + '|' + document.cookie + '|' + localStorage.owner"
      } toSession:_profileASession];
      return;
    }
    _phase = Phase::kWaitingEnable;
    [self enableProfileAWithRequest:@"enable-a"];
    return;
  }
  if ([type isEqualToString:@"extensionStateResponse"] &&
      [payload[@"requestId"] isEqual:@"enable-a"] &&
      _phase == Phase::kWaitingEnable) {
    if (![payload[@"success"] boolValue] ||
        ![payload[@"extensionId"] isKindOfClass:[NSString class]]) {
      [self fail:[NSString stringWithFormat:@"private extension API unavailable: %@",
                                             payload[@"error"] ?: @"unknown"]];
      return;
    }
    _extensionID = payload[@"extensionId"];
    NSRegularExpression* identifierPattern =
        [NSRegularExpression regularExpressionWithPattern:@"^[a-p]{32}$"
                                                   options:0
                                                     error:nil];
    if ([identifierPattern numberOfMatchesInString:_extensionID
                                            options:0
                                              range:NSMakeRange(0, _extensionID.length)] != 1) {
      [self fail:@"custom CEF returned an invalid extension identifier"];
      return;
    }
    _phase = Phase::kWaitingEnabledNavigation;
    [self navigate:@"enabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingEnabledNavigation &&
      [sessionID isEqualToString:@"profile-a"]) {
    _phase = Phase::kWaitingEnabledEvaluation;
    [self evaluateMarker:@"evaluate-enabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"response"] &&
      [payload[@"requestId"] isEqual:@"evaluate-enabled"] &&
      _phase == Phase::kWaitingEnabledEvaluation) {
    if (![payload[@"success"] boolValue] || ![payload[@"value"] isEqual:_extensionID]) {
      [self fail:_lifecycleOnly ? @"profile A did not retain its site data"
                                : @"loaded extension did not execute its content script"];
      return;
    }
    _profileBSession = [self createSession:@"profile-b" cacheName:@"profile-b"];
    if (!_profileBSession || _done) {
      return;
    }
    _profileBWindow = [self windowForSession:_profileBSession];
    if (!_profileBWindow) {
      [self fail:@"custom CEF did not create the isolated profile view"];
      return;
    }
    _phase = Phase::kWaitingProfileBReady;
    [self send:@{ @"command" : @"initialize" } toSession:_profileBSession];
    return;
  }
  if ([type isEqualToString:@"ready"] &&
      _phase == Phase::kWaitingProfileBReady &&
      [sessionID isEqualToString:@"profile-b"]) {
    _phase = Phase::kWaitingIsolationNavigation;
    [self navigate:@"isolation" session:_profileBSession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingIsolationNavigation &&
      [sessionID isEqualToString:@"profile-b"]) {
    _phase = Phase::kWaitingIsolationEvaluation;
    if (_lifecycleOnly) {
      [self send:@{
        @"command" : @"evaluate", @"requestId" : @"evaluate-isolation",
        @"source" : @"document.title + '|' + document.cookie + '|' + localStorage.owner"
      } toSession:_profileBSession];
    } else {
      [self evaluateMarker:@"evaluate-isolation" session:_profileBSession];
    }
    return;
  }
  if ([type isEqualToString:@"response"] &&
      [payload[@"requestId"] isEqual:@"evaluate-isolation"] &&
      _phase == Phase::kWaitingIsolationEvaluation) {
    if (_lifecycleOnly) {
      if (![payload[@"success"] boolValue] ||
          ![payload[@"value"] isEqual:@"B||undefined"]) {
        [self fail:@"profile B gained access to profile A's cookies or local storage"];
        return;
      }
      _phase = Phase::kWaitingTransfer;
      [self navigate:@"transfer" session:_profileBSession];
      return;
    }
    if (![payload[@"success"] boolValue] || payload[@"value"] != NSNull.null) {
      [self fail:@"extension leaked into a different Gargantua profile"];
      return;
    }
    _phase = Phase::kWaitingDisable;
    [self send:@{
      @"command" : @"setUnpackedExtensionEnabled",
      @"requestId" : @"disable-a",
      @"extensionRoot" : _extensionRoot,
      @"enabled" : @NO
    } toSession:_profileASession];
    return;
  }
  if ([type isEqualToString:@"extensionStateResponse"] &&
      [payload[@"requestId"] isEqual:@"disable-a"] &&
      _phase == Phase::kWaitingDisable) {
    if (![payload[@"success"] boolValue] || ![payload[@"extensionId"] isEqual:_extensionID]) {
      [self fail:@"profile extension disable failed"];
      return;
    }
    _phase = Phase::kWaitingDisabledNavigation;
    [self navigate:@"disabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingDisabledNavigation &&
      [sessionID isEqualToString:@"profile-a"]) {
    _phase = Phase::kWaitingDisabledEvaluation;
    [self evaluateMarker:@"evaluate-disabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"response"] &&
      [payload[@"requestId"] isEqual:@"evaluate-disabled"] &&
      _phase == Phase::kWaitingDisabledEvaluation) {
    if (![payload[@"success"] boolValue] || payload[@"value"] != NSNull.null) {
      [self fail:@"disabled extension continued executing"];
      return;
    }
    _phase = Phase::kWaitingReenable;
    [self enableProfileAWithRequest:@"reenable-a"];
    return;
  }
  if ([type isEqualToString:@"extensionStateResponse"] &&
      [payload[@"requestId"] isEqual:@"reenable-a"] &&
      _phase == Phase::kWaitingReenable) {
    if (![payload[@"success"] boolValue] || ![payload[@"extensionId"] isEqual:_extensionID]) {
      [self fail:@"profile extension re-enable failed"];
      return;
    }
    _phase = Phase::kWaitingReenabledNavigation;
    [self navigate:@"reenabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingReenabledNavigation &&
      [sessionID isEqualToString:@"profile-a"]) {
    _phase = Phase::kWaitingReenabledEvaluation;
    [self evaluateMarker:@"evaluate-reenabled" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"response"] &&
      [payload[@"requestId"] isEqual:@"evaluate-reenabled"] &&
      _phase == Phase::kWaitingReenabledEvaluation) {
    if (![payload[@"success"] boolValue] || ![payload[@"value"] isEqual:_extensionID]) {
      [self fail:@"re-enabled extension did not resume execution"];
      return;
    }
    _phase = Phase::kWaitingReset;
    [self send:@{
      @"command" : @"disableAllUnpackedExtensions",
      @"requestId" : @"reset-a"
    } toSession:_profileASession];
    return;
  }
  if ([type isEqualToString:@"extensionResetResponse"] &&
      [payload[@"requestId"] isEqual:@"reset-a"] &&
      _phase == Phase::kWaitingReset) {
    if (![payload[@"success"] boolValue] || [payload[@"disabledCount"] intValue] < 1) {
      [self fail:@"profile extension reset failed"];
      return;
    }
    _phase = Phase::kWaitingResetNavigation;
    [self navigate:@"reset" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"navigationFinished"] &&
      _phase == Phase::kWaitingResetNavigation &&
      [sessionID isEqualToString:@"profile-a"]) {
    _phase = Phase::kWaitingResetEvaluation;
    [self evaluateMarker:@"evaluate-reset" session:_profileASession];
    return;
  }
  if ([type isEqualToString:@"response"] &&
      [payload[@"requestId"] isEqual:@"evaluate-reset"] &&
      _phase == Phase::kWaitingResetEvaluation) {
    if (![payload[@"success"] boolValue] || payload[@"value"] != NSNull.null) {
      [self fail:@"reset extension continued executing"];
      return;
    }
    [self closeProfileB];
  }
}

- (void)closeProfileB {
  if (!_profileBWindow || _profileBWindow.closeRequested ||
      _profileBWindow.embeddedContainer.window != _profileBWindow ||
      _profileBWindow.embeddedContainer.subviews.count == 0) {
    [self fail:@"profile B did not have an attached native browser"];
    return;
  }
  _profileBWindow.visibleBeforeClose = _profileBWindow.isVisible;
  _profileBWindow.numberBeforeClose = _profileBWindow.windowNumber;
  _phase = Phase::kWaitingEmbeddedClose;
  gargantua_cef_close_session(_profileBSession);
  _profileBSession = nullptr;
}

- (void)succeed {
  NSDictionary* result = @{
    @"privateAPIVersion" : @1,
    @"extensionId" : _extensionID ?: @"",
    @"checks" : @{
      @"apiResolved" : @YES,
      @"extensionLoaded" : @YES,
      @"contentScriptExecuted" : @YES,
      @"profileIsolation" : @YES,
      @"disable" : @YES,
      @"disableAll" : @YES
    }
  };
  NSData* data = [NSJSONSerialization dataWithJSONObject:result options:0 error:nil];
  NSString* json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  std::printf("%s\n", json.UTF8String);
  std::fflush(stdout);
  _exitCode = 0;
  [self finish];
}

- (void)fail:(NSString*)message {
  if (_done) {
    return;
  }
  std::fprintf(stderr, "custom CEF conformance failed: %s\n", message.UTF8String);
  std::fflush(stderr);
  _exitCode = 1;
  [self finish];
}

- (void)finish {
  if (_done) {
    return;
  }
  _done = YES;
  _phase = Phase::kFinished;
  dispatch_async(dispatch_get_main_queue(), ^{
    [NSApp stop:nil];
    NSEvent* wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                       location:NSZeroPoint
                                  modifierFlags:0
                                      timestamp:0
                                   windowNumber:0
                                        context:nil
                                        subtype:0
                                          data1:0
                                          data2:0];
    [NSApp postEvent:wake atStart:NO];
  });
}

// CEF's queued AppKit callbacks must not run after CefShutdown.
- (void)shutDown {
  if (_profileBSession) {
    gargantua_cef_close_session(_profileBSession);
    _profileBSession = nullptr;
  }
  if (_profileASession) {
    gargantua_cef_close_session(_profileASession);
    _profileASession = nullptr;
  }
  if (_host) {
    gargantua_cef_shutdown_host(_host);
    _host = nullptr;
  }
  _profileAWindow = nil;
  _profileBWindow = nil;
}

@end

int main(int argc, char* argv[]) {
  @autoreleasepool {
    NSDictionary<NSString*, NSString*>* arguments = ParseArguments(argc, argv);
    if (!arguments) {
      std::fprintf(stderr,
                   "usage: Gargantua CEF Conformance --framework PATH --helper PATH "
                   "--extension PATH --url URL --root-cache PATH "
                   "[--mode lifecycle]\n");
      return 64;
    }
    [GargantuaCEFConformanceApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    auto* controller = [[GargantuaCEFConformanceController alloc]
        initWithArguments:arguments];
    if (!controller) {
      return 64;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [controller start];
    });
    [NSApp run];
    [controller shutDown];
    return controller.exitCode;
  }
}
