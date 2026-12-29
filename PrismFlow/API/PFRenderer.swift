import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore

/// One renderer can serve multiple frames on the same device. Keep inputs and registered textures read-only until rendering finishes.
/// Working textures use linear sRGB, premultiplied alpha and RGBA16Float. Offscreen outputs use sRGB.
public final class PFRenderer: @unchecked Sendable {
    let pipeline: PFRenderPipeline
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
    /// `PFError.offscreenCapacityExceeded(limit:)`. Preview uses its own latest-frame slot.
    public init(
        device: MTLDevice? = nil,
        shaderBundle: Bundle? = nil,
        workingBudgetBytes: Int = 512 * 1024 * 1024,
        maxOutstandingOffscreenFrames: Int
    ) throws {
        guard maxOutstandingOffscreenFrames > 0 else {
            throw PFError.render("Offscreen capacity must be positive.")
        }
        self.maxOutstandingOffscreenFrames = maxOutstandingOffscreenFrames
        pipeline = try Self.loggingFailure("Failed to initialize the renderer.") {
            guard workingBudgetBytes > 0 else {
                throw PFError.render("The working memory budget must be positive.")
            }
            let context = try PFMetalContext(device: device, shaderBundle: shaderBundle)
            return try PFRenderPipeline(context: context, budget: workingBudgetBytes)
        }
        PFLog.info(Self.self, "Initialized renderer on \(self.device.name) with a working memory budget of \(workingBudgetBytes) bytes per frame.")
    }

    public func register<PFFilter: PFCustomFilter>(_ type: PFFilter.Type) throws {
        try Self.loggingFailure("Failed to register custom filter.") {
            try pipeline.registry.register(type)
        }
    }

    /// Parses .cube text and registers a 3D LUT for recipes to reference by ID.
    public func setLUT(id: String, cube: String) throws {
        let lut = try Self.loggingFailure("Failed to load .cube LUT.") {
            try PFCubeLUTLoader.load(cube, device: device)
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

    private static func loggingFailure<PFResult>(_ message: String, _ operation: () throws -> PFResult) rethrows -> PFResult {
        do {
            return try operation()
        } catch {
            PFLog.error(Self.self, message, error: error)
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
        _ frame: PFImageFrame,
        recipe: PFRenderRecipe,
        size: PFRenderSize = .source,
        colorSpace: PFOutputColorSpace = .sRGB,
        mirrored: Bool = false
    ) async throws -> CGImage {
        let options = PFRenderOptions(size: size, colorSpace: colorSpace, mirrored: mirrored)
        guard case .image(let image) = try await render(frame, recipe, options, .image) else {
            throw PFError.render("Unexpected image output type.")
        }
        return image
    }

    /// Returns an independently owned BGRA8Unorm texture with sRGB-encoded color and premultiplied alpha.
    public func renderTexture(
        _ frame: PFImageFrame,
        recipe: PFRenderRecipe,
        options: PFRenderOptions = .init()
    ) async throws -> MTLTexture {
        guard case .texture(let texture) = try await render(frame, recipe, options, .texture) else {
            throw PFError.render("Unexpected texture output type.")
        }
        return texture
    }

    public func renderPixelBuffer(
        _ frame: PFImageFrame,
        recipe: PFRenderRecipe,
        options: PFRenderOptions = .init()
    ) async throws -> CVPixelBuffer {
        guard case .pixelBuffer(let buffer) = try await render(frame, recipe, options, .pixelBuffer) else {
            throw PFError.render("Unexpected pixel buffer output type.")
        }
        return buffer
    }

    /// Await each frame in input order to preserve encoder order and original timing.
    public func renderVideoFrame(
        _ frame: PFImageFrame,
        recipe: PFRenderRecipe,
        options: PFRenderOptions = .init()
    ) async throws -> PFRenderedVideoFrame {
        let buffer = try await renderPixelBuffer(frame, recipe: recipe, options: options)
        return PFRenderedVideoFrame(pixelBuffer: buffer, timestamp: frame.timestamp, duration: frame.duration)
    }

    private func render(
        _ frame: PFImageFrame,
        _ recipe: PFRenderRecipe,
        _ options: PFRenderOptions,
        _ target: PFRenderTarget
    ) async throws -> PFRenderProduct {
        try Task.checkCancellation()
        guard pipeline.scheduler.reserveOffscreen(limit: maxOutstandingOffscreenFrames) else {
            throw PFError.offscreenCapacityExceeded(limit: maxOutstandingOffscreenFrames)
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
        _ frame: PFImageFrame,
        recipe: PFRenderRecipe,
        drawable: CAMetalDrawable,
        mirrored: Bool,
        outputsFrame: Bool,
        completion: @escaping @Sendable (Result<PFRenderedVideoFrame?, Error>) -> Void
    ) {
        let target = PFRenderTarget.preview(drawable, mirrored: mirrored, outputsFrame: outputsFrame)
        pipeline.submit(frame, recipe, .init(), target, legacy: usesLegacyPipeline) { result in
            completion(result.flatMap { product in
                guard case .presented(let buffer) = product else {
                    return .failure(PFError.render("Unexpected preview output type."))
                }
                let rendered = buffer.map {
                    PFRenderedVideoFrame(pixelBuffer: $0, timestamp: frame.timestamp, duration: frame.duration)
                }
                return .success(rendered)
            })
        }
    }
}

public extension PFRenderer {
    func registerOperation<T: PFCustomOperation>(_ type: T.Type) throws {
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
    func prepare(_ frame: PFImageFrame, namedInputs: [String: PFImageFrame] = [:],
                 recipe: PFRenderRecipe, outputs: [String: PFOutputRequest],
                 reuseEnabled: Bool = true) throws -> PFRenderPlanInfo {
        try pipeline.prepareFrame(id: 0, primary: frame, named: namedInputs, recipe: recipe,
                                  outputs: outputs, reuse: reuseEnabled).info
    }

    /// Requests multiple outputs at once. Each `outputs` entry reports its own CPU image construction failure.
    func render(_ frame: PFImageFrame, namedInputs: [String: PFImageFrame] = [:],
                recipe: PFRenderRecipe, outputs: [String: PFOutputRequest],
                reuseEnabled: Bool = true) async throws -> PFFrameResult {
        try Task.checkCancellation()
        guard pipeline.scheduler.reserveOffscreen(limit: maxOutstandingOffscreenFrames) else {
            throw PFError.offscreenCapacityExceeded(limit: maxOutstandingOffscreenFrames)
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

    func renderImage(_ frame: PFImageFrame, recipe: PFRenderRecipe, options: PFRenderOptions) async throws -> CGImage {
        guard case .image(let image) = try await render(frame, recipe, options, .image) else {
            throw PFError.render("Unexpected image output type.")
        }
        return image
    }
}
