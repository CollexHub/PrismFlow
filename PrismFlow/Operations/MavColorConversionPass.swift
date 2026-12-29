//
//  MavColorConversionPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import Metal

enum MavColorConversionPass {

    static func decode(
        _ job: MavRenderJob,
        _ planes: [MTLTexture],
        _ output: MTLTexture,
        color: MavFrameColor
    ) throws {
        guard let first = planes.first, (1...2).contains(planes.count),
            first.width == output.width, first.height == output.height
        else {
            throw MavError.render("Invalid input plane count or dimensions.")
        }
        let nv12 = planes.count == 2
        var p = SIMD4<UInt32>(
            color.transfer.rawValue, color.alpha.rawValue, color.matrix.rawValue,
            (nv12 ? 1 : 0) | (color.videoRange ? 2 : 0) | (color.chromaSite.rawValue << 2))
        try job.run("mav_decode", [first, nv12 ? planes[1] : first], output: output) {
            $0.setBytes(&p, length: 16, index: 0)
        }
    }

    static func encode(
        _ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        color: MavFrameColor, mirrored: Bool = false
    ) throws {
        var p = SIMD4<UInt32>(color.transfer.rawValue, color.alpha.rawValue, mirrored ? 1 : 0, 0)
        try job.run("mav_encode", [input], output: output) { $0.setBytes(&p, length: 16, index: 0) }
    }

}
