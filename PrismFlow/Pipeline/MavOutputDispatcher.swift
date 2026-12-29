import CoreGraphics
import CoreMedia
import Foundation
import ImageIO

public protocol MavVideoFrameWriter: Sendable {
    func append(_ frame: MavRenderedVideoFrame) async throws
    func finish() async throws
}

public extension MavVideoFrameWriter {
    func finish() async throws {}
}

public struct MavSessionDelivery: @unchecked Sendable {
    public let id: String
    public let frameID: UInt64
    public let timestamp: CMTime?
    public let duration: CMTime?
    public let value: MavFrameOutput
    public let matches: [String: MavFrameMatch]
    public let sourceOrientation: CGImagePropertyOrientation
    /// Maps normalized output coordinates to the upright primary image. Supply a separate transform for custom geometry.
    public let outputToSource: CGAffineTransform
    public let plan: MavRenderPlanInfo
    public let elapsedSeconds: TimeInterval
    public let timings: MavFrameTimings
}

public enum MavDeliveryPolicy: Sendable {
    /// Reserve capacity before starting GPU work. Reject the entire primary frame when full.
    case ordered(capacity: Int)
    /// After the current consumer finishes, take only the latest frame.
    case latest
    /// Skip just this consumer when its queue is full.
    case dropWhenBusy(capacity: Int)
}

/// Each delivery ID has a queue. One slot spans admission through consumer return. Call host code outside the lock.
final class MavOutputDispatcher: @unchecked Sendable {
    typealias Sink = @Sendable (MavSessionDelivery) async throws -> Void
    let request: MavOutputRequest
    let policy: MavDeliveryPolicy
    private let sink: Sink
    private let close: @Sendable () async throws -> Void
    private let report: @Sendable (UInt64, Error) -> Void
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var reserved = 0
    private var waiting: [MavSessionDelivery] = []
    private var consumingBytes = 0

    private func bytes(_ item: MavSessionDelivery) -> Int {
        item.plan.compilation.plan.outputs[.named(item.id)]?.descriptor.estimatedBytes ?? 0
    }

    var usage: (count: Int, bytes: Int) {
        lock.withLock {
            let held = waiting.reduce(consumingBytes) { total, item in
                let n = bytes(item)
                return total > Int.max - n ? Int.max : total + n
            }
            return (reserved, held)
        }
    }

    private var worker: Task<Void, Never>?
    private var closing: Task<Void, Error>?
    private var cancelled = false

    init(request: MavOutputRequest, policy: MavDeliveryPolicy, sink: @escaping Sink,
         close: @escaping @Sendable () async throws -> Void,
         report: @escaping @Sendable (UInt64, Error) -> Void) throws {
        switch policy {
        case .ordered(let n), .dropWhenBusy(let n):
            guard n > 0 else { throw MavError.render("Output queue capacity must be positive.") }
        case .latest: break
        }
        self.request = request
        self.policy = policy
        self.sink = sink
        self.close = close
        self.report = report
    }

    func reserve() -> Bool {
        lock.withLock {
            guard !cancelled, closing == nil else { return false }
            switch policy {
            case .ordered(let n), .dropWhenBusy(let n):
                guard reserved < n else { return false }
            case .latest: break
            }
            reserved += 1
            group.enter()
            return true
        }
    }

    private func releaseLocked() {
        reserved -= 1
        group.leave()
    }

    func discard() { lock.withLock { releaseLocked() } }

    func deliver(_ item: MavSessionDelivery) {
        lock.withLock {
            guard !cancelled else { return releaseLocked() }
            if case .latest = policy, !waiting.isEmpty {
                waiting.removeLast()
                releaseLocked()
            }
            waiting.append(item)
            if worker == nil { worker = Task { await self.consume() } }
        }
    }

    private func consume() async {
        while let item = lock.withLock({ () -> MavSessionDelivery? in
            guard !waiting.isEmpty else {
                worker = nil
                return nil
            }
            let item = waiting.removeFirst()
            consumingBytes = bytes(item)
            return item
        }) {
            do {
                try Task.checkCancellation()
                try await sink(item)
            } catch {
                if !Task.isCancelled { report(item.frameID, error) }
            }
            lock.withLock {
                consumingBytes = 0
                releaseLocked()
            }
        }
    }

    func drain() async {
        await withCheckedContinuation { continuation in
            group.notify(queue: .global()) { continuation.resume() }
        }
    }

    func finish() async throws {
        let task = lock.withLock { () -> Task<Void, Error> in
            if let closing { return closing }
            let action = close
            let task = Task { [self] in
                await drain()
                try Task.checkCancellation()
                try await action()
            }
            closing = task
            if cancelled { task.cancel() }
            return task
        }
        try await task.value
    }

    func discardWaiting() {
        lock.withLock {
            for _ in waiting { releaseLocked() }
            waiting.removeAll()
        }
    }

    func cancel() {
        let tasks = lock.withLock {
            cancelled = true
            for _ in waiting { releaseLocked() }
            waiting.removeAll()
            return (worker, closing)
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
    }
}
