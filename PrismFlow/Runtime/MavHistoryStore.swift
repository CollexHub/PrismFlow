import Foundation
import CoreMedia
import Metal

/// Each session or explicit stream has its own store. Capture the generation on admission so late completions cannot publish across generations.
final class MavHistoryStore: @unchecked Sendable {
    enum Resource {
        case texture(MTLTexture)
        case buffer(MTLBuffer)

        var device: MTLDevice {
            switch self {
            case .texture(let value): return value.device
            case .buffer(let value): return value.device
            }
        }
    }

    struct Key: Hashable {
        let step: String
        let name: String
    }

    private struct Entry {
        let resource: Resource
        let descriptor: MavResourceDescriptor
        let time: CMTime
        let signature: Data
        let maximumInterval: TimeInterval?
    }

    private let lock = NSLock()
    private let serial = DispatchSemaphore(value: 1)
    private var generation: UInt64 = 0
    private var latest: [Key: Entry] = [:]

    var estimatedBytes: Int {
        lock.withLock {
            latest.values.reduce(0) { sum, entry in
                let n = entry.descriptor.estimatedBytes
                return sum > Int.max - n ? Int.max : sum + n
            }
        }
    }

    func reset() {
        lock.withLock {
            generation &+= 1
            latest.removeAll()
        }
    }

    func ticket(time: CMTime?) -> Ticket? {
        guard let time, time.isNumeric else { return nil }
        return Ticket(store: self, generation: lock.withLock { generation }, timestamp: time)
    }

    struct Ticket: @unchecked Sendable {
        fileprivate let store: MavHistoryStore
        fileprivate let generation: UInt64
        let timestamp: CMTime

        func begin(strict: Bool) -> Transaction {
            Transaction(ticket: self, strict: strict)
        }
    }

    /// Read the previous state once per frame. Strict operations wait on the serial queue for the preceding frame's GPU completion.
    final class Transaction {
        private let ticket: Ticket
        private let strict: Bool
        private let previous: [Key: Entry]
        private var pending: [Key: Entry] = [:]

        fileprivate init(ticket: Ticket, strict: Bool) {
            self.ticket = ticket
            self.strict = strict
            let store = ticket.store
            if strict { store.serial.wait() }
            previous = store.lock.withLock { store.generation == ticket.generation ? store.latest : [:] }
        }

        deinit {
            if strict { ticket.store.serial.signal() }
        }

        func bind(_ item: MavRenderPlan.HistoryBinding, current: Resource, signature: Data) -> (Resource, Float)? {
            let key = Key(step: item.stepID, name: item.name)
            let spec = item.requirement
            pending[key] = Entry(resource: current, descriptor: spec.descriptor, time: ticket.timestamp, signature: signature,
                                 maximumInterval: spec.maximumInterval)
            guard let old = previous[key], old.resource.device === current.device,
                  old.descriptor == spec.descriptor, old.signature == signature else { return nil }
            let dt = CMTimeSubtract(ticket.timestamp, old.time).seconds
            guard dt > 0, dt.isFinite, dt <= (spec.maximumInterval ?? .infinity) else { return nil }
            return (old.resource, Float(dt))
        }

        func publish() {
            let store = ticket.store
            store.lock.withLock {
                guard store.generation == ticket.generation else { return }
                // Remove branches whose validity interval has expired and that this frame does not use.
                store.latest = store.latest.filter { key, old in
                    guard pending[key] == nil else { return true }
                    let age = CMTimeSubtract(ticket.timestamp, old.time).seconds
                    return age <= (old.maximumInterval ?? .infinity)
                }
                // Bound dormant entries left by repeated specification changes without evicting active state.
                if store.latest.count > 64 {
                    let idle = store.latest.filter { pending[$0.key] == nil }
                    let oldest = idle.sorted { CMTimeCompare($0.value.time, $1.value.time) < 0 }
                    for (key, _) in oldest.prefix(max(0, idle.count - 64)) { store.latest[key] = nil }
                }
                for (key, value) in pending {
                    if let old = store.latest[key], CMTimeCompare(old.time, value.time) >= 0 { continue }
                    store.latest[key] = value
                }
            }
        }
    }
}
