//
//  MavImageFrame.swift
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
public struct MavFrameColor: Codable, Hashable, Sendable {

    public enum MavTransfer: UInt32, Codable, Sendable {
        case sRGB
        case linear
        case bt709
    }

    public enum MavAlpha: UInt32, Codable, Sendable {
        case premultiplied
        case straight
        case opaque
    }

    public enum MavMatrix: UInt32, Codable, Sendable {
        case bt601
        case bt709
    }

    public enum MavChromaSite: UInt32, Codable, Sendable {
        case center
        case left
        case topLeft
        case top
        case bottomLeft
        case bottom
    }

    public let chromaSite: MavChromaSite

    public let transfer: MavTransfer

    public let alpha: MavAlpha

    public let matrix: MavMatrix

    public let videoRange: Bool

    public init(
        chromaSite: MavChromaSite = .center,
        transfer: MavTransfer = .sRGB,
        alpha: MavAlpha = .premultiplied,
        matrix: MavMatrix = .bt709,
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
public struct MavImageFrame: @unchecked Sendable {

    enum MavStorage {
        case image(CGImage)
        case texture(MTLTexture, MavFrameColor)
        case pixelBuffer(CVPixelBuffer, MavFrameColor?)
    }

    let storage: MavStorage

    public let orientation: CGImagePropertyOrientation

    public let timestamp: CMTime?

    public let duration: CMTime?

    /// Video frames on the same stream can share BLC history. Without history or a valid timestamp, each frame meters independently.
    public var blcHistory: MavBLCHistory?

    private init(
        _ storage: MavStorage,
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
        color: MavFrameColor,
        orientation: CGImagePropertyOrientation = .up,
        timestamp: CMTime? = nil,
        duration: CMTime? = nil
    ) {
        self.init(.texture(texture, color), orientation, timestamp, duration)
    }


    public init(
        pixelBuffer: CVPixelBuffer,
        fallback: MavFrameColor? = nil,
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
public struct MavRenderedVideoFrame: @unchecked Sendable {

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

public enum MavFrameOutput: @unchecked Sendable {
    case image(CGImage)
    case texture(MTLTexture)
    case videoFrame(MavRenderedVideoFrame)
    case buffer(MTLBuffer)
}

/// Times for one plan execution in seconds. GPU time is nil if Metal cannot report it.
public struct MavFrameTimings: Sendable {
    public let preparation: TimeInterval
    public let queueWait: TimeInterval
    public let encoding: TimeInterval
    public let gpu: TimeInterval?
    public let delivery: TimeInterval
}

public struct MavFrameResult: @unchecked Sendable {
    public let frameID: UInt64
    public let timestamp: CMTime?
    public let duration: CMTime?
    public let outputs: [String: Result<MavFrameOutput, Error>]
    public let plan: MavRenderPlanInfo
    public let timings: MavFrameTimings
    public let elapsedSeconds: Double

    public func output(_ id: String) throws -> MavFrameOutput {
        guard let result = outputs[id] else { throw MavError.recipe(.outputNotFound, "Missing output in frame result.", port: id) }
        return try result.get()
    }
}
