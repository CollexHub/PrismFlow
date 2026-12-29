import CoreGraphics
import Foundation
import ImageIO
import PrismFlow

/// Uses only public SDK APIs. Configure both renderers when preview and export use separate instances.
enum RecipeWorkflow {
    static let linear = MavRenderRecipe(effects: [.exposure(ev: 0.25)])

    static func configure(_ renderer: MavRenderer, cube: String?) throws {
        try renderer.register(MavColorAdjustmentPass.self)
        try renderer.registerOperation(HighlightMask.self)
        if let cube { try renderer.setLUT(id: "film", cube: cube) }
    }

    static func branch(useFilm: Bool) throws -> MavRenderRecipe {
        try MavRenderRecipe { source in
            let enhanced = source.llie().blc()
            let merged = enhanced.hlc().blend(enhanced.gaussianBlur(radius: 10), opacity: 0.3)
            return useFilm ? merged.lut(id: "film", intensity: 0.8) : merged
        }
    }

    static func dualCamera() throws -> MavRenderRecipe {
        try MavRenderRecipe.build { builder in
            let back = builder.input("back").llie().hlc()
            let front = builder.input("front").exposure(ev: 0.2)
            let overlay = back.composite(front, rect: CGRect(x: 0.65, y: 0.05, width: 0.3, height: 0.3))
            builder.output(overlay, id: "recording")
            builder.output(overlay, id: "preview")
            builder.output(back, id: "snapshot")
        }
    }

    @MainActor
    static func startPreview(_ view: MavPreviewView, writer: any MavVideoFrameWriter) async throws -> MavRenderSession {
        let session = try view.renderer.makeSession(recipe: dualCamera(), primaryInput: "back",
            synchronization: .init(tolerance: 0.022, maximumAge: 0.08, maximumWait: 0.03, missing: .useLatest))
        session.onEvent = { event in print(event) }
        try session.bindPreview("preview", to: view, size: .pixel(width: 1920, height: 1080))
        try session.bindVideo("recording", to: writer, size: .source)
        try await session.prepare()
        try session.start()
        return session
    }

    /// Call from each camera callback. The host decides whether to drop a rejected recording frame or stop recording.
    static func receive(_ frame: MavImageFrame, camera: String, session: MavRenderSession) {
        switch session.submit(frame, to: camera) {
        case .accepted(let id, let skipped):
            if !skipped.isEmpty { print(id, "Skipped", skipped) }
        case .rejected(let reason), .dropped(let reason): print(camera, reason)
        @unknown default: print(camera, "Unknown submission status")
        }
    }

    /// Call on shutter press while capture continues feeding frames. Preview can continue after recording stops.
    static func snapshotAndStopRecording(_ session: MavRenderSession) async throws -> CGImage {
        let image = try await session.capture("snapshot")
        try await session.finishOutput("recording")
        return image
    }

    /// Offline rear-camera export has no front-camera dependency.
    static func rearPhoto(_ frame: MavImageFrame, renderer: MavRenderer) async throws -> CGImage {
        var options = MavRenderOptions()
        options.namedInputs = ["back": frame]
        options.outputID = "snapshot"
        return try await renderer.renderImage(frame, recipe: dualCamera(), options: options)
    }

    /// Encode original and processed images separately. Processed branches share a linear working canvas.
    static func compare(_ frame: MavImageFrame, renderer: MavRenderer, useFilm: Bool) async throws -> MavFrameResult {
        let recipe = try MavRenderRecipe.build { builder in
            let base = builder.source.llie().blc()
            builder.output(builder.source, id: "before")
            let merged = base.hlc().blend(base.gaussianBlur(radius: 10), opacity: 0.3)
            builder.output(useFilm ? merged.lut(id: "film", intensity: 0.8) : merged, id: "after")
        }
        return try await renderer.render(frame, recipe: recipe, outputs: [
            "original": .init(.image, outputID: "before"), "processed": .init(.image, outputID: "after")
        ])
    }
}

extension RecipeWorkflow {
    /// Only for upright images with HLC alone and no geometry changes. BLC and DCP require full-frame statistics.
    static func tiledHLC(_ image: CGImage, renderer: MavRenderer, uniform: MavHLCUniform = .init(),
                         tileSize: Int = 1536) async throws -> CGImage {
        let width = image.width
        let height = image.height
        let shortSide = min(width, height)
        let radius = Double(uniform.radius) * Double(shortSide) / 1080
        guard radius.isFinite, radius > 0, radius <= Double(max(width, height)), tileSize > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw MavError.render("Invalid HLC tile size, radius, or destination canvas.")
        }
        let border = ceil(max(1, radius)) + 1
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.interpolationQuality = .none
        canvas.setBlendMode(.copy)
        for y in stride(from: 0, to: height, by: tileSize) {
            for x in stride(from: 0, to: width, by: tileSize) {
                try Task.checkCancellation()
                let core = CGRect(x: x, y: y, width: min(tileSize, width - x), height: min(tileSize, height - y))
                let region = core.insetBy(dx: -border, dy: -border).intersection(bounds)
                guard let tile = image.cropping(to: region) else { throw MavError.render("Failed to read the tile.") }
                var adjusted = uniform
                adjusted.radius *= Float(shortSide) / Float(min(tile.width, tile.height))
                let processed = try await renderer.renderImage(.init(cgImage: tile), recipe: .init(effects: [.hlc(adjusted)]))
                let local = core.offsetBy(dx: -region.minX, dy: -region.minY)
                guard let trimmed = processed.cropping(to: local) else { throw MavError.render("Failed to trim the tile edges.") }
                let dst = CGRect(x: core.minX, y: bounds.height - core.maxY, width: core.width, height: core.height)
                canvas.draw(trimmed, in: dst)
            }
        }
        guard let result = canvas.makeImage() else { throw MavError.render("Failed to composite the tiles.") }
        return result
    }
}
