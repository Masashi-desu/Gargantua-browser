#if os(iOS)
import AVFoundation
import SwiftUI

/// No image output or audio input. The camera delivers QR metadata only.
struct SyncKeyCamera: UIViewRepresentable {
    let device: AVCaptureDevice
    let onRead: (String) -> Void
    let onFailure: () -> Void

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.start(device: device, onRead: onRead, onFailure: onFailure)
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}
    static func dismantleUIView(_ view: Preview, coordinator: ()) { view.stop() }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        private var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var capture: Capture?
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var observation: NSKeyValueObservation?

        func start(device: AVCaptureDevice, onRead: @escaping (String) -> Void, onFailure: @escaping () -> Void) {
            let capture = Capture { [weak self] result in
                guard let self, self.capture != nil else { return }
                switch result {
                case .started: self.rotate()
                case .read(let value): onRead(value)
                case .failed: onFailure()
                }
            }
            self.capture = capture
            preview.videoGravity = .resizeAspectFill
            preview.session = capture.session
            rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            observation = rotation?.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.rotate() }
            }
            capture.start(device.uniqueID)
        }

        private func rotate() {
            guard let angle = rotation?.videoRotationAngleForHorizonLevelPreview,
                  let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }

        func stop() {
            observation = nil
            rotation = nil
            capture?.stop()
            capture = nil
        }
    }
}

/// Configuration, start/stop and metadata callbacks share a serial queue.
/// Only the preview layer and resulting UI events are on the main actor.
private final class Capture: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    enum Event: Sendable { case started, read(String), failed }
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.gargantua.sync-key.camera")
    private let send: @MainActor @Sendable (Event) -> Void
    private var finished = false

    init(send: @escaping @MainActor @Sendable (Event) -> Void) { self.send = send }

    func start(_ deviceID: String) {
        queue.async { [self] in
            guard let device = AVCaptureDevice(uniqueID: deviceID),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                finish(.failed)
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { finish(.failed); return }
            session.addOutput(output)
            guard output.availableMetadataObjectTypes.contains(.qr) else { finish(.failed); return }
            output.setMetadataObjectsDelegate(self, queue: queue)
            output.metadataObjectTypes = [.qr]
            for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(interrupted(_:)), name: name, object: session)
            }
            session.startRunning()
            guard session.isRunning else { finish(.failed); return }
            Task { @MainActor [send] in send(.started) }
        }
    }

    @objc private func interrupted(_ notification: Notification) { queue.async { self.finish(.failed) } }
    func stop() { queue.async { self.finish(nil) } }

    private func finish(_ event: Event?) {
        guard !finished else { return }
        finished = true
        NotificationCenter.default.removeObserver(self)
        if session.isRunning { session.stopRunning() }
        if let event { Task { @MainActor [send] in send(event) } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !finished, let code = objects.first as? AVMetadataMachineReadableCodeObject, code.type == .qr else { return }
        // Never choose a device on the user's behalf if several codes are visible.
        finish(.read(objects.count == 1 ? code.stringValue ?? "" : ""))
    }
}
#endif
