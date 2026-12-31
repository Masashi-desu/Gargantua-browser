import SwiftUI

/// Keep the original transparent margin around each symbol. Decode the local
/// files once, including in long transcripts and the native provider menu.
@MainActor
enum ProviderArtwork {
    private static let images: [String: Image] = {
        // The standalone SwiftPM app packager copies this folder directly.
        // Xcode and the package tests use SwiftPM's resource bundle.
        let folder = Bundle.main.url(forResource: "ProviderIcons", withExtension: nil)
            ?? Bundle.module.url(forResource: "ProviderIcons", withExtension: nil)
        var result: [String: Image] = [:]
        for id in AgentProvider.allCases.map(\.rawValue) + OpenCodeService.allCases.map(\.rawValue) {
            for theme in ["light", "dark"] {
                let name = "\(id)_\(theme)"
                guard let file = folder?.appendingPathComponent(name + ".png") else { continue }
                #if os(macOS)
                if let icon = NSImage(contentsOf: file) {
                    icon.size = NSSize(width: 32, height: 32)
                    result[name] = Image(nsImage: icon)
                }
                #else
                if let data = try? Data(contentsOf: file), let icon = UIImage(data: data, scale: 4) {
                    result[name] = Image(uiImage: icon)
                }
                #endif
            }
        }
        return result
    }()

    static func image(_ provider: AgentProvider, scheme: ColorScheme) -> Image? {
        image(id: provider.rawValue, scheme: scheme)
    }

    static func image(id: String, scheme: ColorScheme) -> Image? {
        images[id + (scheme == .dark ? "_dark" : "_light")]
    }
}

struct ProviderIcon: View {
    private let id: String
    private let size: CGFloat

    init(provider: AgentProvider, size: CGFloat = 16) {
        id = provider.rawValue
        self.size = provider == .opencode ? max(16, (size / 4).rounded(.down) * 4) : size
    }

    init(service: OpenCodeService, size: CGFloat = 16) {
        id = service.rawValue
        self.size = size
    }

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let image = ProviderArtwork.image(id: id, scheme: scheme) {
            image.renderingMode(.original).resizable()
                .frame(width: size * 2, height: size * 2)
                .frame(width: size, height: id == "opencode" ? size * 1.25 : size)
                .accessibilityHidden(true)
        }
    }
}

struct ProviderName: View {
    let provider: AgentProvider
    var size: CGFloat = 16
    var suffix: String = ""

    var body: some View {
        HStack(spacing: size / 2) {
            ProviderIcon(provider: provider, size: size)
            Text(verbatim: provider.title + suffix)
        }
    }
}
