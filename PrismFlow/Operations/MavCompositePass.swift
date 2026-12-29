//
//  MavCompositePass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import CoreGraphics
import Metal

enum MavCompositePass {

    static func encode(
        _ job: MavRenderJob,
        _ input: MTLTexture,
        _ output: MTLTexture,
        layer: MavLayer,
        texture: MTLTexture,
        mask: MTLTexture?
    ) throws {
        let rect = layer.rect
        var r = SIMD4<Float>(
            Float(rect.origin.x), Float(rect.origin.y), Float(rect.size.width), Float(rect.size.height))
        guard r.x.isFinite, r.y.isFinite, r.z.isFinite, r.w.isFinite, r.z > 0, r.w > 0,
            (0...1).contains(layer.opacity), texture.textureType == .type2D,
            texture.pixelFormat == .rgba16Float
        else { throw MavError.render("Invalid layer position, opacity, or working format.") }
        if let mask, mask.textureType != .type2D || ![.r8Unorm, .rgba16Float].contains(mask.pixelFormat) {
            throw MavError.render("A mask requires a 2D r8Unorm or rgba16Float texture.")
        }
        var mix = SIMD2<Float>(layer.opacity, mask == nil ? 0 : 1)
        try job.run("mav_composite", [input, texture, mask ?? texture], output: output) {
            $0.setBytes(&r, length: 16, index: 0)
            $0.setBytes(&mix, length: 8, index: 1)
        }
    }

}
