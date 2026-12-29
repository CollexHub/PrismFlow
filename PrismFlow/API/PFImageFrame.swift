//
//  PFImageFrame.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import Metal

/// Uses sRGB/BT.709 primaries. The transfer function describes encoding. Matrix and chroma siting apply to NV12.
/// Native textures use non-sRGB hardware formats so the shader applies the transfer function exactly once.
public struct PFFrameColor: Codable, Hashable, Sendable {

    public enum PFTransfer: UInt32, Codable, Sendable {
        case sRGB
        case linear
        case bt709
    }

    public enum PFAlpha: UInt32, Codable, Sendable {
        case premultiplied
        case straight
        case opaque
    }

    public enum PFMatrix: UInt32, Codable, Sendable {
        case bt601
        case bt709
    }

    public enum PFChromaSite: UInt32, Codable, Sendable {
        case center
        case left
        case topLeft
        case top
        case bottomLeft
        case bottom
    }

    public let chromaSite: PFChromaSite

    public let transfer: PFTransfer

    public let alpha: PFAlpha

    public let matrix: PFMatrix

    public let videoRange: Bool

    public init(
        chromaSite: PFChromaSite = .center,
        transfer: PFTransfer = .sRGB,
        alpha: PFAlpha = .premultiplied,
        matrix: PFMatrix = .bt709,
        videoRange: Bool = false
    ) {
        self.chromaSite = chromaSite
        self.transfer = transfer
        self.alpha = alpha
        self.matrix = matrix
        self.videoRange = videoRange
    }

    public static let sRGB = Self()

}

/// The frame retains its resources. Keep the pixels read-only from submission through GPU completion.
public struct PFImageFrame: @unchecked Sendable {

    enum PFStorage {
        case image(CGImage)
        case texture(MTLTexture, PFFrameColor)
        case pixelBuffer(CVPixelBuffer, PFFrameColor?)
    }

    let storage: PFStorage

    public let orientation: CGImagePropertyOrientation

    public let timestamp: CMTime?

    public let duration: CMTime?

    /// Video frames on the same stream can share BLC history. Without history or a valid timestamp, each frame meters independently.
    public var blcHistory: PFBLCHistory?

    private init(
        _ storage: PFStorage,
        _ orientation: CGImagePropertyOrientation,
        _ timestamp: CMTime?,
        _ duration: CMTime?
    ) {
        self.storage = storage
        self.orientation = orientation
        self.timestamp = timestamp
        self.duration = duration
    }

    public init(
        cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        timestamp: CMTime? = nil,
        duration: CMTime? = nil
    ) {
        self.init(.image(cgImage), orientation, timestamp, duration)
    }

    public init(
        texture: MTLTexture,
        color: PFFrameColor,
        orientation: CGImagePropertyOrientation = .up,
        timestamp: CMTime? = nil,
        duration: CMTime? = nil
    ) {
        self.init(.texture(texture, color), orientation, timestamp, duration)
    }


    public init(
        pixelBuffer: CVPixelBuffer,
        fallback: PFFrameColor? = nil,
        orientation: CGImagePropertyOrientation = .up,
        timestamp: CMTime? = nil,
        duration: CMTime? = nil
    ) {
        self.init(.pixelBuffer(pixelBuffer, fallback), orientation, timestamp, duration)
    }

    var dimensions: (Int, Int) {
        switch storage {
        case .image(let image):
            return (image.width, image.height)
        case .texture(let texture, _):
            return (texture.width, texture.height)
        case .pixelBuffer(let buffer, _):
            return (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        }
    }

}

/// A BGRA8 frame for the encoder with rotation and mirroring applied to the pixels.
public struct PFRenderedVideoFrame: @unchecked Sendable {

    public let pixelBuffer: CVPixelBuffer

    // Keep the plan output and its backing mapping alive until consumers release the last video frame.
    private let mapping: CVMetalTexture?

    init(pixelBuffer: CVPixelBuffer, timestamp: CMTime?, duration: CMTime?, mapping: CVMetalTexture? = nil) {
        self.pixelBuffer = pixelBuffer
        self.timestamp = timestamp
        self.duration = duration
        self.mapping = mapping
    }

    public let timestamp: CMTime?

    public let duration: CMTime?

}

public enum PFFrameOutput: @unchecked Sendable {
    case image(CGImage)
    case texture(MTLTexture)
    case videoFrame(PFRenderedVideoFrame)
    case buffer(MTLBuffer)
}

/// Times for one plan execution in seconds. GPU time is nil if Metal cannot report it.
public struct PFFrameTimings: Sendable {
    public let preparation: TimeInterval
    public let queueWait: TimeInterval
    public let encoding: TimeInterval
    public let gpu: TimeInterval?
    public let delivery: TimeInterval
}

public struct PFFrameResult: @unchecked Sendable {
    public let frameID: UInt64
    public let timestamp: CMTime?
    public let duration: CMTime?
    public let outputs: [String: Result<PFFrameOutput, Error>]
    public let plan: PFRenderPlanInfo
    public let timings: PFFrameTimings
    public let elapsedSeconds: Double

    public func output(_ id: String) throws -> PFFrameOutput {
        guard let result = outputs[id] else { throw PFError.recipe(.outputNotFound, "Missing output in frame result.", port: id) }
        return try result.get()
    }
}
