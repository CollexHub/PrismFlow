//
//  MavExposurePass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import Metal

enum MavExposurePass {

    static func encode(_ job: MavRenderJob, _ input: MTLTexture, _ output: MTLTexture, ev: Float) throws {
        guard ev.isFinite, exp2(ev).isFinite else { throw MavError.render("Exposure gain exceeds the floating-point range.") }
        var value = ev
        try job.run("mav_exposure", [input], output: output) {
            $0.setBytes(&value, length: MemoryLayout<Float>.size, index: 0)
        }
    }

}
