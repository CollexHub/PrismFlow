//
//  MavLUTPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import Metal

enum MavLUTPass {

    static func encode(
        _ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        lut: MavRenderResourceStore.MavLUT, intensity: Float
    ) throws {
        guard (0...1).contains(intensity) else {
            throw MavError.render("LUT intensity must be in 0...1.")
        }
        var low = SIMD4<Float>(lut.domainMin, intensity)
        var high = SIMD4<Float>(lut.domainMax, 0)
        try job.run("mav_lut", [input, lut.texture], output: output) {
            $0.setBytes(&low, length: 16, index: 0)
            $0.setBytes(&high, length: 16, index: 1)
        }
    }

}
