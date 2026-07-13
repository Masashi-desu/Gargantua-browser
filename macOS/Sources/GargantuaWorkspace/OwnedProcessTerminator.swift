import Darwin
import Foundation

/// Terminates only a process and descendants observed beneath that exact PID. This avoids broad
/// executable-name matching, which could otherwise affect the user's unrelated editor or shell.
enum OwnedProcessTerminator {
    struct Identity: Hashable, Sendable {
        let pid: pid_t
        let startSeconds: UInt64
        let startMicroseconds: UInt64

        init?(pid: pid_t) {
            var info = proc_bsdinfo()
            let size = withUnsafeMutablePointer(to: &info) {
                proc_pidinfo(
                    pid,
                    PROC_PIDTBSDINFO,
                    0,
                    $0,
                    Int32(MemoryLayout<proc_bsdinfo>.size)
                )
            }
            guard size == MemoryLayout<proc_bsdinfo>.size,
                  info.pbi_pid == UInt32(pid) else { return nil }
            self.pid = pid
            startSeconds = info.pbi_start_tvsec
            startMicroseconds = info.pbi_start_tvusec
        }

        var isCurrent: Bool {
            guard let current = Identity(pid: pid) else { return false }
            return current == self
        }
    }

    static func descendants(of root: pid_t) -> Set<Identity> {
        var result = Set<Identity>()
        var queue = directChildren(of: root)
        while let pid = queue.popLast() {
            guard let identity = Identity(pid: pid), result.insert(identity).inserted else { continue }
            queue.append(contentsOf: directChildren(of: pid))
        }
        return result
    }

    static func terminate(_ process: Process, knownDescendants: Set<Identity> = []) async {
        let parent = process.isRunning ? Identity(pid: process.processIdentifier) : nil
        var tracked = knownDescendants
        if let parent, parent.isCurrent { tracked.formUnion(descendants(of: parent.pid)) }

        for identity in tracked.sorted(by: { $0.pid > $1.pid }) where identity.isCurrent {
            _ = kill(identity.pid, SIGTERM)
        }
        if let parent, parent.isCurrent { _ = kill(parent.pid, SIGTERM) }
        for _ in 0..<100 where parent?.isCurrent == true || tracked.contains(where: \.isCurrent) {
            try? await Task.sleep(for: .milliseconds(20))
        }

        for identity in tracked.sorted(by: { $0.pid > $1.pid }) where identity.isCurrent {
            _ = kill(identity.pid, SIGKILL)
        }
        if let parent, parent.isCurrent { _ = kill(parent.pid, SIGKILL) }
        for _ in 0..<50 where parent?.isCurrent == true || tracked.contains(where: \.isCurrent) {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    static func terminate(_ identities: Set<Identity>) async {
        for identity in identities.sorted(by: { $0.pid > $1.pid }) where identity.isCurrent {
            _ = kill(identity.pid, SIGTERM)
        }
        for _ in 0..<50 where identities.contains(where: \.isCurrent) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        for identity in identities.sorted(by: { $0.pid > $1.pid }) where identity.isCurrent {
            _ = kill(identity.pid, SIGKILL)
        }
    }

    private static func directChildren(of parent: pid_t) -> [pid_t] {
        var capacity = 16
        while capacity <= 4_096 {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let count = buffer.withUnsafeMutableBytes { bytes in
                proc_listchildpids(parent, bytes.baseAddress, Int32(bytes.count))
            }
            guard count >= 0 else { return [] }
            if count < capacity { return Array(buffer.prefix(Int(count))) }
            capacity *= 2
        }
        return []
    }
}
