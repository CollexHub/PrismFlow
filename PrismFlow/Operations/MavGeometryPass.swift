//
//  MavGeometryPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import CoreGraphics
import ImageIO
import Metal

enum MavGeometryPass {
    static func encode(
        _ job: MavRenderJob,
        _ input: MTLTexture,
        _ output: MTLTexture,
        orientation: CGImagePropertyOrientation, crop: CGRect, mirrored: Bool
    ) throws {
        var r = SIMD4<Float>(Float(crop.origin.x), Float(crop.origin.y), Float(crop.width), Float(crop.height))
        var flags = SIMD2<UInt32>(orientation.rawValue, mirrored ? 1 : 0)
        try job.run("mav_geometry", [input], output: output) {
            $0.setBytes(&r, length: 16, index: 0)
            $0.setBytes(&flags, length: 8, index: 1)
        }
    }
}
