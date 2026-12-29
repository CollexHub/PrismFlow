import Foundation

/// Encode serially with up to two frames between encoding start and GPU completion. Remove waiting jobs individually.
final class MavRenderScheduler: @unchecked Sendable {
    private struct Request {
        let cancellation: Progress?
        let start: @Sendable () -> Void
        let onCancel: @Sendable () -> Void
    }

    private let queue = DispatchQueue(label: "PrismFlow.Encode")
    private let lock = NSLock()
    private var pending: [Request] = []
    private var active = 0
    private var serial: UInt64 = 0
    private var activeAllocations: [UInt64: Int] = [:]
    private var activeBytes: Int {
        activeAllocations.values.reduce(0) { $0 > Int.max - $1 ? Int.max : $0 + $1 }
    }
    private var peakBytes = 0

    func nextFrameID() -> UInt64 {
        lock.withLock {
            serial &+= 1
            return serial
        }
    }

    func account(_ id: UInt64, bytes: Int?) {
        lock.withLock {
            activeAllocations[id] = bytes
            peakBytes = max(peakBytes, activeBytes)
        }
    }

    var usage: (active: Int, queued: Int, estimatedBytes: Int, peakBytes: Int) {
        lock.withLock { (active, pending.count, activeBytes, peakBytes) }
    }

    private var draining = false
    private var outstandingOffscreen = 0

    func reserveOffscreen(limit: Int) -> Bool {
        lock.withLock {
            guard outstandingOffscreen < limit else { return false }
            outstandingOffscreen += 1
            return true
        }
    }

    func releaseOffscreen() {
        lock.withLock { outstandingOffscreen -= 1 }
    }

    func enqueue(
        cancellation: Progress?,
        start: @escaping @Sendable () -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) {
        let accepted = lock.withLock {
            guard cancellation?.isCancelled != true else { return false }
            pending.append(Request(cancellation: cancellation, start: start, onCancel: onCancel))
            scheduleDrainIfNeeded()
            return true
        }
        if !accepted { onCancel() }
    }

    func cancel(_ cancellation: Progress) {
        cancellation.cancel()
        let removed: Request? = lock.withLock {
            guard let index = pending.firstIndex(where: { $0.cancellation === cancellation }) else { return nil }
            return pending.remove(at: index)
        }
        removed?.onCancel()
    }

    /// Call once per started job on failure or GPU completion.
    func finishActive() {
        lock.withLock {
            active -= 1
            scheduleDrainIfNeeded()
        }
    }

    /// The caller holds the lock. Dispatch one drain so cancellation can remove pending frame references immediately.
    private func scheduleDrainIfNeeded() {
        guard !draining, active < 2, !pending.isEmpty else { return }
        draining = true
        queue.async { self.drain() }
    }

    private func drain() {
        while let request = lock.withLock({ () -> Request? in
            guard active < 2, !pending.isEmpty else {
                draining = false
                return nil
            }
            active += 1
            return pending.removeFirst()
        }) {
            request.start()
        }
    }
}
