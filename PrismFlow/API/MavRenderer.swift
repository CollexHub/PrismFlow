import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore

/// One renderer can serve multiple frames on the same device. Keep inputs and registered textures read-only until rendering finishes.
/// Working textures use linear sRGB, premultiplied alpha and RGBA16Float. Offscreen outputs use sRGB.
public final class MavRenderer: @unchecked Sendable {
    let pipeline: MavRenderPipeline
    private let modeLock = NSLock()
    private var legacy = false

    /// Select the legacy linear path for migration comparisons. Multi-output APIs always execute a plan.
    public var usesLegacyPipeline: Bool {
        get { modeLock.withLock { legacy } }
        set { modeLock.withLock { legacy = newValue } }
    }

    /// The maximum number of queued, encoding and GPU in-flight offscreen jobs for this renderer.
    public let maxOutstandingOffscreenFrames: Int

    public var device: MTLDevice { pipeline.context.device }

    /// Accepts two concurrent offscreen jobs by default. The working budget limits estimated memory per frame.
    public convenience init(
        device: MTLDevice? = nil,
        shaderBundle: Bundle? = nil,
        workingBudgetBytes: Int = 512 * 1024 * 1024
    ) throws {
        try self.init(
            device: device, shaderBundle: shaderBundle, workingBudgetBytes: workingBudgetBytes,
            maxOutstandingOffscreenFrames: 2
        )
    }

    /// The working budget limits estimated memory per frame. At capacity, offscreen requests immediately throw
    /// `MavError.offscreenCapacityExceeded(limit:)`. Preview uses its own latest-frame slot.
    public init(
        device: MTLDevice? = nil,
        shaderBundle: Bundle? = nil,
        workingBudgetBytes: Int = 512 * 1024 * 1024,
        maxOutstandingOffscreenFrames: Int
    ) throws {
        guard maxOutstandingOffscreenFrames > 0 else {
            throw MavError.render("Offscreen capacity must be positive.")
        }
        self.maxOutstandingOffscreenFrames = maxOutstandingOffscreenFrames
        pipeline = try Self.loggingFailure("Failed to initialize the renderer.") {
            guard workingBudgetBytes > 0 else {
                throw MavError.render("The working memory budget must be positive.")
            }
            let context = try MavMetalContext(device: device, shaderBundle: shaderBundle)
            return try MavRenderPipeline(context: context, budget: workingBudgetBytes)
        }
        MavLog.info(Self.self, "Initialized renderer on \(self.device.name) with a working memory budget of \(workingBudgetBytes) bytes per frame.")
    }

    public func register<MavFilter: MavCustomFilter>(_ type: MavFilter.Type) throws {
        try Self.loggingFailure("Failed to register custom filter.") {
            try pipeline.registry.register(type)
        }
    }

    /// Parses .cube text and registers a 3D LUT for recipes to reference by ID.
    public func setLUT(id: String, cube: String) throws {
        let lut = try Self.loggingFailure("Failed to load .cube LUT.") {
            try MavCubeLUTLoader.load(cube, device: device)
        }
        try setLUT(id: id, texture: lut.texture, domainMin: lut.domainMin, domainMax: lut.domainMax)
    }

    public func setLUT(
        id: String,
        texture: MTLTexture,
        domainMin: SIMD3<Float> = .zero,
        domainMax: SIMD3<Float> = .init(repeating: 1)
    ) throws {
        try Self.loggingFailure("Failed to register LUT texture.") {
            try pipeline.store.setLUT(id: id, texture: texture, domainMin: domainMin, domainMax: domainMax)
        }
    }

    public func setOuterTexture(id: String, texture: MTLTexture) throws {
        try Self.loggingFailure("Failed to register external texture.") {
            try pipeline.store.setOuterTexture(id: id, texture: texture)
        }
    }

    private static func loggingFailure<MavResult>(_ message: String, _ operation: () throws -> MavResult) rethrows -> MavResult {
        do {
            return try operation()
        } catch {
            MavLog.error(Self.self, message, error: error)
            throw error
        }
    }

    public func removeLUT(id: String) {
        pipeline.store.removeLUT(id: id)
    }

    public func removeOuterTexture(id: String) {
        pipeline.store.removeOuterTexture(id: id)
    }

    public func renderImage(
        _ frame: MavImageFrame,
        recipe: MavRenderRecipe,
        size: MavRenderSize = .source,
        colorSpace: MavOutputColorSpace = .sRGB,
        mirrored: Bool = false
    ) async throws -> CGImage {
        let options = MavRenderOptions(size: size, colorSpace: colorSpace, mirrored: mirrored)
        guard case .image(let image) = try await render(frame, recipe, options, .image) else {
            throw MavError.render("Unexpected image output type.")
        }
        return image
    }

    /// Returns an independently owned BGRA8Unorm texture with sRGB-encoded color and premultiplied alpha.
    public func renderTexture(
        _ frame: MavImageFrame,
        recipe: MavRenderRecipe,
        options: MavRenderOptions = .init()
    ) async throws -> MTLTexture {
        guard case .texture(let texture) = try await render(frame, recipe, options, .texture) else {
            throw MavError.render("Unexpected texture output type.")
        }
        return texture
    }

    public func renderPixelBuffer(
        _ frame: MavImageFrame,
        recipe: MavRenderRecipe,
        options: MavRenderOptions = .init()
    ) async throws -> CVPixelBuffer {
        guard case .pixelBuffer(let buffer) = try await render(frame, recipe, options, .pixelBuffer) else {
            throw MavError.render("Unexpected pixel buffer output type.")
        }
        return buffer
    }

    /// Await each frame in input order to preserve encoder order and original timing.
    public func renderVideoFrame(
        _ frame: MavImageFrame,
        recipe: MavRenderRecipe,
        options: MavRenderOptions = .init()
    ) async throws -> MavRenderedVideoFrame {
        let buffer = try await renderPixelBuffer(frame, recipe: recipe, options: options)
        return MavRenderedVideoFrame(pixelBuffer: buffer, timestamp: frame.timestamp, duration: frame.duration)
    }

    private func render(
        _ frame: MavImageFrame,
        _ recipe: MavRenderRecipe,
        _ options: MavRenderOptions,
        _ target: MavRenderTarget
    ) async throws -> MavRenderProduct {
        try Task.checkCancellation()
        guard pipeline.scheduler.reserveOffscreen(limit: maxOutstandingOffscreenFrames) else {
            throw MavError.offscreenCapacityExceeded(limit: maxOutstandingOffscreenFrames)
        }
        defer { pipeline.scheduler.releaseOffscreen() }

        let cancellation = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pipeline.submit(frame, recipe, options, target, cancellation: cancellation, legacy: usesLegacyPipeline) {
                    continuation.resume(with: $0)
                }
            }
        } onCancel: {
            pipeline.scheduler.cancel(cancellation)
        }
    }

    func present(
        _ frame: MavImageFrame,
        recipe: MavRenderRecipe,
        drawable: CAMetalDrawable,
        mirrored: Bool,
        outputsFrame: Bool,
        completion: @escaping @Sendable (Result<MavRenderedVideoFrame?, Error>) -> Void
    ) {
        let target = MavRenderTarget.preview(drawable, mirrored: mirrored, outputsFrame: outputsFrame)
        pipeline.submit(frame, recipe, .init(), target, legacy: usesLegacyPipeline) { result in
            completion(result.flatMap { product in
                guard case .presented(let buffer) = product else {
                    return .failure(MavError.render("Unexpected preview output type."))
                }
                let rendered = buffer.map {
                    MavRenderedVideoFrame(pixelBuffer: $0, timestamp: frame.timestamp, duration: frame.duration)
                }
                return .success(rendered)
            })
        }
    }
}

public extension MavRenderer {
    func registerOperation<T: MavCustomOperation>(_ type: T.Type) throws {
        try pipeline.registry.registerOperation(type)
    }

    func clearCaches() {
        pipeline.planCache.clear()
        pipeline.pool.removeAllIdleTextures()
        pipeline.bufferPool.removeAllIdleBuffers()
        pipeline.video.flushIdle()
    }

    var workload: (active: Int, queued: Int, estimatedBytes: Int, peakBytes: Int) { pipeline.scheduler.usage }

    /// Prepares a plan and validates resources without submitting GPU work.
    func prepare(_ frame: MavImageFrame, namedInputs: [String: MavImageFrame] = [:],
                 recipe: MavRenderRecipe, outputs: [String: MavOutputRequest],
                 reuseEnabled: Bool = true) throws -> MavRenderPlanInfo {
        try pipeline.prepareFrame(id: 0, primary: frame, named: namedInputs, recipe: recipe,
                                  outputs: outputs, reuse: reuseEnabled).info
    }

    /// Requests multiple outputs at once. Each `outputs` entry reports its own CPU image construction failure.
    func render(_ frame: MavImageFrame, namedInputs: [String: MavImageFrame] = [:],
                recipe: MavRenderRecipe, outputs: [String: MavOutputRequest],
                reuseEnabled: Bool = true) async throws -> MavFrameResult {
        try Task.checkCancellation()
        guard pipeline.scheduler.reserveOffscreen(limit: maxOutstandingOffscreenFrames) else {
            throw MavError.offscreenCapacityExceeded(limit: maxOutstandingOffscreenFrames)
        }
        defer { pipeline.scheduler.releaseOffscreen() }
        let submission = try pipeline.prepareFrame(id: pipeline.scheduler.nextFrameID(), primary: frame,
                                                   named: namedInputs, recipe: recipe, outputs: outputs, reuse: reuseEnabled)
        let cancellation = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pipeline.submit(submission, cancellation: cancellation) { continuation.resume(with: $0) }
            }
        } onCancel: {
            pipeline.scheduler.cancel(cancellation)
        }
    }

    func renderImage(_ frame: MavImageFrame, recipe: MavRenderRecipe, options: MavRenderOptions) async throws -> CGImage {
        guard case .image(let image) = try await render(frame, recipe, options, .image) else {
            throw MavError.render("Unexpected image output type.")
        }
        return image
    }
}
