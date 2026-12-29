//
//  MavRenderResourceStore.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/21.
//

import Foundation
import Metal

/// A renderer-owned store for LUT textures on one Metal device.
///
/// Complete uploads before registration. Keep textures and their backing storage read-only afterward.
/// Register a new texture under the same ID to replace a resource.
final class MavRenderResourceStore: @unchecked Sendable {

    /// A 3D LUT and the RGB input domain from its .cube file.
    ///
    /// The minimum and maximum values map input colors to lookup coordinates.
    /// Strength belongs to the recipe node. Nodes of different strengths can share one LUT.
    struct MavLUT {
        let texture: MTLTexture
        let domainMin: SIMD3<Float>
        let domainMax: SIMD3<Float>
    }

    /// Retains this frame's resources. Replacing or removing an ID preserves existing snapshots.
    struct MavSnapshot: @unchecked Sendable {
        let luts: [String: MavLUT]
        let outerTextures: [String: MTLTexture]
    }

    private let device: MTLDevice

    private let lock: NSLock = NSLock()

    private var luts: [String: MavLUT] = [:]
    private var outerTextures: [String: MTLTexture] = [:]

    init(device: MTLDevice) {
        self.device = device
    }

    /// Registers or replaces a 3D LUT.
    ///
    /// RGB channels preserve table entries from the .cube file. MavLUTPass handles color domain conversion.
    /// The default input domain is 0 through 1 per channel.
    func setLUT(
        id: String,
        texture: MTLTexture,
        domainMin: SIMD3<Float> = .zero,
        domainMax: SIMD3<Float> = SIMD3(repeating: 1)
    ) throws {
        try validate(id: id, texture: texture)

        guard texture.textureType == .type3D,
              texture.width >= 2,
              texture.width == texture.height,
              texture.width == texture.depth else {
            throw MavError.invalidRenderResource(
                id: id,
                reason: "The LUT must be a cubic 3D texture with an edge length of at least 2."
            )
        }

        switch texture.pixelFormat {
        case .rgba8Unorm, .bgra8Unorm, .rgba16Unorm, .rgba16Float:
            break
        case .rgba32Float:
            guard device.supports32BitFloatFiltering else {
                throw MavError.invalidRenderResource(
                    id: id,
                    reason: "This device does not support hardware linear filtering for rgba32Float."
                )
            }
        default:
            throw MavError.invalidRenderResource(
                id: id,
                reason: "MavLUTPass does not support pixel format \(texture.pixelFormat.rawValue)."
            )
        }

        for channel in 0..<3 {
            let lower = domainMin[channel]
            let upper = domainMax[channel]

            guard lower.isFinite, upper.isFinite, lower < upper else {
                throw MavError.invalidRenderResource(
                    id: id,
                    reason: "Each LUT channel must have finite input bounds with its minimum below its maximum."
                )
            }
        }

        let lut = MavLUT(texture: texture, domainMin: domainMin, domainMax: domainMax)

        let inserted = lock.withLock {
            luts.updateValue(lut, forKey: id) == nil
        }
        if inserted {
            MavLog.debug(Self.self, "Registered LUT with edge length \(texture.width).")
        }
    }

    /// Registers or replaces an external texture.
    /// The consuming pass defines dimensions, format, channel meanings and color space.
    func setOuterTexture(id: String, texture: MTLTexture) throws {
        try validate(id: id, texture: texture)

        let inserted = lock.withLock {
            outerTextures.updateValue(texture, forKey: id) == nil
        }
        if inserted {
            MavLog.debug(Self.self, "Registered external texture with dimensions \(texture.width) × \(texture.height).")
        }
    }

    /// Resolves all resource IDs for this frame under a single lock.
    /// A missing resource throws so the caller can abort before encoding.
    func snapshot(lutIDs: [String] = [], outerTextureIDs: [String] = []) throws -> MavSnapshot {
        try lock.withLock {
            let frameLUTs = try select(lutIDs, from: luts, kind: "LUT")
            let frameOuterTextures = try select(
                outerTextureIDs,
                from: outerTextures,
                kind: "OuterTexture"
            )

            return MavSnapshot(luts: frameLUTs, outerTextures: frameOuterTextures)
        }
    }

    /// Capture a consistent index and retain only active entries after dependency selection.
    func inventory() -> MavSnapshot {
        lock.withLock { MavSnapshot(luts: luts, outerTextures: outerTextures) }
    }

    func removeLUT(id: String) {
        let removed = lock.withLock { luts.removeValue(forKey: id) != nil }
        if removed {
            MavLog.debug(Self.self, "Removed LUT.")
        }
    }

    func removeOuterTexture(id: String) {
        let removed = lock.withLock { outerTextures.removeValue(forKey: id) != nil }
        if removed {
            MavLog.debug(Self.self, "Removed external texture.")
        }
    }

    func removeAll() {
        lock.withLock {
            luts.removeAll()
            outerTextures.removeAll()
        }
    }

    /// Checks shared by all resources. LUT-specific format checks live in setLUT.
    private func validate(id: String, texture: MTLTexture) throws {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MavError.invalidRenderResource(id: id, reason: "Resource ID cannot be empty.")
        }

        guard texture.device === device else {
            throw MavError.renderResourceDeviceMismatch(id: id)
        }

        guard !texture.isFramebufferOnly,
              texture.storageMode != .memoryless,
              texture.usage == .unknown || texture.usage.contains(.shaderRead) else {
            throw MavError.invalidRenderResource(
                id: id,
                reason: "The resource must support shader reads and persist across render passes."
            )
        }
    }

    private func select<MavValue>(
        _ ids: [String],
        from registered: [String: MavValue],
        kind: String
    ) throws -> [String: MavValue] {
        var selected: [String: MavValue] = [:]

        for id in ids {
            guard let value = registered[id] else {
                throw MavError.renderResourceNotFound(kind: kind, id: id)
            }
            selected[id] = value
        }

        return selected
    }

}
