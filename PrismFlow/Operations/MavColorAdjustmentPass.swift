//
//  MavColorAdjustmentPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/28.
//

import Foundation
import Metal

public final class MavColorAdjustmentPass: MavCustomFilter {

    public static let id = "com.mavis.color-adjustment.v1"

    private static let kernelName = "mav_color_adjustment"

    public let pipeline: any MTLComputePipelineState

    public struct MavParameters: Codable, Equatable, Sendable {

        public var saturation, contrast, brightness, warmth: Float
        public var exposureEV, shadows, highlights, blacks, whites: Float
        public var gamma, vibrance, tint, hueDegrees, intensity: Float

        public init(
            saturation: Float = 1,
            contrast: Float = 1,
            brightness: Float = 0,
            warmth: Float = 0,
            exposureEV: Float = 0,
            shadows: Float = 0,
            highlights: Float = 0,
            blacks: Float = 0,
            whites: Float = 0,
            gamma: Float = 1,
            vibrance: Float = 0,
            tint: Float = 0,
            hueDegrees: Float = 0,
            intensity: Float = 1
        ) {
            self.saturation = saturation
            self.contrast = contrast
            self.brightness = brightness
            self.warmth = warmth
            self.exposureEV = exposureEV
            self.shadows = shadows
            self.highlights = highlights
            self.blacks = blacks
            self.whites = whites
            self.gamma = gamma
            self.vibrance = vibrance
            self.tint = tint
            self.hueDegrees = hueDegrees
            self.intensity = intensity
        }

        /// Uses neutral values for adjustments missing in older recipes.
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)

            func read(_ key: CodingKeys, _ fallback: Float) throws -> Float {
                try values.decodeIfPresent(Float.self, forKey: key) ?? fallback
            }

            try self.init(
                saturation: read(.saturation, 1),
                contrast: read(.contrast, 1),
                brightness: read(.brightness, 0),
                warmth: read(.warmth, 0),
                exposureEV: read(.exposureEV, 0),
                shadows: read(.shadows, 0),
                highlights: read(.highlights, 0),
                blacks: read(.blacks, 0),
                whites: read(.whites, 0),
                gamma: read(.gamma, 1),
                vibrance: read(.vibrance, 0),
                tint: read(.tint, 0),
                hueDegrees: read(.hueDegrees, 0),
                intensity: read(.intensity, 1)
            )
        }

    }

    private struct MavUniforms {
        var light: SIMD4<Float>
        var balance: SIMD4<Float>
        var zones: SIMD4<Float>
        var chroma: SIMD4<Float>
    }

    public init(device: any MTLDevice) throws {
        let bundle = Bundle(for: MavColorAdjustmentPass.self)
        let library: MTLLibrary

        do {
            library = try device.makeDefaultLibrary(bundle: bundle)
        } catch {
            throw MavError.libraryLoadingFailed(bundleURL: bundle.bundleURL, underlying: error)
        }

        pipeline = try MavPipelineStateCache(library: library).computePipeline(named: Self.kernelName)
    }

    public func bind(_ p: MavParameters, to encoder: any MTLComputeCommandEncoder) throws {
        func check(
            _ value: Float,
            _ range: ClosedRange<Float>,
            _ name: String
        ) throws {
            guard value.isFinite, range.contains(value) else {
                throw MavError.render("\(name) must be in the range \(range).")
            }
        }

        try check(p.saturation, 0...2, "Saturation")
        try check(p.contrast, 0...2, "Contrast")
        try check(p.brightness, -1...1, "Brightness")
        try check(p.warmth, -1...1, "Warmth")
        try check(p.exposureEV, -4...4, "Exposure")
        try check(p.shadows, -1...1, "Shadows")
        try check(p.highlights, -1...1, "Highlights")
        try check(p.blacks, -1...1, "Blacks")
        try check(p.whites, -1...1, "Whites")
        try check(p.gamma, 0.5...2, "Gamma")
        try check(p.vibrance, -1...1, "Vibrance")
        try check(p.tint, -1...1, "Green–magenta tint")
        try check(p.hueDegrees, -180...180, "Hue angle")
        try check(p.intensity, 0...1, "Overall intensity")

        let warm = p.warmth * 0.5
        let tint = p.tint * 0.25
        let angle = p.hueDegrees * (.pi / 180)

        var uniform = MavUniforms(
            light: SIMD4(
                exp2(p.exposureEV),
                p.contrast,
                p.brightness,
                1 / p.gamma
            ),
            balance: SIMD4(
                exp2(warm + tint),
                exp2(-tint),
                exp2(-warm + tint),
                p == MavParameters() ? 0 : p.intensity
            ),
            zones: SIMD4(
                p.blacks * 0.08,
                p.shadows * 0.09,
                p.highlights * 0.12,
                p.whites * 0.14
            ),
            chroma: SIMD4(
                p.saturation,
                p.vibrance,
                cos(angle),
                sin(angle)
            )
        )

        encoder.setBytes(&uniform, length: MemoryLayout<MavUniforms>.stride, index: 0)
    }

}
