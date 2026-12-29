//
//  PFColorConversionPass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import Metal

enum PFColorConversionPass {

    static func decode(
        _ job: PFRenderJob,
        _ planes: [MTLTexture],
        _ output: MTLTexture,
        color: PFFrameColor
    ) throws {
        guard let first = planes.first, (1...2).contains(planes.count),
            first.width == output.width, first.height == output.height
        else {
            throw PFError.render("Invalid input plane count or dimensions.")
        }
        let nv12 = planes.count == 2
        var p = SIMD4<UInt32>(
            color.transfer.rawValue, color.alpha.rawValue, color.matrix.rawValue,
            (nv12 ? 1 : 0) | (color.videoRange ? 2 : 0) | (color.chromaSite.rawValue << 2))
        try job.run("pf_decode", [first, nv12 ? planes[1] : first], output: output) {
            $0.setBytes(&p, length: 16, index: 0)
        }
    }

    static func encode(
        _ job: PFRenderJob, _ input: MTLTexture, _ output: MTLTexture,
        color: PFFrameColor, mirrored: Bool = false
    ) throws {
        var p = SIMD4<UInt32>(color.transfer.rawValue, color.alpha.rawValue, mirrored ? 1 : 0, 0)
        try job.run("pf_encode", [input], output: output) { $0.setBytes(&p, length: 16, index: 0) }
    }

}
