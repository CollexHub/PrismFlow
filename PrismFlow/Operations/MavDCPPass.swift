//
//  MavDCPPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/20.
//

import Foundation
import Metal

/// Dark channel prior dehazing. Window radii use pixels on the cropped, upright canvas.
/// For SDR images in linear sRGB. Each DCP node estimates atmospheric light across its entire image.
public struct MavDCPUniform: Codable, Equatable, Sendable {
    /// A smaller estimation window and a gain limit of 2× suit distant scenes with sky.
    public static let gentle = MavDCPUniform(darkRadius: 6, guideRadius: 16, omega: 0.72, tMin: 0.50)

    /// Dark channel minimum-filter radius from 0 to 63. The default window is 15 × 15.
    public var darkRadius: UInt32
    /// Guided-filter radius from 0 to 128. The default window is 41 × 41.
    public var guideRadius: UInt32
    /// Haze density from 0 to 1. Higher values reduce estimated transmission.
    public var omega: Float
    /// Minimum transmission from 0.01 to 1. Bounds recovery gain at 1 / tMin.
    public var tMin: Float
    /// Variance regularization of at least 1e-7. Higher values give smoother results.
    public var epsilon: Float
    /// Mix of the restored image into the original from 0 to 1.
    public var strength: Float

    public init(
        darkRadius: UInt32 = 7,
        guideRadius: UInt32 = 20,
        omega: Float = 0.95,
        tMin: Float = 0.15,
        epsilon: Float = 0.001,
        strength: Float = 1
    ) {
        self.darkRadius = darkRadius
        self.guideRadius = guideRadius
        self.omega = omega
        self.tMin = tMin
        self.epsilon = epsilon
        self.strength = strength
    }

    var isBypassed: Bool { strength == 0 || omega == 0 || tMin == 1 }

    func validate() throws {
        guard darkRadius <= 63, guideRadius <= 128 else {
            throw MavError.render("The DCP dark channel radius must be in 0...63 and the guided filter radius in 0...128.")
        }
        guard (0...1).contains(omega), (0...1).contains(strength),
              (0.01...1).contains(tMin) else {
            throw MavError.render("DCP haze factor and intensity must be in 0...1 and minimum transmission in 0.01...1.")
        }
        guard epsilon.isFinite, epsilon >= 1e-7 else {
            throw MavError.render("The DCP guided filter regularization term must be finite and at least 1e-7.")
        }
    }
}

/// Estimates atmospheric light, refines transmission and restores color in one job without CPU readback.
enum MavDCPPass {
    /// Matches the 32-byte uint4 config and float4 weight in MavDCP.metal.
    private struct Parameters {
        var config: SIMD4<UInt32>
        let weight: SIMD4<Float>
    }

    // Match the Metal layout. Each group produces one float4. Each thread in the final group reads one partial sum.
    private static let groupSize = 256
    // The histogram, cutoff, and three padding elements precede air and the per-group RGBA partial sums.
    private static let stateBytes = 1028 * MemoryLayout<UInt32>.stride
        + (1 + groupSize) * MemoryLayout<SIMD4<Float>>.stride

    struct Layout {
        let width: Int
        let height: Int

        /// Two R32Float textures, two RGBA32Float textures and a private statistics buffer for each node.
        var workingBytes: Int { width * height * (2 * 4 + 2 * 16) + stateBytes }
    }

    static func encode(
        _ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        uniform u: MavDCPUniform, pool: MavTexturePool
    ) throws {
        let scalar = MavTexturePool.MavDescriptor(width: input.width, height: input.height,
                                                 pixelFormat: .r32Float)
        let vector = MavTexturePool.MavDescriptor(width: input.width, height: input.height,
                                                 pixelFormat: .rgba32Float)
        let row = try pool.acquire(scalar, for: job.buffer)
        let dark = try pool.acquire(scalar, for: job.buffer)
        let sums = try pool.acquire(vector, for: job.buffer)
        let coefficients = try pool.acquire(vector, for: job.buffer)

        guard let state = job.context.device.makeBuffer(length: stateBytes, options: .storageModePrivate),
              let blit = job.buffer.makeBlitCommandEncoder() else {
            throw MavError.render("Cannot create the DCP statistics buffer or its clearing encoder.")
        }
        state.label = "MavDCPState"
        blit.fill(buffer: state, range: 0..<stateBytes, value: 0)
        blit.endEncoding()

        var params = Parameters(
            config: .init(u.darkRadius, u.guideRadius, 0, 0),
            weight: .init(u.omega, u.tMin, u.epsilon, u.strength)
        )
        func bind(_ encoder: MTLComputeCommandEncoder) {
            encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        }
        func bindWithState(_ encoder: MTLComputeCommandEncoder) {
            bind(encoder)
            encoder.setBuffer(state, offset: 0, index: 1)
        }

        // The first pass computes the original dark channel and histogram, then averages candidate colors in the upper percentile by weight.
        try job.run("mav_dcp_minx", [input], output: row, bind: bindWithState)
        try job.run("mav_dcp_miny", [row, input], output: dark, bind: bindWithState)
        try estimateAirlight(job, input: input, dark: dark, state: state)

        // setBytes copies parameters at encoding time. The second pass normalizes by atmospheric light and overwrites the spent dark channel.
        params.config.z = 1
        let transmission = dark
        try job.run("mav_dcp_minx", [input], output: row, bind: bindWithState)
        try job.run("mav_dcp_miny", [row, input], output: transmission, bind: bindWithState)

        // Reuse the single-channel row buffer for alpha weights. Keep statistics in Float32 to reduce cancellation when computing variance.
        let weights = row
        try job.run("mav_dcp_statsx", [input, transmission], output: sums) { encoder in
            bind(encoder)
            encoder.setTexture(weights, index: 3)
        }
        try job.run("mav_dcp_coeffy", [sums, weights, input], output: coefficients, bind: bind)

        // After solving for coefficients, discard the original statistics. Combine the last vertical filter with scene recovery.
        let meanRow = sums
        try job.run("mav_dcp_meanx", [coefficients], output: meanRow, bind: bind)
        try job.run("mav_dcp_resolve", [input, meanRow], output: output, bind: bindWithState)
    }

    /// One thread computes the threshold. Groups sum candidate colors and one full group combines their results.
    private static func estimateAirlight(
        _ job: MavRenderJob, input: MTLTexture, dark: MTLTexture, state: MTLBuffer
    ) throws {
        func dispatch(
            _ name: String, groups: Int = 1, threads: Int = groupSize,
            setup: (MTLComputeCommandEncoder) -> Void = { _ in }
        ) throws {
            let pipeline = try job.context.computePipeline(named: name)
            guard threads <= pipeline.maxTotalThreadsPerThreadgroup else {
                throw MavError.render("The thread count for DCP atmospheric light reduction exceeds the device limit.")
            }
            guard let encoder = job.buffer.makeComputeCommandEncoder() else {
                throw MavError.render("Cannot create the DCP atmospheric light compute encoder.")
            }
            defer { encoder.endEncoding() }
            encoder.label = name
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(state, offset: 0, index: 1)
            setup(encoder)

            encoder.dispatchThreadgroups(
                MTLSize(width: groups, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: threads, height: 1, depth: 1)
            )
        }

        try dispatch("mav_dcp_threshold", threads: 1)
        // Groups that were never dispatched contribute zero because their entries were cleared at the start.
        let groups = min(groupSize, (input.width * input.height + groupSize - 1) / groupSize)
        try dispatch("mav_dcp_select", groups: groups) { encoder in
            encoder.setTexture(input, index: 0)
            encoder.setTexture(dark, index: 2)
        }
        try dispatch("mav_dcp_air")
    }
}

extension MavDCPPass {
    static func parameters(_ u: MavDCPUniform, round: UInt32) -> Data {
        let p = Parameters(config: .init(u.darkRadius, u.guideRadius, round, 0),
                           weight: .init(u.omega, u.tMin, u.epsilon, u.strength))
        return withUnsafeBytes(of: p) { Data($0) }
    }

    static func operation(_ step: MavRecipeCompiler.Step) throws -> MavOperationDescriptor {
        try .image(step, kernel: "mav_dcp", layout: { image in
            let scalar = try MavTextureDescriptor(width: image.width, height: image.height,
                                                  pixelFormat: .r32Float, content: .data)
            let vector = try MavTextureDescriptor(width: image.width, height: image.height,
                                                  pixelFormat: .rgba32Float, content: .data)
            let state = try MavBufferDescriptor(length: stateBytes, alignment: 16)
            var items: [String: MavResourceDescriptor] = ["state": .buffer(state)]
            for name in ["row0", "dark", "row1", "transmission", "weights"] { items[name] = .texture(scalar) }
            for name in ["sums", "coeff", "mean"] { items[name] = .texture(vector) }
            return .init(outputs: ["output": .texture(image)], temporaries: items)
        }, passes: { e, image in
            let input = try e.inputID()
            let state = e.temporaryID("state")
            let grid = MavDispatchDescriptor.image2D(width: image.width, height: image.height)
            let groups = min(groupSize, (image.width * image.height + groupSize - 1) / groupSize)
            let stats = MavResourceBinding.buffer(state, index: 1, access: .readWrite)
            let read = MavResourceBinding.buffer(state, index: 1, access: .read)
            func params(_ round: Int) -> MavResourceBinding {
                .parameter(slot: round, index: 0, length: 32, alignment: 16)
            }
            func src(_ id: String, _ index: Int = 0) -> MavResourceBinding {
                .texture(id, index: index, access: .read)
            }
            func dst(_ id: String, _ index: Int = 1) -> MavResourceBinding {
                .texture(id, index: index, access: .write)
            }
            try e.addPass("clear", kind: .blitFill(buffer: state, length: stateBytes))
            let dark = e.temporaryID("dark")
            let row0 = e.temporaryID("row0")
            try e.compute("minx0", kernel: "mav_dcp_minx", dispatch: grid, [src(input), dst(row0), params(0), read])
            try e.compute("miny0", kernel: "mav_dcp_miny", dispatch: grid,
                          [src(row0), dst(dark), src(input, 2), params(0), stats])
            try e.compute("mav_dcp_threshold", dispatch: .singleThread, [stats])
            try e.compute("mav_dcp_select", dispatch: .threadgroups1D(groups: groups, threadsPerGroup: groupSize),
                          [src(input), src(dark, 2), stats])
            try e.compute("mav_dcp_air", dispatch: .threadgroups1D(groups: 1, threadsPerGroup: groupSize), [stats])
            let row1 = e.temporaryID("row1")
            let transmission = e.temporaryID("transmission")
            try e.compute("minx1", kernel: "mav_dcp_minx", dispatch: grid, [src(input), dst(row1), params(1), read])
            try e.compute("miny1", kernel: "mav_dcp_miny", dispatch: grid,
                          [src(row1), dst(transmission), src(input, 2), params(1), read])
            let sums = e.temporaryID("sums")
            let weights = e.temporaryID("weights")
            let coeff = e.temporaryID("coeff")
            let mean = e.temporaryID("mean")
            try e.compute("mav_dcp_statsx", dispatch: grid,
                          [src(input), dst(sums), src(transmission, 2), dst(weights, 3), params(1)])
            try e.compute("mav_dcp_coeffy", dispatch: grid,
                          [src(sums), dst(coeff), src(weights, 2), src(input, 3), params(1)])
            try e.compute("mav_dcp_meanx", dispatch: grid, [src(coeff), dst(mean), params(1)])
            try e.compute("mav_dcp_resolve", dispatch: grid,
                          [src(input), dst(try e.outputID()), src(mean, 2), params(1), read])
        })
    }
}
