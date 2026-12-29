//
//  PFRenderPipeline.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import Metal
import CoreGraphics
import ImageIO
import CoreVideo
import QuartzCore

/// The render destination.
enum PFRenderTarget: @unchecked Sendable {
    case texture
    case image
    case pixelBuffer
    case preview(CAMetalDrawable, mirrored: Bool, outputsFrame: Bool)
}

/// The rendered result.
enum PFRenderProduct: @unchecked Sendable {
    case texture(MTLTexture)
    case image(CGImage)
    case pixelBuffer(CVPixelBuffer)
    case presented(CVPixelBuffer?)
}

/// The render pipeline.
final class PFRenderPipeline: @unchecked Sendable {

    let context: PFMetalContext

    let store: PFRenderResourceStore

    let registry: PFFilterRegistry

    let pool: PFTexturePool

    let video: PFCVPixelBufferAdapter

    let budget: Int

    let scheduler = PFRenderScheduler()
    let planCache = PFRenderPlanCache()
    let bufferPool: PFBufferPool
    let completionQueue = DispatchQueue(label: "PrismFlow.Delivery", attributes: .concurrent)

    private var lastEffects: [PFFilterStep] = []

    private var custom: [Int: PFFilterRegistry.PFPreparedStep] = [:]

    init(context: PFMetalContext, budget: Int) throws {
        self.context = context
        self.budget = budget
        let device = context.device
        self.store = PFRenderResourceStore(device: device)
        self.registry = PFFilterRegistry(device: device)
        self.pool = PFTexturePool(device: device)
        self.bufferPool = PFBufferPool(device: device)
        self.video = try PFCVPixelBufferAdapter(device: device)
    }


    /// Capture resource references at submission. Encode serially and allow up to two frames on the GPU.
    func submitLegacy(
        _ frame: PFImageFrame,
        _ recipe: PFRenderRecipe,
        _ options: PFRenderOptions,
        _ target: PFRenderTarget,
        cancellation: Progress? = nil,
        done: @escaping @Sendable (Result<PFRenderProduct, Error>) -> Void
    ) {
        @Sendable func complete(_ result: Result<PFRenderProduct, Error>) {
            if case .failure(let error) = result, !(error is CancellationError) {
                PFLog.error(Self.self, "Frame rendering failed.", error: error)
            }
            done(result)
        }

        let resources: PFRenderResourceStore.PFSnapshot

        do {
            // This executor reads only the preceding array element. Reject explicit dependencies and named outputs instead of ignoring them.
            if recipe.requiresRecipeCompiler {
                try recipe.validateReferences()
                throw PFError.recipe(.compilerRequired, "This recipe requires the recipe compiler and cannot run on the linear pipeline.")
            }
            let ids = recipe.effects.compactMap { step -> String? in
                if step.isEnabled, case .lut(let id, _) = step.kind {
                    return id
                }
                return nil
            }
            resources = try store.snapshot(
                lutIDs: ids,
                outerTextureIDs: recipe.layers.map(\.textureID) + recipe.layers.compactMap(\.maskID)
            )
        } catch {
            complete(.failure(error))
            return
        }

        let blcFrame = PFBLCHistory.Frame(frame, crop: recipe.crop, target: target)
        scheduler.enqueue(cancellation: cancellation) { [self] in
            let finish: @Sendable (Result<PFRenderProduct, Error>) -> Void = { result in
                self.scheduler.finishActive()
                complete(result)
            }

            do {
                if cancellation?.isCancelled == true {
                    throw CancellationError()
                }

                let job = try PFRenderJob(context)
                job.retained = [frame, resources]

                let texture = try encode(job, frame, recipe, options, target, resources, blcFrame)
                let read = try output(job, texture, target, mirrored: options.mirrored)

                if cancellation?.isCancelled == true {
                    throw CancellationError()
                }

                job.commit(read: read) { result in
                    if cancellation?.isCancelled == true {
                        finish(.failure(CancellationError()))
                        return
                    }
                    if case .success = result, let blcFrame {
                        frame.blcHistory?.publish(blcFrame)
                    }
                    finish(result)
                }
            } catch {
                finish(.failure(error))
            }
        } onCancel: {
            complete(.failure(CancellationError()))
        }
    }


    private func encode(
        _ job: PFRenderJob,
        _ frame: PFImageFrame,
        _ recipe: PFRenderRecipe,
        _ options: PFRenderOptions,
        _ target: PFRenderTarget,
        _ resources: PFRenderResourceStore.PFSnapshot,
        _ blcFrame: PFBLCHistory.Frame?
    ) throws -> MTLTexture {
        let (sourceWidth, sourceHeight) = frame.dimensions
        var (width, height) = try options.dimensions(
            input: (sourceWidth, sourceHeight),
            orientation: frame.orientation,
            crop: recipe.crop
        )

        let device = context.device
        let limit = device.supportsFamily(.apple10) ? 32768 :
        (device.supportsFamily(.apple3) || !device.supportsFamily(.apple1)
         ? 16384 : 8192)
        if case .preview(let drawable, _, _) = target {
            let ratio = min(
                1,
                max(
                    Double(drawable.texture.width) / Double(width),
                    Double(drawable.texture.height) / Double(height)
                )
            )
            width = max(1, Int((Double(width) * ratio).rounded()))
            height = max(1, Int((Double(height) * ratio).rounded()))
        }

        guard max(width, height) <= limit else {
            throw PFError.render("Image exceeds the device's 2D texture limit.")
        }
        var hasPasses = !recipe.layers.isEmpty
        var extraBytes = 0
        for step in recipe.effects where step.isEnabled {
            if case .blc(let uniform) = step.kind {
                try uniform.validate()
                if uniform.isBypassed { continue }
                extraBytes += PFBLCPass.Layout(width: width, height: height).workingBytes
            } else if case .dcp(let uniform) = step.kind {
                try uniform.validate()
                if uniform.isBypassed { continue }
                extraBytes += PFDCPPass.Layout(width: width, height: height).workingBytes
            }
            hasPasses = true
        }
        let inputBudget = budget - width * height * (hasPasses ? 28 : 20) - extraBytes
        var inputWidth = sourceWidth
        var inputHeight = sourceHeight
        if case .image = frame.storage,
           max(sourceWidth, sourceHeight) > limit || sourceWidth > inputBudget / 16 / sourceHeight {
            // Preserve the sample density needed inside the crop. The upload still covers the entire image,
            // so the geometry pass can apply the recipe's normalized crop and EXIF orientation together.
            let swapsAxes = (5...8).contains(frame.orientation.rawValue)
            let fullWidth = (CGFloat(width) / recipe.crop.width).rounded(.up)
            let fullHeight = (CGFloat(height) / recipe.crop.height).rounded(.up)
            inputWidth = Int(min(CGFloat(sourceWidth), swapsAxes ? fullHeight : fullWidth))
            inputHeight = Int(min(CGFloat(sourceHeight), swapsAxes ? fullWidth : fullHeight))
        }
        guard max(inputWidth, inputHeight) <= limit else {
            throw PFError.render("Image exceeds the device's 2D texture limit.")
        }
        guard inputWidth <= inputBudget / 16 / inputHeight else {
            throw PFError.render("Estimated working memory for this frame exceeds the budget.")
        }

        if lastEffects != recipe.effects {
            var prepared: [Int: PFFilterRegistry.PFPreparedStep] = [:]
            for (i, step) in recipe.effects.enumerated() where step.isEnabled {
                if case .custom(let id, let data) = step.kind {
                    prepared[i] = try registry.prepare(id: id, parameterData: data, nodeIndex: i)
                }
            }
            custom = prepared
            lastEffects = recipe.effects
        }

        job.retained.append(custom)

        let planes: [MTLTexture]
        let color: PFFrameColor

        switch frame.storage {
        case .image(let image):
            planes = [try PFCGImageAdapter.uploadTexture(
                from: image, width: inputWidth, height: inputHeight, device: device
            )]
            color = .sRGB
        case .texture(let texture, let description):
            guard texture.device === device else {
                throw PFError.inputTextureDeviceMismatch
            }
            guard texture.textureType == .type2D,
                  !texture.isFramebufferOnly,
                  texture.storageMode != .memoryless,
                  texture.usage == .unknown || texture.usage.contains(.shaderRead),
                  [.bgra8Unorm, .rgba8Unorm, .rgba16Float].contains(texture.pixelFormat),
                  !description.videoRange else {
                throw PFError.unsupportedInput("Incompatible native texture format or read access.")
            }
            planes = [texture]
            color = description
        case .pixelBuffer(let pixelBuffer, let fallback):
            let mapped = try video.mapInputTextures(from: pixelBuffer, fallbackColor: fallback)
            planes = mapped.planes
            color = mapped.color
            job.retained.append(mapped.refs)
        }

        // Convert all inputs to the linear premultiplied working format first. Mirror each output after compositing layers.
        let linear = try pool.acquire(.init(width: inputWidth, height: inputHeight), for: job.buffer)
        try PFColorConversionPass.decode(job, planes, linear, color: color)
        let first = try pool.acquire(.init(width: width, height: height), for: job.buffer)
        try PFGeometryPass.encode(job, linear, first, orientation: frame.orientation, crop: recipe.crop, mirrored: false)

        guard hasPasses else {
            return first
        }

        var current = first
        var next = try pool.acquire(.init(width: width, height: height), for: job.buffer)

        for (i, step) in recipe.effects.enumerated() where step.isEnabled {
            switch step.kind {
            case .exposure(let ev):
                try PFExposurePass.encode(job, current, next, ev: ev)
            case .llie(let uniform):
                try PFLLIEPass.encode(job, current, next, uniform: uniform)
            case .hlc(let uniform):
                try PFHLCPass.encode(job, current, next, uniform: uniform)
            case .blc(let uniform):
                if uniform.isBypassed { continue }
                try PFBLCPass.encode(job, current, next, uniform: uniform, pool: pool,
                                      node: i, frame: blcFrame)
            case .dcp(let uniform):
                if uniform.isBypassed { continue }
                try PFDCPPass.encode(job, current, next, uniform: uniform, pool: pool)
            case .lut(let id, let strength):
                guard let lut = resources.luts[id] else {
                    throw PFError.renderResourceNotFound(kind: "LUT", id: id)
                }
                try PFLUTPass.encode(job, current, next, lut: lut, intensity: strength)
            case .custom:
                guard let node = custom[i] else {
                    throw PFError.render("Missing prepared filter step.")
                }
                try job.run(node.pipeline, [current], next, bind: node.bind)
            case .composite, .subrecipe, .gaussianBlur, .blend:
                throw PFError.recipe(.compilerRequired, "The current linear pipeline cannot execute this step.",
                                      nodeIndex: i, stepID: step.id)
            }
            swap(&current, &next)
        }

        for layer in recipe.layers {
            guard let texture = resources.outerTextures[layer.textureID] else {
                throw PFError.renderResourceNotFound(kind: "outerTexture", id: layer.textureID)
            }
            try PFCompositePass.encode(
                job, current, next, layer: layer, texture: texture,
                mask: layer.maskID.flatMap({ resources.outerTextures[$0] })
            )
            swap(&current, &next)
        }

        return current
    }


    private func output(
        _ job: PFRenderJob,
        _ source: MTLTexture,
        _ target: PFRenderTarget,
        mirrored: Bool
    ) throws -> () throws -> PFRenderProduct {
        let w = source.width
        let h = source.height

        func encode(_ texture: MTLTexture) throws {
            try PFColorConversionPass.encode(job, source, texture, color: .sRGB, mirrored: mirrored)
        }

        func pooledBGRA() throws -> MTLTexture {
            let texture = try pool.acquire(.init(width: w, height: h, pixelFormat: .bgra8Unorm), for: job.buffer)
            try encode(texture)
            return texture
        }

        func encodedPixelBuffer() throws -> (buffer: CVPixelBuffer, texture: MTLTexture) {
            let out = try video.makeOutputPixelBuffer(width: w, height: h)
            job.retained.append(out.ref)
            try encode(out.texture)
            return (out.buffer, out.texture)
        }

        switch target {
        case .pixelBuffer:
            let out = try encodedPixelBuffer()
            return { .pixelBuffer(out.buffer) }
        case .texture:
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
            descriptor.storageMode = .private
            descriptor.usage = [.shaderRead, .shaderWrite]
            guard let out = context.device.makeTexture(descriptor: descriptor) else {
                throw PFError.textureAllocationFailed(width: w, height: h, pixelFormat: .bgra8Unorm)
            }
            try encode(out)
            return { .texture(out) }
        case .image:
            let out = try pooledBGRA()
            let read = try PFCGImageAdapter.encodeCGImageReadback(from: out, using: job.buffer)
            return { .image(try read()) }
        case .preview(let drawable, let mirror, let outputsFrame):
            let dst = drawable.texture
            guard dst.device === context.device, dst.pixelFormat == .bgra8Unorm else {
                throw PFError.render("The preview drawable is incompatible with the renderer.")
            }
            let preview: (buffer: CVPixelBuffer?, texture: MTLTexture)
            if outputsFrame {
                preview = try encodedPixelBuffer()
            } else {
                preview = (nil, try pooledBGRA())
            }
            let state = try context.renderPipeline(
                for: .init(
                    vertex: "pf_present_vertex",
                    fragment: "pf_present_fragment",
                    colorPixelFormat: dst.pixelFormat
                )
            )
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = dst
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store

            guard let enc = job.buffer.makeRenderCommandEncoder(descriptor: pass) else {
                throw PFError.render("Failed to create the preview encoder.")
            }

            let aspect = Float(dst.width) / Float(dst.height) * Float(h) / Float(w)
            let x = min(1, aspect) * (mirror ? -1 : 1)
            let y = min(1, 1 / aspect)
            var uv = SIMD4<Float>(x, y, (1 - x) / 2, (1 - y) / 2)
            enc.setRenderPipelineState(state)
            enc.setFragmentTexture(preview.texture, index: 0)
            enc.setFragmentBytes(&uv, length: 16, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            job.buffer.present(drawable)

            return { [buffer = preview.buffer] in .presented(buffer) }
        }
    }

}

extension PFRenderPipeline {
    /// Compile and snapshot before enqueueing. An accepted job finishes once through cancellation, encoding failure or GPU completion.
    func submit(
        _ submission: PFFrameSubmission, cancellation: Progress?,
        preview: PFRenderTarget? = nil,
        done: @escaping @Sendable (Result<PFFrameResult, Error>) -> Void
    ) {
        let enqueued = ProcessInfo.processInfo.systemUptime
        scheduler.enqueue(cancellation: cancellation) { [self] in
            let encoding = ProcessInfo.processInfo.systemUptime
            scheduler.account(submission.id, bytes: submission.info.estimatedBytes)
            @Sendable func finish(_ result: Result<PFFrameResult, Error>) {
                self.scheduler.account(submission.id, bytes: nil)
                self.scheduler.finishActive()
                done(result)
            }
            do {
                if cancellation?.isCancelled == true { throw CancellationError() }
                let job = try PFRenderJob(context)
                let frame = PFFrameContext(submission, pipeline: self)
                try frame.prepare(job)
                try job.encode(frame, cancellation: cancellation)
                if case .preview(let drawable, let mirror, _) = preview,
                   let value = frame.plan.outputs[.named("result")] {
                    try job.present(frame.texture(value.resourceID), drawable: drawable, mirrored: mirror)
                }
                if cancellation?.isCancelled == true { throw CancellationError() }
                let encoded = ProcessInfo.processInfo.systemUptime
                job.buffer.addCompletedHandler { [completionQueue] completed in
                    let cancelled = cancellation?.isCancelled == true
                    let success = completed.status == .completed && !cancelled
                    frame.gpuFinished(success: success)
                    guard success else {
                        if cancelled { finish(.failure(CancellationError())) }
                        else { finish(.failure(PFError.gpuExecutionFailed(underlying: completed.error))) }
                        return
                    }
                    // Avoid copying large images in Metal completion handlers. Retain the frame context until all CPU reads finish.
                    let gpu = completed.gpuEndTime - completed.gpuStartTime
                    let finished = ProcessInfo.processInfo.systemUptime
                    completionQueue.async {
                        let result = frame.result(enqueued: enqueued, encoding: encoding, encoded: encoded,
                                                  finished: finished, gpu: gpu > 0 ? gpu : nil)
                        if cancellation?.isCancelled == true { finish(.failure(CancellationError())) }
                        else { finish(.success(result)) }
                    }
                }
                job.buffer.commit()
            } catch {
                finish(.failure(error))
            }
        } onCancel: {
            done(.failure(CancellationError()))
        }
    }

    func submit(
        _ frame: PFImageFrame, _ recipe: PFRenderRecipe, _ options: PFRenderOptions, _ target: PFRenderTarget,
        cancellation: Progress? = nil, legacy: Bool = false,
        done: @escaping @Sendable (Result<PFRenderProduct, Error>) -> Void
    ) {
        if legacy {
            submitLegacy(frame, recipe, options, target, cancellation: cancellation, done: done)
            return
        }
        do {
            let format: PFOutputRequest.Format
            var size = options.size
            switch target {
            case .image: format = .image
            case .texture: format = .texture
            case .pixelBuffer: format = .videoFrame
            case .preview(let drawable, _, let output):
                format = output ? .videoFrame : .texture
                let (w, h) = try options.dimensions(input: frame.dimensions, orientation: frame.orientation, crop: recipe.crop)
                let ratio = min(1, max(Double(drawable.texture.width) / Double(w), Double(drawable.texture.height) / Double(h)))
                size = .pixel(width: max(1, Int((Double(w) * ratio).rounded())),
                              height: max(1, Int((Double(h) * ratio).rounded())))
            }
            let request = PFOutputRequest(format, outputID: options.outputID, size: size, mirrored: options.mirrored)
            let submission = try prepareFrame(id: scheduler.nextFrameID(), primary: frame, named: options.namedInputs,
                                              recipe: recipe, outputs: ["result": request], reuse: options.reuseEnabled)
            submit(submission, cancellation: cancellation, preview: target) { result in
                done(Result {
                    let product = try result.get().output("result")
                    if case .preview = target {
                        if case .videoFrame(let value) = product { return .presented(value.pixelBuffer) }
                        return .presented(nil)
                    }
                    switch product {
                    case .image(let image): return .image(image)
                    case .texture(let texture): return .texture(texture)
                    case .videoFrame(let video): return .pixelBuffer(video.pixelBuffer)
                    case .buffer: throw PFError.render("The consumer requires an image.")
                    }
                })
            }
        } catch {
            done(.failure(error))
        }
    }
}
