//
//  MavCVPixelBufferAdapter.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import Metal
import CoreVideo

/// Maps a CVPixelBuffer to Metal textures.
/// Returns the processed CVPixelBuffer.
final class MavCVPixelBufferAdapter {

    private let cache: CVMetalTextureCache

    // Access only on the renderer's serial encoding queue. Output is always BGRA8.
    private var outputPools: [(width: Int, height: Int, pool: CVPixelBufferPool)] = []
    private let poolLock = NSLock()
    private let maxSizes = 4
    private let maxFrames = 8

    func flushIdle() {
        poolLock.withLock {
            for entry in outputPools { CVPixelBufferPoolFlush(entry.pool, .excessBuffers) }
        }
        CVMetalTextureCacheFlush(cache, 0)
    }

    init(device: MTLDevice) throws {
        var value: CVMetalTextureCache?

        guard CVMetalTextureCacheCreate(nil, nil, device, nil, &value) == kCVReturnSuccess,
              let value else {
            throw MavError.render("Failed to create the Core Video texture cache.")
        }

        self.cache = value
    }

    private func makeTextureMapping(
        for buffer: CVPixelBuffer,
        planeIndex index: Int,
        pixelFormat format: MTLPixelFormat,
        usage: MTLTextureUsage
    ) throws -> (MTLTexture, CVMetalTexture) {
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, index) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, index) : CVPixelBufferGetHeight(buffer)
        let attributes = [
            kCVMetalTextureUsage: NSNumber(value: usage.rawValue)
        ] as CFDictionary

        var ref: CVMetalTexture?

        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            cache,
            buffer,
            attributes,
            format,
            width,
            height,
            index,
            &ref
        )
        guard status == kCVReturnSuccess, let ref,
              let texture = CVMetalTextureGetTexture(ref) else {
            throw MavError.render("Core Video plane mapping failed with status \(status).")
        }

        return (texture, ref)
    }

    func mapInputTextures(
        from buffer: CVPixelBuffer,
        fallbackColor: MavFrameColor?
    ) throws -> (
        planes: [MTLTexture],
        refs: [CVMetalTexture],
        color: MavFrameColor
    ) {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let video = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        guard format == kCVPixelFormatType_32BGRA ||
                ((format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                  format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                 && CVPixelBufferGetPlaneCount(buffer) == 2 ) else {
            throw MavError.unsupportedInput("Only BGRA8 and bi-planar NV12 are supported.")
        }

        func resolveColorAttachment<MavAttachmentValue>(
            _ key: CFString,
            supportedValues: [(CFString, MavAttachmentValue)],
            fallback: MavAttachmentValue?
        ) throws -> MavAttachmentValue {
            if let raw = CVBufferCopyAttachment(buffer, key, nil) {
                guard let value = supportedValues.first(where: { CFEqual($0.0, raw) })?.1 else {
                    throw MavError.unsupportedInput("Unsupported color attachment '\(key)' with value '\(raw)'.")
                }
                return value
            }

            guard let fallback else {
                throw MavError.unsupportedInput("Missing color attachment '\(key)'.")
            }
            return fallback
        }

        _ = try resolveColorAttachment(
            kCVImageBufferColorPrimariesKey,
            supportedValues: [(kCVImageBufferColorPrimaries_ITU_R_709_2, true)],
            fallback: fallbackColor.map { _ in true }
        )

        let transfer = try resolveColorAttachment(
            kCVImageBufferTransferFunctionKey,
            supportedValues: [
                (kCVImageBufferTransferFunction_sRGB, .sRGB),
                (kCVImageBufferTransferFunction_Linear, .linear),
                (kCVImageBufferTransferFunction_ITU_R_709_2, .bt709)
            ],
            fallback: fallbackColor?.transfer
        )

        let alpha = format == kCVPixelFormatType_32BGRA ?
        try resolveColorAttachment(
            kCVImageBufferAlphaChannelModeKey,
            supportedValues: [
                (kCVImageBufferAlphaChannelMode_StraightAlpha, .straight),
                (kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .premultiplied)
            ],
            fallback: fallbackColor?.alpha
        ) : .opaque

        let matrix = format == kCVPixelFormatType_32BGRA ?
            .bt709 :
        try resolveColorAttachment(
            kCVImageBufferYCbCrMatrixKey,
            supportedValues: [
                (kCVImageBufferYCbCrMatrix_ITU_R_601_4, .bt601),
                (kCVImageBufferYCbCrMatrix_ITU_R_709_2, .bt709)
            ],
            fallback: fallbackColor?.matrix
        )

        let fields = CVBufferCopyAttachment(buffer, kCVImageBufferFieldCountKey, nil) as? NSNumber

        guard fields == nil || fields?.intValue == 1 else {
            throw MavError.unsupportedInput("Only progressive frames are supported.")
        }

        let site: MavFrameColor.MavChromaSite = format == kCVPixelFormatType_32BGRA ?
            .center :
        try resolveColorAttachment(
            kCVImageBufferChromaLocationTopFieldKey,
            supportedValues: [
                (kCVImageBufferChromaLocation_Center, .center),
                (kCVImageBufferChromaLocation_Left, .left),
                (kCVImageBufferChromaLocation_TopLeft, .topLeft),
                (kCVImageBufferChromaLocation_Top, .top),
                (kCVImageBufferChromaLocation_BottomLeft, .bottomLeft),
                (kCVImageBufferChromaLocation_Bottom, .bottom)
            ],
            fallback: fallbackColor?.chromaSite ?? .center
        )

        let formats: [MTLPixelFormat] = format == kCVPixelFormatType_32BGRA ? [.bgra8Unorm] : [.r8Unorm, .rg8Unorm]

        let planes = try formats.enumerated().map { index, pixelFormat in
            try makeTextureMapping(for: buffer, planeIndex: index, pixelFormat: pixelFormat, usage: .shaderRead)
        }

        return (
            planes.map({ $0.0 }),
            planes.map({ $0.1 }),
            .init(chromaSite: site, transfer: transfer, alpha: alpha, matrix: matrix, videoRange: video)
        )
    }

    private func outputPool(width: Int, height: Int) throws -> CVPixelBufferPool {
        if let i = outputPools.firstIndex(where: { $0.width == width && $0.height == height }) {
            let hit = outputPools.remove(at: i)
            outputPools.append(hit)
            return hit.pool
        }

        let attrs = [
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as CFDictionary

        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attrs, &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw MavError.render("Failed to create the BGRA output buffer pool (status \(status)).")
        }
        if outputPools.count == maxSizes {
            CVPixelBufferPoolFlush(outputPools.removeFirst().pool, .excessBuffers)
        }
        outputPools.append((width, height, pool))
        return pool
    }

    func makeOutputPixelBuffer(width: Int, height: Int) throws -> (
        buffer: CVPixelBuffer,
        texture: MTLTexture,
        ref: CVMetalTexture
    ) {
        let pool = try poolLock.withLock { try outputPool(width: width, height: height) }
        var buffer: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: maxFrames] as CFDictionary
        let status = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &buffer)
        if status == kCVReturnWouldExceedAllocationThreshold {
            throw MavError.render("Video output pool is full. At most \(maxFrames) frames can be retained per size.")
        }
        guard status == kCVReturnSuccess, let buffer else {
            throw MavError.render("Failed to create a BGRA output buffer (status \(status)).")
        }

        // A consumer may attach metadata to the previous frame. Retain only this frame's output metadata on each delivery.
        CVBufferRemoveAllAttachments(buffer)
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_sRGB,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferAlphaChannelModeKey,
            kCVImageBufferAlphaChannelMode_PremultipliedAlpha,
            .shouldPropagate
        )

        let (texture, ref) = try makeTextureMapping(
            for: buffer,
            planeIndex: 0,
            pixelFormat: .bgra8Unorm,
            usage: [.shaderRead, .shaderWrite]
        )

        return (buffer, texture, ref)
    }

}
