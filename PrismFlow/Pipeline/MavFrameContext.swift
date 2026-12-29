import Foundation
import CoreMedia
import CoreVideo
import CoreGraphics
import ImageIO
import Metal

/// Exclusive to one accepted job. Only the encoding queue writes it. Completion and async readback retain it after submission.
final class MavFrameContext: @unchecked Sendable {
    typealias Resource = MavHistoryStore.Resource
    let submission: MavFrameSubmission
    let pipeline: MavRenderPipeline
    var plan: MavRenderPlan { submission.compilation.plan }
    private var textures: [String: MTLTexture] = [:]
    private var buffers: [String: MTLBuffer] = [:]
    private var textureLeases: [MavResourceLease<MTLTexture>] = []
    private var bufferLeases: [MavBufferPool.Lease] = []
    private var video: [String: CVPixelBuffer] = [:]
    private var mappings: [String: CVMetalTexture] = [:]
    private var videoErrors: [String: Error] = [:]
    private var videoCopies: [(MTLTexture, MTLTexture)] = []
    private var transaction: MavHistoryStore.Transaction?
    private var deltas: [String: Float] = [:]
    private var weights: [Int: Data] = [:]

    init(_ submission: MavFrameSubmission, pipeline: MavRenderPipeline) {
        self.submission = submission
        self.pipeline = pipeline
    }

    func texture(_ id: String) throws -> MTLTexture {
        guard let value = textures[id] else { throw MavError.recipe(.missingInput, "Texture is not bound.", port: id) }
        return value
    }

    func buffer(_ id: String) throws -> MTLBuffer {
        guard let value = buffers[id] else { throw MavError.recipe(.missingInput, "Buffer is not bound.", port: id) }
        return value
    }

    private func allocate(_ spec: MavResourceDescriptor, pooled: Bool) throws -> Resource {
        switch spec {
        case .texture(let desc):
            let lease = try pipeline.pool.borrow(desc, pooled: pooled)
            textureLeases.append(lease)
            return .texture(lease.value)
        case .buffer(let desc):
            let lease = try pipeline.bufferPool.borrow(desc, pooled: pooled)
            bufferLeases.append(lease)
            return .buffer(lease.value)
        }
    }

    private func bind(_ value: Resource, id: String) {
        switch value {
        case .texture(let texture): textures[id] = texture
        case .buffer(let buffer): buffers[id] = buffer
        }
    }

    func prepare(_ job: MavRenderJob) throws {
        guard let layout = plan.slots else { throw MavError.render("The plan has no assigned slots.") }
        textures = submission.bindings.textures
        for (id, upload) in submission.bindings.uploads {
            textures[id] = try MavCGImageAdapter.uploadTexture(from: upload.0, width: upload.1,
                                                               height: upload.2, device: pipeline.context.device)
        }
        var exported: Set<MavRenderPlan.Slot> = []
        var videoSlots: [MavRenderPlan.Slot: String] = [:]
        for (key, request) in submission.requests {
            guard let value = plan.outputs[.named(key)] else { throw MavError.recipe(.outputNotFound, "No result available for delivery.", port: key) }
            guard let slot = layout.mapping[value.resourceID] else { continue }
            switch request.format {
            case .texture, .analysis: exported.insert(slot)
            case .videoFrame: videoSlots[slot] = value.resourceID
            case .image: break
            }
        }

        var slots: [MavRenderPlan.Slot: Resource] = [:]
        for (index, spec) in layout.textures.enumerated() {
            let slot = MavRenderPlan.Slot.texture(index)
            if let id = videoSlots[slot] {
                let mapped: (buffer: CVPixelBuffer, texture: MTLTexture, ref: CVMetalTexture)
                do {
                    mapped = try pipeline.video.makeOutputPixelBuffer(width: spec.width, height: spec.height)
                } catch {
                    // If one output size exhausts its pool, other sizes and snapshots can still use ordinary textures.
                    guard submission.requests.count > 1 else { throw error }
                    videoErrors[id] = error
                    slots[slot] = try allocate(.texture(spec), pooled: !exported.contains(slot))
                    continue
                }
                video[id] = mapped.buffer
                mappings[id] = mapped.ref
                // Keep delivered native textures independent of the CVPixelBuffer lifetime.
                if !exported.contains(slot), !spec.usage.contains(.renderTarget) {
                    slots[slot] = .texture(mapped.texture)
                    continue
                }
                let source = try allocate(.texture(spec), pooled: !exported.contains(slot))
                if case .texture(let texture) = source { videoCopies.append((texture, mapped.texture)) }
                slots[slot] = source
            } else {
                slots[slot] = try allocate(.texture(spec), pooled: !exported.contains(slot))
            }
        }
        for (index, spec) in layout.buffers.enumerated() {
            let slot = MavRenderPlan.Slot.buffer(index)
            slots[slot] = try allocate(.buffer(spec), pooled: !exported.contains(slot))
        }
        for (id, slot) in layout.mapping {
            guard let value = slots[slot] else { throw MavError.recipe(.missingInput, "Physical slot is not bound.", port: id) }
            bind(value, id: id)
        }
        try prepareHistory(job)
    }

    private func prepareHistory(_ job: MavRenderJob) throws {
        guard !plan.historyRequirements.isEmpty else { return }
        let strict = plan.historyRequirements.contains { $0.requirement.policy == .previousFrame }
        transaction = submission.history?.begin(strict: strict)
        for item in plan.historyRequirements {
            let descriptor = item.requirement.descriptor
            let current = try allocate(descriptor, pooled: false)
            bind(current, id: item.currentID)
            let writer = plan.passes.first { $0.writes.contains(item.currentID) }
            let step = writer?.stepID.flatMap { submission.bindings.steps[$0] }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var signature = try encoder.encode(submission.crop)
            signature.append(try encoder.encode(submission.primary.orientation.rawValue))
            if let step, case .filter(let kind) = step.kind {
                signature.append(try encoder.encode(kind))
                for pass in plan.passes where pass.stepID == step.id && pass.reads.contains(item.currentID) {
                    for id in pass.writes.sorted() {
                        if case .texture(let spec) = plan.resources[id] {
                            signature.append(try encoder.encode([spec.width, spec.height]))
                        }
                    }
                }
            }
            if let (old, dt) = transaction?.bind(item, current: current, signature: signature) {
                bind(old, id: item.previousID)
                deltas[item.currentID] = dt
            } else {
                let empty = try allocate(descriptor, pooled: true)
                bind(empty, id: item.previousID)
                guard let blit = job.buffer.makeBlitCommandEncoder() else { throw MavError.render("Cannot initialize history resources.") }
                defer { blit.endEncoding() }
                switch empty {
                case .buffer(let buffer):
                    blit.fill(buffer: buffer, range: 0..<buffer.length, value: 0)
                case .texture(let image):
                    let row = descriptor.estimatedBytes / image.height
                    let stride = try MavBufferDescriptor(length: row, alignment: 256).alignedLength
                    let (bytes, overflow) = stride.multipliedReportingOverflow(by: image.height)
                    guard !overflow else { throw MavError.render("History image initialization size overflow.") }
                    let lease = try pipeline.bufferPool.borrow(MavBufferDescriptor(length: bytes))
                    bufferLeases.append(lease)
                    blit.fill(buffer: lease.value, range: 0..<bytes, value: 0)
                    blit.copy(from: lease.value, sourceOffset: 0, sourceBytesPerRow: stride, sourceBytesPerImage: 0,
                              sourceSize: .init(width: image.width, height: image.height, depth: 1),
                              to: image, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init())
                }
            }
        }
    }

    func encodeVideoCopies(_ job: MavRenderJob) throws {
        guard !videoCopies.isEmpty else { return }
        guard let blit = job.buffer.makeBlitCommandEncoder() else { throw MavError.render("Failed to encode the video frame copy.") }
        defer { blit.endEncoding() }
        for (source, target) in videoCopies { blit.copy(from: source, to: target) }
    }

    func gpuFinished(success: Bool) {
        if success {
            transaction?.publish()
            textureLeases.forEach { $0.complete() }
            bufferLeases.forEach { $0.complete() }
        }
        transaction = nil
    }

    func result(enqueued: TimeInterval, encoding: TimeInterval, encoded: TimeInterval,
                finished: TimeInterval, gpu: TimeInterval?) -> MavFrameResult {
        var outputs: [String: Result<MavFrameOutput, Error>] = [:]
        var images: [String: CGImage] = [:]
        for (name, request) in submission.requests {
            outputs[name] = Result {
                let key = MavRenderPlan.Output.named(name)
                guard let value = plan.outputs[key] else { throw MavError.recipe(.outputNotFound, "No result available for delivery.", port: name) }
                let id = value.resourceID
                switch request.format {
                case .texture: return .texture(try texture(id))
                case .analysis:
                    if case .buffer = value.descriptor { return .buffer(try buffer(id)) }
                    return .texture(try texture(id))
                case .videoFrame:
                    if let error = videoErrors[id] { throw error }
                    guard let pixelBuffer = video[id] else { throw MavError.render("Video frame is not bound.") }
                    return .videoFrame(.init(pixelBuffer: pixelBuffer, timestamp: submission.primary.timestamp,
                                             duration: submission.primary.duration, mapping: mappings[id]))
                case .image:
                    guard let copy = submission.compilation.readbacks[key] else { throw MavError.render("Snapshot is missing its readback layout.") }
                    if let image = images[id] { return .image(image) }
                    let image = try MavCGImageAdapter.makeImage(buffer(id), width: copy.width, height: copy.height,
                                                               stride: copy.bytesPerRow)
                    images[id] = image
                    return .image(image)
                }
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - submission.started
        let timings = MavFrameTimings(preparation: enqueued - submission.started, queueWait: encoding - enqueued,
                                      encoding: encoded - encoding, gpu: gpu, delivery: now - finished)
        MavLog.debug(Self.self, "Frame \(submission.id) completed \(plan.passes.count) passes in \(elapsed) seconds.")
        return .init(frameID: submission.id, timestamp: submission.primary.timestamp, duration: submission.primary.duration,
                     outputs: outputs, plan: submission.info, timings: timings, elapsedSeconds: elapsed)
    }
}

extension MavFrameContext {
    func parameter(_ pass: MavPassDescriptor, slot: Int, index: Int) throws -> Data {
        func bytes<T>(_ value: T) -> Data { withUnsafeBytes(of: value) { Data($0) } }
        if let transform = submission.compilation.transforms[pass.id] {
            switch transform {
            case .decode(let value), .encode(let value): return bytes(value)
            case .geometry(let geometry):
                if slot == 1 { return bytes(SIMD2<UInt32>(geometry.orientation.rawValue, geometry.mirrored ? 1 : 0)) }
                let r = geometry.crop
                return bytes(SIMD4<Float>(Float(r.minX), Float(r.minY), Float(r.width), Float(r.height)))
            }
        }
        let bindings = submission.bindings
        guard let id = pass.stepID, let step = bindings.steps[id], case .filter(let kind) = step.kind else {
            throw MavError.recipe(.missingInput, "Missing step parameters.", stepID: pass.stepID)
        }
        switch kind {
        case .exposure(let ev): return bytes(ev)
        case .llie(let p): return bytes(p)
        case .hlc(let p): return bytes(p)
        case .composite(let p):
            if slot == 1 { return bytes(SIMD2<Float>(p.opacity, step.inputs["mask"] == nil ? 0 : 1)) }
            return bytes(SIMD4<Float>(Float(p.rect.minX), Float(p.rect.minY), Float(p.rect.width), Float(p.rect.height)))
        case .lut(_, let intensity):
            guard let lut = bindings.luts[id] else { throw MavError.renderResourceNotFound(kind: "LUT", id: id) }
            return bytes(slot == 0 ? SIMD4(lut.domainMin, intensity) : SIMD4(lut.domainMax, 0))
        case .blc(let p):
            if slot == 1 {
                for case .buffer(let ref, 1, _, _, _) in pass.bindings {
                    if case .buffer(let spec) = plan.resources[ref], let count = UInt32(exactly: spec.length / 32) {
                        return bytes(count)
                    }
                }
                throw MavError.render("Invalid BLC statistics group count.")
            }
            let state = pass.bindings.compactMap { binding -> String? in
                if case .buffer(let ref, 3, _, _, _) = binding { return ref }
                return nil
            }.first
            return MavBLCPass.parameters(p, delta: state.flatMap { deltas[$0] })
        case .dcp(let p): return MavDCPPass.parameters(p, round: UInt32(slot))
        case .gaussianBlur(let radius):
            if slot != 0 { return bytes(SIMD2<UInt32>(UInt32(radius), UInt32(slot - 1))) }
            if let data = weights[radius] { return data }
            let data = MavGaussianBlurPass.weights(radius)
            weights[radius] = data
            return data
        case .blend(_, let opacity): return bytes(opacity)
        case .custom:
            if case .compute(let kernel, _) = pass.kind,
               let data = bindings.operations[id]?.passes[kernel]?.constants[index] { return data }
        case .subrecipe: break
        }
        throw MavError.recipe(.invalidParameters, "Parameter slot is not bound.", stepID: id)
    }
}
