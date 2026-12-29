import Foundation
import Metal

/// Jobs retain their leases. Return resources only after GPU success and final release. Discard failed and unsubmitted allocations.
final class PFResourceLease<Value>: @unchecked Sendable {
    let value: Value
    private let recycle: () -> Void
    private let lock = NSLock()
    private var completed = false

    init(_ value: Value, recycle: @escaping () -> Void) {
        self.value = value
        self.recycle = recycle
        PFLog.debug(Self.self, "Borrowed resource \(ObjectIdentifier(self)).")
    }

    func complete() { lock.withLock { completed = true } }

    deinit {
        let success = lock.withLock { completed }
        if success { recycle() }
        PFLog.debug(Self.self, "Returned resource \(ObjectIdentifier(self)) (GPU success=\(success)).")
    }
}

/// Caches GPU scratch space only. Explicitly write or clear it before use because previous contents are undefined.
final class PFBufferPool: @unchecked Sendable {
    typealias Lease = PFResourceLease<MTLBuffer>
    private let device: MTLDevice
    private let limit: Int
    private let lock = NSLock()
    private var idle: [MTLBuffer] = []
    private var bytes = 0

    init(device: MTLDevice, maxIdleBytes: Int = 16 << 20) {
        self.device = device
        limit = max(0, maxIdleBytes)
    }

    func borrow(_ spec: PFBufferDescriptor, pooled: Bool = true) throws -> Lease {
        let size = spec.alignedLength
        guard size <= device.maxBufferLength else { throw PFError.render("Buffer exceeds the device limit.") }
        let cached: MTLBuffer? = pooled ? lock.withLock {
            guard let i = idle.lastIndex(where: { $0.storageMode == spec.storageMode && $0.length == size }) else {
                return nil
            }
            bytes -= size
            return idle.remove(at: i)
        } : nil
        let options: MTLResourceOptions = spec.storageMode == .shared ? .storageModeShared : .storageModePrivate
        var value = cached ?? device.makeBuffer(length: size, options: options)
        if value == nil {
            removeAllIdleBuffers()
            value = device.makeBuffer(length: size, options: options)
        }
        guard let buffer = value else { throw PFError.render("Cannot allocate a buffer of \(size) bytes.") }
        return Lease(buffer) { [weak self] in
            guard let self, pooled, size <= self.limit else { return }
            self.lock.withLock {
                while self.bytes > self.limit - size { self.bytes -= self.idle.removeFirst().length }
                self.idle.append(buffer)
                self.bytes += size
            }
        }
    }

    func removeAllIdleBuffers() {
        lock.withLock {
            idle.removeAll()
            bytes = 0
        }
    }
}
