import AppKit

@MainActor
public protocol MacEngineSurfaceProviding: AnyObject {
    /// WebKit and CEF return a native accelerated view owned by their engine session.
    var nativeView: NSView? { get }

    /// Small, rasterized site icon for this surface only, never a page-supplied URL.
    var faviconBase64: String? { get }

    /// Called after the engine view enters the visible AppKit hierarchy. Engines that preload
    /// while detached can use this hook to force compositor activation without replaying the
    /// navigation.
    func surfaceDidAttach()
}

public extension MacEngineSurfaceProviding {
    func surfaceDidAttach() {}
}

/// Native Chromium builds ask CEF to create its own inspected DevTools browser.
@MainActor
public protocol EngineDeveloperToolsPresenting: AnyObject {
    func showDeveloperTools() throws
}
