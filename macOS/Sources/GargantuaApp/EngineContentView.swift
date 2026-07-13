import AppKit
import GargantuaEngine
import SwiftUI

struct EngineContentView: View {
    let session: any RenderingEngineSession

    var body: some View {
        if let provider = session as? any MacEngineSurfaceProviding, let nativeView = provider.nativeView {
            NativeEngineView(provider: provider, surface: nativeView)
        } else {
            ContentUnavailableView(
                "ブラウザ表示を利用できません",
                systemImage: "exclamationmark.triangle",
                description: Text("このブラウザは画面表示に対応していません。")
            )
        }
    }
}

private struct NativeEngineView: NSViewRepresentable {
    let provider: any MacEngineSurfaceProviding
    let surface: NSView

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        attach(surface, to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        guard surface.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        attach(surface, to: container)
    }

    private func attach(_ view: NSView, to container: NSView) {
        view.removeFromSuperview()
        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            view.topAnchor.constraint(equalTo: container.topAnchor),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        Task { @MainActor in
            await Task.yield()
            provider.surfaceDidAttach()
        }
    }
}
