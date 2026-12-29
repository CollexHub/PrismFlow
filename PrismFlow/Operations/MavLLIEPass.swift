//
//  MavLLIEPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/16.
//

import Foundation
import Metal

// MARK: - MavLLIEUniform

/// Low-light image enhancement (LLIE) parameters.
///
/// Used for host configuration, recipe serialization and Metal uniforms.
///
/// Field types, order and layout must match
/// MavLLIEUniform in MavLLIE.metal.
public struct MavLLIEUniform: Codable, Equatable, Sendable {

    /// The gamma correction exponent.
    ///
    /// Controls the nonlinear lift in dark regions.
    /// Lower values produce a stronger lift.
    ///
    /// Range 0.1 through 1.0. Defaults to 0.65.
    public var gamma: Float

    /// Overall enhancement strength.
    ///
    /// A value of 0.0 preserves the source.
    /// A value of 1.0 applies full enhancement.
    ///
    /// Range 0.0 through 1.0. Defaults to 0.8.
    public var intensity: Float

    /// Maximum luminance gain.
    ///
    /// Caps the boost in very dark areas
    /// to limit amplification of shadow noise.
    ///
    /// A gain of 2.0 allows up to 1 EV.
    /// A gain of 4.0 allows up to 2 EV.
    /// A gain of 8.0 allows up to 3 EV.
    ///
    /// The minimum is 1.0. Defaults to 4.0.
    public var maxGain: Float

    /// The start of highlight protection.
    ///
    /// Above this luminance, the shader
    /// gradually reduces the lift.
    ///
    /// Defaults to 0.10.
    public var highlightStart: Float

    /// The end of highlight protection.
    ///
    /// At or above this luminance, the shader
    /// leaves the pixel unchanged.
    ///
    /// Defaults to 0.65.
    public var highlightEnd: Float

    /// Creates low-light enhancement parameters.
    public init(
        gamma: Float = 0.65,
        intensity: Float = 0.8,
        maxGain: Float = 4.0,
        highlightStart: Float = 0.10,
        highlightEnd: Float = 0.65
    ) {
        self.gamma = gamma
        self.intensity = intensity
        self.maxGain = maxGain
        self.highlightStart = highlightStart
        self.highlightEnd = highlightEnd
    }

    /// Validates LLIE parameters.
    ///
    /// Checks finite values, valid ranges and the order
    /// of the highlight thresholds before GPU submission.
    func validate() throws {

        guard gamma.isFinite,
              (0.1...1.0).contains(gamma) else {
            throw MavError.render("LLIE gamma must be in 0.1...1.0.")
        }

        guard intensity.isFinite,
              (0.0...1.0).contains(intensity) else {
            throw MavError.render("LLIE intensity must be in 0.0...1.0.")
        }

        guard maxGain.isFinite,
              maxGain >= 1.0 else {
            throw MavError.render("LLIE maximum luminance gain must be at least 1.0.")
        }

        guard highlightStart.isFinite,
              (0.0...0.999).contains(highlightStart) else {
            throw MavError.render("Invalid LLIE highlight protection start threshold.")
        }

        guard highlightEnd.isFinite,
              highlightEnd >= highlightStart + 0.001,
              highlightEnd <= 1.0 else {
            throw MavError.render("Invalid LLIE highlight protection end threshold.")
        }
    }

}

// MARK: - MavLLIEPass

/// A low-light image enhancement processor.
///
/// Lifts low-light images using gamma correction.
///
/// Input and output use linear sRGB
/// with premultiplied alpha in RGBA16Float.
///
/// One compute kernel applies enhancement,
/// limits gain and protects highlights and RGB channels.
enum MavLLIEPass {

    /// Encodes a low-light enhancement dispatch.
    ///
    /// - Parameters:
    ///   - job: The Metal render job for this frame.
    ///   - input: The source image texture.
    ///   - output: The enhanced output texture.
    ///   - uniform: The LLIE parameters.
    ///
    /// - Throws: An error for invalid parameters or a failed compute encoding.
    static func encode(
        _ job: MavRenderJob,
        _ input: MTLTexture,
        _ output: MTLTexture,
        uniform: MavLLIEUniform
    ) throws {

        // Validate algorithm parameters.
        try uniform.validate()

        // Create an independent parameter copy for this compute job.
        // Pass these parameters to Metal through setBytes.
        var uniform = uniform

        // Run the mav_llie kernel in MavLLIE.metal.
        //
        // texture(0)  Input texture bound by MavRenderJob
        // texture(1)  Output texture bound by MavRenderJob
        // buffer(0)   LLIE parameters
        try job.run("mav_llie", [input], output: output) {

            // The current uniform contains five Float values, totaling 20 bytes.
            // Copy parameter bytes directly without allocating an extra MTLBuffer.
            $0.setBytes(
                &uniform,
                length: MemoryLayout<MavLLIEUniform>.stride,
                index: 0
            )
        }
    }

}
