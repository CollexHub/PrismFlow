//
//  MavResourceDescriptor.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Metal

/// A logical resource specification. Compilation stores only values and creates no Metal resources.
public enum MavResourceDescriptor: Hashable, Sendable {
    case texture(MavTextureDescriptor)
    case buffer(MavBufferDescriptor)

    /// Estimated bytes for one resource. The planner counts physical slots for the peak to avoid counting reused storage twice.
    public var estimatedBytes: Int {
        switch self {
        case .texture(let texture):
            return texture.estimatedBytes
        case .buffer(let buffer):
            return buffer.alignedLength
        }
    }

    /// Types that connect directly to recipe ports. Raw video planes and algorithm internals have no separate ports.
    public var valueType: MavRecipeValueType? {
        switch self {
        case .texture(let texture):
            switch texture.content {
            case .image: return .image
            case .mask: return .mask
            case .luminance: return .luminance
            case .lumaPlane, .chromaPlane, .data: return nil
            }
        case .buffer:
            return .buffer
        }
    }
}

// MARK: - 2D textures

/// A single-layer, single-sample 2D texture without mipmaps. Dimensions are actual pixels at this stage.
public struct MavTextureDescriptor: Hashable, Sendable {

    /// The format specifies bytes per pixel. Content defines channel semantics.
    public enum Content: Hashable, Sendable {
        /// Uses sRGB/BT.709 primaries from MavFrameColor with an explicit transfer function and alpha mode.
        case image(transfer: MavFrameColor.MavTransfer, alpha: MavFrameColor.MavAlpha)
        /// Compositing reads coverage from red for compatibility with existing RGBA16Float masks.
        case mask
        /// Luminance computed from linear RGB.
        case luminance
        /// NV12 Y′ and CbCr planes. The input frame supplies range, matrix and chroma siting.
        case lumaPlane
        case chromaPlane
        /// Internal values such as BLC guides, DCP statistics and filter coefficients.
        case data

        fileprivate func supports(_ format: MTLPixelFormat) -> Bool {
            switch self {
            case .image:
                return [.rgba16Float, .rgba32Float, .bgra8Unorm, .rgba8Unorm].contains(format)
            case .mask:
                return format == .r8Unorm || format == .rgba16Float
            case .luminance:
                return format == .r16Float || format == .r32Float
            case .lumaPlane:
                return format == .r8Unorm
            case .chromaPlane:
                return format == .rg8Unorm
            case .data:
                return true
            }
        }
    }

    public let width: Int
    public let height: Int
    public let pixelFormat: MTLPixelFormat
    public let storageMode: MTLStorageMode
    public let content: Content

    // MTLTextureUsage does not conform to Hashable. Store its raw bits so the specification can serve as a cache key.
    private let usageBits: MTLTextureUsage.RawValue
    public var usage: MTLTextureUsage { MTLTextureUsage(rawValue: usageBits) }

    /// Tightly packed bytes, excluding device overhead and row alignment for upload or readback.
    public let estimatedBytes: Int

    /// Defaults to the linear, premultiplied working canvas format.
    /// Checks device-independent constraints. The runtime checks texture limits and shared storage support.
    public init(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat = .rgba16Float,
        usage: MTLTextureUsage = [.shaderRead, .shaderWrite],
        storageMode: MTLStorageMode = .private,
        content: Content = .image(transfer: .linear, alpha: .premultiplied)
    ) throws {
        guard width > 0, height > 0 else {
            throw MavError.recipe(.invalidParameters, "Texture dimensions must be positive. Received \(width) × \(height).")
        }
        let allowedUsage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
        guard !usage.isEmpty, usage.isSubset(of: allowedUsage) else {
            throw MavError.recipe(.invalidParameters, "Invalid texture usage (\(usage.rawValue)).")
        }
        guard storageMode == .private || storageMode == .shared else {
            throw MavError.recipe(.invalidParameters, "Unsupported texture storage mode (\(storageMode.rawValue)).")
        }

        let bytesPerPixel = try Self.bytesPerPixel(for: pixelFormat)
        guard content.supports(pixelFormat) else {
            throw MavError.recipe(.typeMismatch, "Texture content \(content) is incompatible with pixel format \(pixelFormat.rawValue).")
        }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        let (bytes, byteOverflow) = pixels.multipliedReportingOverflow(by: bytesPerPixel)
        guard !pixelOverflow, !byteOverflow else {
            throw MavError.recipe(.invalidParameters, "Texture byte count overflow for \(width) × \(height) × \(bytesPerPixel).")
        }

        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.usageBits = usage.rawValue
        self.storageMode = storageMode
        self.content = content
        self.estimatedBytes = bytes
    }

    /// Handles formats used by working textures and NV12 planes. Unknown formats must never count as zero bytes.
    private static func bytesPerPixel(for format: MTLPixelFormat) throws -> Int {
        switch format {
        case .r8Unorm:
            return 1
        case .rg8Unorm, .r16Float:
            return 2
        case .rgba8Unorm, .bgra8Unorm, .rg16Float, .r32Float:
            return 4
        case .rgba16Float:
            return 8
        case .rgba32Float:
            return 16
        default:
            throw MavError.recipe(.typeMismatch, "Unsupported 2D texture pixel format (\(format.rawValue)).")
        }
    }
}

// MARK: - Buffers

/// Logical buffer length and alignment. Statistics and history can share a specification.
/// The execution plan tracks lifetimes separately.
public struct MavBufferDescriptor: Hashable, Sendable {
    /// Bytes available to the shader, excluding trailing padding.
    public let length: Int
    /// The byte alignment of the starting offset, expressed as a power of two.
    public let alignment: Int
    public let storageMode: MTLStorageMode
    /// Slot stride rounded up to the required alignment for consecutive allocations of this type.
    public let alignedLength: Int

    public init(
        length: Int,
        alignment: Int = 1,
        storageMode: MTLStorageMode = .private
    ) throws {
        guard length > 0 else {
            throw MavError.recipe(.invalidParameters, "Buffer length must be positive. Received \(length).")
        }
        guard alignment > 0, alignment.nonzeroBitCount == 1 else {
            throw MavError.recipe(.invalidParameters, "Buffer alignment must be a power of two. Received \(alignment).")
        }
        guard storageMode == .private || storageMode == .shared else {
            throw MavError.recipe(.invalidParameters, "Unsupported buffer storage mode (\(storageMode.rawValue)).")
        }

        let mask = alignment - 1
        let (padded, overflow) = length.addingReportingOverflow(mask)
        guard !overflow else {
            throw MavError.recipe(.invalidParameters, "Aligned buffer length overflow for length \(length) and alignment \(alignment).")
        }

        self.length = length
        self.alignment = alignment
        self.storageMode = storageMode
        self.alignedLength = padded & ~mask
    }
}
