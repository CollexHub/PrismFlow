//
//  PFRenderOptions.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import CoreGraphics
import ImageIO

/// The source size follows orientation and cropping. An explicit pixel size resamples to the given dimensions.
public enum PFRenderSize: Equatable, Sendable {
    case source
    case pixel(width: Int, height: Int)
}

public enum PFOutputColorSpace: Sendable {
    case sRGB
}

public struct PFRenderOptions: Sendable {

    public var outputID: String?
    public var namedInputs: [String: PFImageFrame] = [:]
    public var reuseEnabled = true
    public var size: PFRenderSize

    public var colorSpace: PFOutputColorSpace

    /// Flips the final image horizontally, including layers. The preview driver controls view mirroring separately.
    public var mirrored: Bool

    public init(
        size: PFRenderSize = .source,
        colorSpace: PFOutputColorSpace = .sRGB,
        mirrored: Bool = false
    ) {
        self.size = size
        self.colorSpace = colorSpace
        self.mirrored = mirrored
    }

    func dimensions(
        input: (Int, Int),
        orientation: CGImagePropertyOrientation,
        crop: CGRect
    ) throws -> (Int, Int) {
        guard input.0 > 0, input.1 > 0,
              crop.origin.x >= 0, crop.origin.y >= 0,
              crop.size.width > 0, crop.size.height > 0,
              crop.maxX <= 1, crop.maxY <= 1 else {
            throw PFError.render("Empty input or crop outside the upright image.")
        }

        switch size {
        case .source:
            let swapped = (5...8).contains(orientation.rawValue)
            let w = CGFloat(swapped ? input.1 : input.0) * crop.size.width
            let h = CGFloat(swapped ? input.0 : input.1) * crop.size.height
            guard let width = Int(exactly: w.rounded()),
                  let height = Int(exactly: h.rounded()) else {
                throw PFError.render("Cropped dimensions are out of range.")
            }
            return (max(1, width), max(1, height))

        case .pixel(let width, let height):
            guard width > 0, height > 0 else {
                throw PFError.render("Output dimensions must be positive.")
            }
            return (width, height)
        }
    }

}

/// Keys are delivery IDs. Each `outputID` selects a recipe port. Omitting it applies the primary-result rules.
public struct PFOutputRequest: Sendable {
    public enum Format: Sendable { case image, texture, videoFrame, analysis }

    public var outputID: String?
    public var format: Format
    public var size: PFRenderSize
    public var mirrored: Bool
    public var processAtSourceSize: Bool
    public var crop: CGRect

    public init(_ format: Format, outputID: String? = nil, size: PFRenderSize = .source,
                mirrored: Bool = false, processAtSourceSize: Bool = false,
                crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) {
        self.format = format
        self.outputID = outputID
        self.size = size
        self.mirrored = mirrored
        self.processAtSourceSize = processAtSourceSize
        self.crop = crop
    }
}

public struct PFRenderPlanInfo: Sendable {
    let compilation: PFRecipeCompiler.Compilation
    public var snapshot: String { compilation.snapshot }
    public let inputNames: Set<String>
    public let textureSlots: Int
    public let bufferSlots: Int
    public let passCount: Int
    public let readbackCount: Int
    public let workingBytes: Int
    public let inputBytes: Int
    public let historyBytes: Int
    /// Temporary memory bound for extra video copies and history initialization.
    public let auxiliaryBytes: Int
    public var operationCounts: [String: Int] { compilation.operationCounts }
    public var computeCount: Int {
        compilation.plan.passes.reduce(0) { count, pass in
            if case .compute = pass.kind { return count + 1 }
            return count
        }
    }
    public let estimatedBytes: Int
    public let cacheHit: Bool
}
