//
//  MavCGImageAdapter.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import CoreGraphics
import Metal

/// Texture upload and readback.
enum MavCGImageAdapter {

    static func uploadTexture(
        fromBytes bytes: UnsafeRawPointer,
        bytesPerRow rowBytes: Int,
        descriptor: MTLTextureDescriptor,
        device: MTLDevice
    ) throws -> MTLTexture {
        descriptor.usage = .shaderRead

        let shared = device.supportsFamily(.apple1)
        let width = descriptor.width
        let height = descriptor.height
        let depth = descriptor.depth

        descriptor.storageMode = shared ? .shared : .private

        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw MavError.render("Failed to allocate the upload texture.")
        }

        let region = MTLRegionMake3D(0, 0, 0, width, height, depth)

        if shared && descriptor.textureType == .type2D && width >= 32767 {
            for y in 0..<height {
                texture.replace(
                    region: MTLRegionMake2D(0, y, width, 1),
                    mipmapLevel: 0,
                    withBytes: bytes.advanced(by: y * rowBytes),
                    bytesPerRow: 0
                )
            }
        } else if shared {
            texture.replace(
                region: region,
                mipmapLevel: 0,
                slice: 0,
                withBytes: bytes,
                bytesPerRow: height == 1 ? 0 : rowBytes,
                bytesPerImage: depth == 1 ? 0 : rowBytes * height
            )
        } else {
            let stride = (rowBytes + 255) / 256 * 256
            let count = stride * height * depth

            guard count <= device.maxBufferLength,
                  let src = device.makeBuffer(length: count, options: .storageModeShared),
                  let commandBuffer = device.makeCommandQueue()?.makeCommandBuffer(),
                  let blit = commandBuffer.makeBlitCommandEncoder() else {
                throw MavError.render("Failed to stage the upload.")
            }

            for i in 0..<(height * depth) {
                src.contents().advanced(by: i * stride).copyMemory(
                    from: bytes.advanced(by: i * rowBytes),
                    byteCount: rowBytes
                )
            }

            blit.copy(
                from: src,
                sourceOffset: 0,
                sourceBytesPerRow: stride,
                sourceBytesPerImage: depth == 1 ? 0 : stride * height,
                sourceSize: region.size,
                to: texture,
                destinationSlice: 0,
                destinationLevel: 0,
                destinationOrigin: .init()
            )
            blit.endEncoding()

            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()

            guard commandBuffer.status == .completed else {
                throw MavError.render("GPU upload failed.")
            }
        }

        return texture
    }

    private static var bgraInfo: UInt32 {
        CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    }

    static func uploadTexture(
        from image: CGImage, width: Int, height: Int, device: MTLDevice
    ) throws -> MTLTexture {
        let limit = device.supportsFamily(.apple10)
                    ? 32768 : (device.supportsFamily(.apple3)
                               || !device.supportsFamily(.apple1) ? 16384 : 8192)

        guard width > 0, height > 0,
              width <= limit, height <= limit,
              let source = image.colorSpace,
              source.model == .rgb,
              !source.isHDR(),
              image.contentHeadroom <= 1,
              !CFEqual(source, CGColorSpaceCreateDeviceRGB()),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: srgb,
                bitmapInfo: bgraInfo
              ),
              let data = context.data else {
            throw MavError.render("The image must have supported dimensions and color-tagged SDR RGB pixels.")
        }

        context.setBlendMode(.copy)
        if width != image.width || height != image.height {
            context.interpolationQuality = .high
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )

        return try uploadTexture(
            fromBytes: data,
            bytesPerRow: context.bytesPerRow,
            descriptor: descriptor,
            device: device
        )
    }

    static func encodeCGImageReadback(
        from texture: MTLTexture,
        using buffer: MTLCommandBuffer
    ) throws -> () throws -> CGImage {
        let width = texture.width
        let height = texture.height
        let stride = ((width * 4 + 255) / 256) * 256

        guard texture.pixelFormat == .bgra8Unorm,
              texture.device === buffer.device,
              stride * height <= buffer.device.maxBufferLength,
              let staging = buffer.device.makeBuffer(length: stride * height, options: .storageModeShared),
              let blit = buffer.makeBlitCommandEncoder() else {
            throw MavError.render("Cannot prepare BGRA8 readback.")
        }

        blit.copy(
            from: texture,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: .init(),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: staging,
            destinationOffset: 0,
            destinationBytesPerRow: stride,
            destinationBytesPerImage: 0
        )
        blit.endEncoding()

        return { [weak buffer] in
            guard buffer?.status == .completed else {
                throw MavError.render("Wait for GPU completion before reading back pixels.")
            }

            return try makeImage(staging, width: width, height: height, stride: stride)
        }
    }

    /// Call only after command buffer success. Release staging storage when the copy completes.
    static func makeImage(_ staging: MTLBuffer, width: Int, height: Int, stride: Int) throws -> CGImage {
        guard staging.storageMode == .shared, width > 0, height > 0, stride / 4 >= width,
              height <= staging.length / stride else {
            throw MavError.render("Invalid snapshot buffer layout.")
        }
        let bytes = Data(bytes: staging.contents(), count: stride * height)

        guard let provider = CGDataProvider(data: bytes as CFData),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: stride,
                space: srgb,
                bitmapInfo: .init(rawValue: bgraInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            throw MavError.render("Failed to create CGImage.")
        }

        return image
    }
}
