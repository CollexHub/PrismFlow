//
//  PFExposurePass.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/26.
//

import Foundation
import Metal

enum PFExposurePass {

    static func encode(_ job: PFRenderJob, _ input: MTLTexture, _ output: MTLTexture, ev: Float) throws {
        guard ev.isFinite, exp2(ev).isFinite else { throw PFError.render("Exposure gain exceeds the floating-point range.") }
        var value = ev
        try job.run("pf_exposure", [input], output: output) {
            $0.setBytes(&value, length: MemoryLayout<Float>.size, index: 0)
        }
    }

}
