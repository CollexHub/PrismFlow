//
//  MavCubeLUTLoader.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/24.
//

import Foundation
import Metal

/// Parses .cube lookup tables.
enum MavCubeLUTLoader {

    static func parse(_ text: String) throws -> (Int, SIMD3<Float>, SIMD3<Float>, [SIMD4<Float16>]) {
        var size: Int?
        var lower: SIMD3<Float>?
        var upper: SIMD3<Float>?
        var entries: [SIMD4<Float16>] = [SIMD4<Float16>]()
        var input = text[...]
        var lineNumber = 0

        if input.first == "\u{FEFF}" {
            input = input.dropFirst()
        }

        while !input.isEmpty {
            lineNumber += 1

            let end = input.firstIndex(where: \.isNewline) ?? input.endIndex
            let fields = input[..<end].prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace)
            input = input[end...].dropFirst()

            guard let first = fields.first else {
                continue
            }

            let error = MavError.render("Invalid .cube data on line \(lineNumber).")

            func triple(_ words: ArraySlice<Substring>) throws -> SIMD3<Float> {
                let values = words.compactMap { Float($0) }

                guard words.count == 3, values.count == 3, values.allSatisfy(\.isFinite) else {
                    throw error
                }

                return SIMD3(values[0], values[1], values[2])
            }

            switch first {
            case "TITLE":
                guard fields.count >= 2, entries.isEmpty else {
                    throw error
                }
            case "LUT_3D_SIZE":
                guard size == nil, fields.count == 2, let n = Int(fields[1]), (2...256).contains(n) else {
                    throw error
                }
                size = n
            case "DOMAIN_MIN":
                guard entries.isEmpty, lower == nil else {
                    throw error
                }
                lower = try triple(fields.dropFirst())
            case "DOMAIN_MAX":
                guard entries.isEmpty, upper == nil else {
                    throw error
                }
                upper = try triple(fields.dropFirst())
            default:
                guard let n = size, entries.count < n * n * n else {
                    throw error
                }
                let v = try triple(fields[...])
                guard abs(v.x) <= 65504, abs(v.y) <= 65504, abs(v.z) <= 65504 else {
                    throw error
                }
                entries.append(SIMD4(Float16(v.x), Float16(v.y), Float16(v.z), 1))
            }
        }

        let lo = lower ?? .zero
        let hi = upper ?? SIMD3(repeating: 1)

        guard let n = size, entries.count == n * n * n, (0..<3).allSatisfy({ lo[$0] < hi[$0] }) else {
            throw MavError.render("Invalid .cube entry count or input domain.")
        }

        return (n, lo, hi, entries)
    }

    static func load(_ text: String, device: MTLDevice) throws -> MavRenderResourceStore.MavLUT {
        let (n, lo, hi, entries) = try parse(text)
        let descroptor = MTLTextureDescriptor()
        descroptor.textureType = .type3D
        descroptor.pixelFormat = .rgba16Float
        descroptor.width = n
        descroptor.height = n
        descroptor.depth = n

        let texture = try entries.withUnsafeBytes {
            try MavCGImageAdapter.uploadTexture(
                fromBytes: $0.baseAddress!,
                bytesPerRow: n * 8,
                descriptor: descroptor,
                device: device
            )
        }

        MavLog.debug(Self.self, "Loaded a \(n) × \(n) × \(n) .cube LUT texture.")
        return .init(texture: texture, domainMin: lo, domainMax: hi)
    }

}
