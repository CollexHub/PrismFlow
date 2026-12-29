//
//  MavBLCPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/19.
//

import CoreMedia
import Foundation
import ImageIO
import Metal

/// Backlight settings in the upright, cropped canvas with its origin at the top left.
public struct MavBLCUniform: Codable, Equatable, Sendable {
    /// Ellipse center and radii normalized by canvas width and height.
    public var center: SIMD2<Float>
    public var radius: SIMD2<Float>
    /// Overall strength from 0 to 1. Zero bypasses compensation.
    public var intensity: Float
    /// The fraction of the subject edge to feather, from 0.01 to 1.
    public var feather: Float
    /// Target linear luminance from 0.01 to 0.45. Exposure and highlight limits bound the gain.
    public var targetLuminance: Float
    /// Maximum compensation in EV, from 0 to 2.
    public var maxExposureEV: Float
    /// Time constants for increasing and reducing video compensation, in seconds.
    public var attackTime: Float
    public var releaseTime: Float

    public init(
        intensity: Float = 0.8,
        targetLuminance: Float = 0.18,
        maxExposureEV: Float = 1.5,
        feather: Float = 0.35,
        center: SIMD2<Float> = .init(0.5, 0.5),
        radius: SIMD2<Float> = .init(0.25, 0.35),
        attackTime: Float = 0.15,
        releaseTime: Float = 0.30
    ) {
        self.intensity = intensity
        self.targetLuminance = targetLuminance
        self.maxExposureEV = maxExposureEV
        self.feather = feather
        self.center = center
        self.radius = radius
        self.attackTime = attackTime
        self.releaseTime = releaseTime
    }

    var isBypassed: Bool { intensity == 0 || maxExposureEV == 0 }

    func validate() throws {
        guard (0...1).contains(center.x), (0...1).contains(center.y),
              radius.x > 0, radius.x <= 1, radius.y > 0, radius.y <= 1 else {
            throw MavError.render("The BLC center must be inside the canvas and the normalized radius must be greater than 0 and at most 1.")
        }
        guard (0...1).contains(intensity), (0.01...1).contains(feather),
              (0.01...0.45).contains(targetLuminance), (0...2).contains(maxExposureEV) else {
            throw MavError.render("BLC intensity, feather ratio, target luminance, or exposure limit is out of range.")
        }
        guard attackTime.isFinite, attackTime > 0, releaseTime.isFinite, releaseTime > 0 else {
            throw MavError.render("The BLC time constant must be finite and positive.")
        }
    }
}

/// Pass one independent instance per video stream with its frames. Replace it on source changes or seeks.
/// Publish only after GPU success. History stays out of recipes and requires no CPU pixel or exposure readback.
public final class MavBLCHistory: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Snapshot?
    private var generation: UInt64 = 0
    let plannedHistory = MavHistoryStore()

    /// Discard old generations on source changes or seeks. Older in-flight frames cannot overwrite the new state.
    public func reset() {
        lock.withLock {
            latest = nil
            generation &+= 1
        }
        plannedHistory.reset()
    }

    public init() {}

    fileprivate struct Snapshot {
        let timestamp: CMTime
        let crop: CGRect
        let orientation: CGImagePropertyOrientation
        var nodes: [Int: (uniform: MavBLCUniform, size: SIMD2<Int>, state: MTLBuffer)] = [:]
    }

    /// Use one completed snapshot throughout a frame so history stays consistent across multiple BLC nodes.
    final class Frame {
        private let previous: Snapshot?
        fileprivate var current: Snapshot
        fileprivate let generation: UInt64

        init?(_ frame: MavImageFrame, crop: CGRect, target: MavRenderTarget) {
            guard let history = frame.blcHistory, let time = frame.timestamp, time.isNumeric else { return nil }
            if case .image = target { return nil }
            if case .image = frame.storage { return nil }
            (previous, generation) = history.lock.withLock { (history.latest, history.generation) }
            current = Snapshot(timestamp: time, crop: crop, orientation: frame.orientation)
        }

        fileprivate func record(node: Int, uniform: MavBLCUniform, input: MTLTexture,
                                state: MTLBuffer) -> (buffer: MTLBuffer, delta: Float)? {
            let size = SIMD2(input.width, input.height)
            current.nodes[node] = (uniform, size, state)
            guard let previous, previous.crop == current.crop, previous.orientation == current.orientation,
                  let old = previous.nodes[node], old.uniform == uniform, old.size == size,
                  old.state.device === state.device else { return nil }
            let dt = CMTimeSubtract(current.timestamp, previous.timestamp).seconds
            guard dt > 0, dt <= 1 else { return nil }
            return (old.state, Float(dt))
        }
    }

    func publish(_ frame: Frame) {
        lock.withLock {
            guard generation == frame.generation else { return }
            if let latest, CMTimeCompare(frame.current.timestamp, latest.timestamp) <= 0 { return }
            latest = frame.current
        }
    }
}

enum MavBLCPass {
    /// Matches the three-float4 layout of MavBLCUniform in MavBLC.metal.
    private struct Parameters {
        let roi: SIMD4<Float>
        let tone: SIMD4<Float>
        let time: SIMD4<Float>
    }

    private static let threads = 256
    private static let meterStride = 32 // float4 + float, aligned to 16 bytes
    private static let stateBytes = MemoryLayout<SIMD4<Float>>.stride

    struct Layout {
        let width: Int
        let height: Int
        let groups: Int

        init(width: Int, height: Int) {
            self.width = (width + 3) / 4
            self.height = (height + 3) / 4
            groups = (self.width * self.height + threads - 1) / threads
        }

        /// Low-resolution RG16F and R16F textures, group statistics, current exposure and last valid exposure.
        var workingBytes: Int { width * height * 6 + groups * meterStride + 2 * stateBytes }
    }

    static func encode(
        _ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        uniform u: MavBLCUniform, pool: MavTexturePool, node: Int, frame: MavBLCHistory.Frame?
    ) throws {
        let layout = Layout(width: input.width, height: input.height)
        let low = try pool.acquire(.init(width: layout.width, height: layout.height,
                                         pixelFormat: .rg16Float), for: job.buffer)
        let light = try pool.acquire(.init(width: layout.width, height: layout.height,
                                           pixelFormat: .r16Float), for: job.buffer)
        let device = job.context.device
        guard let partials = device.makeBuffer(length: layout.groups * meterStride, options: .storageModePrivate),
              let state = device.makeBuffer(length: stateBytes, options: .storageModePrivate) else {
            throw MavError.render("Cannot allocate the BLC metering statistics or exposure state buffer.")
        }

        let previous = frame?.record(node: node, uniform: u, input: input, state: state)
        var params = Parameters(
            roi: .init(u.center.x, u.center.y, u.radius.x, u.radius.y),
            tone: .init(u.intensity, u.targetLuminance, u.maxExposureEV, u.feather),
            time: .init(previous?.delta ?? 0, u.attackTime, u.releaseTime, previous == nil ? 0 : 1)
        )

        func bind(_ encoder: MTLComputeCommandEncoder) {
            encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        }

        // Metering and reduction use full 1D threadgroups. Inactive lanes at the end must still reach the barrier.
        func reduce(_ name: String, groups: Int, setup: (MTLComputeCommandEncoder) -> Void) throws {
            let pipeline = try job.context.computePipeline(named: name)
            guard pipeline.maxTotalThreadsPerThreadgroup >= threads else {
                throw MavError.render("BLC metering requires 256 threads per threadgroup.")
            }
            guard let encoder = job.buffer.makeComputeCommandEncoder() else {
                throw MavError.render("Cannot create the BLC compute encoder.")
            }
            encoder.label = name
            encoder.setComputePipelineState(pipeline)
            bind(encoder)
            encoder.setBuffer(partials, offset: 0, index: 1)
            setup(encoder)
            encoder.dispatchThreadgroups(
                MTLSize(width: groups, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1)
            )
            encoder.endEncoding()
        }

        try reduce("mav_blc_meter", groups: layout.groups) { encoder in
            encoder.setTexture(input, index: 0)
            encoder.setTexture(low, index: 1)
        }
        try reduce("mav_blc_resolve", groups: 1) { encoder in
            var count = UInt32(layout.groups)
            encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 2)
            encoder.setBuffer(state, offset: 0, index: 3)
            if let previous {
                encoder.setBuffer(previous.buffer, offset: 0, index: 4)
            } else {
                var zero = SIMD4<Float>.zero
                encoder.setBytes(&zero, length: stateBytes, index: 4)
            }
        }
        try job.run("mav_blc_light", [low], output: light)
        try job.run("mav_blc_apply", [input, light], output: output) { encoder in
            bind(encoder)
            encoder.setBuffer(state, offset: 0, index: 3)
        }
    }
}

extension MavBLCPass {
    static func operation(_ step: MavRecipeCompiler.Step) throws -> MavOperationDescriptor {
        try .image(step, kernel: "mav_blc", layout: { image in
            let size = Layout(width: image.width, height: image.height)
            let low = try MavTextureDescriptor(width: size.width, height: size.height,
                                               pixelFormat: .rg16Float, content: .data)
            let light = try MavTextureDescriptor(width: size.width, height: size.height,
                                                 pixelFormat: .r16Float, content: .data)
            let meter = try MavBufferDescriptor(length: size.groups * meterStride, alignment: 16)
            let state = try MavBufferDescriptor(length: stateBytes, alignment: 16)
            let exposure = try MavHistoryRequirement(descriptor: .buffer(state), policy: .latestCompleted,
                                                     maximumInterval: 1)
            return .init(outputs: ["output": .texture(image)],
                         temporaries: ["low": .texture(low), "light": .texture(light), "meter": .buffer(meter)],
                         history: ["exposure": exposure])
        }, passes: { e, image in
            let size = Layout(width: image.width, height: image.height)
            let input = try e.inputID()
            let low = e.temporaryID("low")
            let light = e.temporaryID("light")
            let meter = e.temporaryID("meter")
            let state = e.currentID("exposure")
            let params = MavResourceBinding.parameter(slot: 0, index: 0, length: 48, alignment: 16)
            try e.compute("mav_blc_meter", dispatch: .threadgroups1D(groups: size.groups, threadsPerGroup: threads), [
                .texture(input, index: 0, access: .read), .texture(low, index: 1, access: .write),
                params, .buffer(meter, index: 1, access: .write)
            ])
            try e.compute("mav_blc_resolve", dispatch: .threadgroups1D(groups: 1, threadsPerGroup: threads), [
                params, .buffer(meter, index: 1, access: .read),
                .parameter(slot: 1, index: 2, length: 4, alignment: 4),
                .buffer(state, index: 3, access: .write),
                .buffer(e.previousID("exposure"), index: 4, access: .read)
            ])
            try e.compute("mav_blc_light", dispatch: .image2D(width: size.width, height: size.height), [
                .texture(low, index: 0, access: .read), .texture(light, index: 1, access: .write)
            ])
            try e.compute("mav_blc_apply", dispatch: .image2D(width: image.width, height: image.height), [
                .texture(input, index: 0, access: .read), .texture(try e.outputID(), index: 1, access: .write),
                .texture(light, index: 2, access: .read), params, .buffer(state, index: 3, access: .read)
            ])
        })
    }

    static func parameters(_ u: MavBLCUniform, delta: Float?) -> Data {
        let p = Parameters(roi: .init(u.center.x, u.center.y, u.radius.x, u.radius.y),
                           tone: .init(u.intensity, u.targetLuminance, u.maxExposureEV, u.feather),
                           time: .init(delta ?? 0, u.attackTime, u.releaseTime, delta == nil ? 0 : 1))
        return withUnsafeBytes(of: p) { Data($0) }
    }
}
