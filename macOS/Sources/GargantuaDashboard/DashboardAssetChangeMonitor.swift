import CoreServices
import Foundation

/// Recursively watches one profile-owned dashboard root and coalesces editor save events.
public final class DashboardAssetChangeMonitor: @unchecked Sendable {
    public let root: URL

    private let latency: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()
    private var stream: FSEventStreamRef?
    private var pendingNotification: DispatchWorkItem?

    public init(
        root: URL,
        latency: TimeInterval = 0.25,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.latency = min(max(latency, 0.05), 2)
        self.onChange = onChange
        self.queue = DispatchQueue(
            label: "org.gargantua.dashboard-assets.\(UUID().uuidString)",
            qos: .userInitiated
        )
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    /// Starts the recursive FSEvents stream. Calling this more than once is harmless.
    @discardableResult
    public func start() -> Bool {
        synchronized {
            if stream != nil { return true }
            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents
                    | kFSEventStreamCreateFlagWatchRoot
                    | kFSEventStreamCreateFlagNoDefer
            )
            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                Self.eventCallback,
                &context,
                [root.path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                latency,
                flags
            ) else { return false }
            FSEventStreamSetDispatchQueue(created, queue)
            guard FSEventStreamStart(created) else {
                FSEventStreamInvalidate(created)
                FSEventStreamRelease(created)
                return false
            }
            stream = created
            return true
        }
    }

    public func stop() {
        synchronized {
            pendingNotification?.cancel()
            pendingNotification = nil
            guard let stream else { return }
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private func receiveFileSystemEvent() {
        pendingNotification?.cancel()
        let notification = DispatchWorkItem { [weak self] in self?.onChange() }
        pendingNotification = notification
        queue.asyncAfter(deadline: .now() + latency, execute: notification)
    }

    private func synchronized<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return body() }
        return queue.sync(execute: body)
    }

    private static let eventCallback: FSEventStreamCallback = {
        _, clientInfo, eventCount, _, _, _ in
        guard eventCount > 0, let clientInfo else { return }
        let monitor = Unmanaged<DashboardAssetChangeMonitor>
            .fromOpaque(clientInfo)
            .takeUnretainedValue()
        monitor.receiveFileSystemEvent()
    }
}
