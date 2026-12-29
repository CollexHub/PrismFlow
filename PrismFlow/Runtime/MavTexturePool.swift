//
//  MavTexturePool.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/21.
//

import Foundation
import Metal

/// Reuses single-sample 2D scratch textures on one device.
/// One lock protects the free list and byte count.
final class MavTexturePool: @unchecked Sendable {

    /// Reuse requires identical width, height, pixel format, usage and storage mode.
    struct MavDescriptor: Equatable, Sendable {
        let width: Int
        let height: Int
        var pixelFormat: MTLPixelFormat = .rgba16Float
        var usage: MTLTextureUsage = [.shaderRead, .shaderWrite]
        var storageMode: MTLStorageMode = .private
    }

    private struct MavEntry: @unchecked Sendable {
        let descriptor: MavDescriptor
        let texture: MTLTexture
        let bytes: Int
    }

    private let device: MTLDevice

    private let maxIdleBytes: Int
    private let maxDimension: Int
    var dimensionLimit: Int { maxDimension }

    private let lock: NSLock = NSLock()
    private var idle: [MavEntry] = [] // Textures returned earliest come first.
    private var idleBytes = 0

    init(device: MTLDevice, maxIdleBytes: Int = 64 * 1024 * 1024) {
        self.device = device
        self.maxIdleBytes = max(maxIdleBytes, 0)

        /// Sets a pixel limit based on GPU capabilities.
        if device.supportsFamily(.apple10) {
            maxDimension = 32_768
        } else if device.supportsFamily(.apple3) || !device.supportsFamily(.apple1) {
            maxDimension = 16_384
        } else {
            maxDimension = 8_192
        }
    }

    /// Leases a working texture for this command buffer.
    ///
    /// Call from the serial context that encodes and submits this command buffer.
    /// A reused texture can contain old pixels. Overwrite it completely on first use.
    /// Use it only within this command buffer. Host outputs require independent storage.
    func acquire(_ descriptor: MavDescriptor, for buffer: MTLCommandBuffer) throws -> MTLTexture {
        guard buffer.device === device else {
            throw MavError.commandBufferDeviceMismatch
        }

        let status = buffer.status
        guard status == .notEnqueued || status == .enqueued else {
            throw MavError.commandBufferAlreadyCommitted
        }

        let lease = try borrow(descriptor)
        buffer.addCompletedHandler { completed in
            if completed.status == .completed { lease.complete() }
        }
        return lease.value
    }

    func borrow(_ spec: MavTextureDescriptor, pooled: Bool = true) throws -> MavResourceLease<MTLTexture> {
        try borrow(MavDescriptor(width: spec.width, height: spec.height, pixelFormat: spec.pixelFormat,
                                 usage: spec.usage, storageMode: spec.storageMode), pooled: pooled)
    }

    private func borrow(_ descriptor: MavDescriptor, pooled: Bool = true) throws -> MavResourceLease<MTLTexture> {
        let cached = lock.withLock { () -> MavEntry? in
            guard pooled, let index = idle.lastIndex(where: { $0.descriptor == descriptor }) else {
                return nil
            }

            let entry = idle.remove(at: index)
            idleBytes -= entry.bytes
            return entry
        }

        let entry = try cached ?? allocate(descriptor)

        return MavResourceLease(entry.texture) { [weak self] in
            if pooled { self?.recycle(entry) }
        }
    }

    /// Releases idle textures. The host can call this on memory pressure.
    func removeAllIdleTextures() {
        let bytes = lock.withLock {
            let bytes = idleBytes
            idle.removeAll()
            idleBytes = 0
            return bytes
        }
        if bytes > 0 {
            MavLog.debug(Self.self, "Cleared idle textures and released \(bytes) bytes of cache memory.")
        }
    }

    /// Allocates a texture.
    private func allocate(_ spec: MavDescriptor) throws -> MavEntry {
        guard (1...maxDimension).contains(spec.width),
              (1...maxDimension).contains(spec.height) else {
            throw MavError.invalidTextureSize(
                width: spec.width,
                height: spec.height,
                limit: maxDimension
            )
        }

        let formats: [MTLPixelFormat] = [
            .rgba32Float,
            .r32Float,
            .rgba16Float,
            .rg16Float,
            .r16Float,
            .rgba8Unorm,
            .bgra8Unorm,
            .r8Unorm,
            .rg8Unorm
        ]

        let allowedUsage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
        let supportsStorage = spec.storageMode == .private ||
                            (spec.storageMode == .shared && device.supportsFamily(.apple1))

        guard formats.contains(spec.pixelFormat),
              supportsStorage,
              !spec.usage.isEmpty,
              spec.usage.isSubset(of: allowedUsage) else {
            throw MavError.unsupportedTextureConfiguration(
                pixelFormat: spec.pixelFormat,
                usage: spec.usage,
                storageMode: spec.storageMode
            )
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: spec.pixelFormat,
            width: spec.width,
            height: spec.height,
            mipmapped: false
        )
        descriptor.usage = spec.usage
        descriptor.storageMode = spec.storageMode

        var texture = device.makeTexture(descriptor: descriptor)

        if texture == nil {
            removeAllIdleTextures()
            texture = device.makeTexture(descriptor: descriptor)
        }

        guard let texture else {
            throw MavError.textureAllocationFailed(
                width: spec.width,
                height: spec.height,
                pixelFormat: spec.pixelFormat
            )
        }

        return MavEntry(descriptor: spec, texture: texture, bytes: texture.allocatedSize)
    }

    /// Recycling
    private func recycle(_ entry: MavEntry) {
        guard entry.bytes > 0, entry.bytes <= maxIdleBytes else {
            return
        }

        lock.withLock {
            var evictCount = 0

            // Make room for this return by evicting textures in order of return, oldest first.
            while idleBytes > maxIdleBytes - entry.bytes {
                idleBytes -= idle[evictCount].bytes
                evictCount += 1
            }

            idle.removeFirst(evictCount)
            idle.append(entry)
            idleBytes += entry.bytes
        }
    }

}
