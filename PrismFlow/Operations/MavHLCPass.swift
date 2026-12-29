//
//  MavHLCPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/17.
//

import Foundation
import Metal

/// Local highlight suppression parameters in the same field order as the seven floats in MavHLC.metal.
public struct MavHLCUniform: Codable, Equatable, Sendable {
    public var intensity: Float
    public var threshold: Float
    public var compression: Float
    public var localContrast: Float
    /// Outer sampling radius for a reference image with a short side of 1,080 pixels.
    public var radius: Float
    public var coverageStart: Float
    public var coverageEnd: Float

    public init(
        intensity: Float = 0.8,
        threshold: Float = 0.65,
        compression: Float = 1,
        localContrast: Float = 0.20,
        radius: Float = 32,
        coverageStart: Float = 0.20,
        coverageEnd: Float = 0.70
    ) {
        self.intensity = intensity
        self.threshold = threshold
        self.compression = compression
        self.localContrast = localContrast
        self.radius = radius
        self.coverageStart = coverageStart
        self.coverageEnd = coverageEnd
    }

    func validate() throws {
        guard (0...1).contains(intensity), (0...1).contains(threshold),
              (0...1).contains(localContrast) else {
            throw MavError.render("HLC intensity, threshold, and local luminance difference must be in 0...1.")
        }
        guard compression.isFinite, compression >= 0, radius.isFinite, radius > 0 else {
            throw MavError.render("Invalid HLC compression factor or sampling radius.")
        }
        guard coverageStart >= 0, coverageEnd <= 1, coverageStart < coverageEnd else {
            throw MavError.render("HLC coverage must satisfy 0 <= start < end <= 1.")
        }
    }
}

enum MavHLCPass {
    static func encode(
        _ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        uniform: MavHLCUniform
    ) throws {
        try uniform.validate()
        var parameters = uniform
        try job.run("mav_hlc", [input], output: output) {
            $0.setBytes(&parameters, length: MemoryLayout<MavHLCUniform>.stride, index: 0)
        }
    }
}
