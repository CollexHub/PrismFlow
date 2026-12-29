//
//  MavRenderJob.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/24.
//

import Foundation
import Metal
import QuartzCore

/// One command buffer per frame. The job retains input frames, Core Video mappings and parameters through GPU completion.
final class MavRenderJob {

    let context: MavMetalContext

    let buffer: MTLCommandBuffer

    var retained: [Any] = []

    init(_ context: MavMetalContext) throws {
        self.context = context
        self.buffer = try context.makeCommandBuffer(label: "PrismFlow.Frame")
    }

    func run(
        _ name: String,
        _ inputs: [MTLTexture],
        output: MTLTexture,
        bind: (MTLComputeCommandEncoder) throws -> Void = { _ in }
    ) throws {
        try run(context.computePipeline(named: name), inputs, output, bind: bind)
    }

    func run(
        _ state: MTLComputePipelineState,
        _ inputs: [MTLTexture],
        _ output: MTLTexture,
        bind: (MTLComputeCommandEncoder) throws -> Void
    ) throws {
        guard let encoder = buffer.makeComputeCommandEncoder() else {
            throw MavError.render("Failed to create a compute encoder.")
        }

        defer {
            encoder.endEncoding()
        }

        encoder.setComputePipelineState(state)
        encoder.setTexture(output, index: 1)

        for (i, texture) in inputs.enumerated() {
            encoder.setTexture(texture, index: i == 0 ? 0 : i + 1)
        }

        try bind(encoder)

        let width = min(state.threadExecutionWidth, state.maxTotalThreadsPerThreadgroup)
        let height = min(8, state.maxTotalThreadsPerThreadgroup / width)
        let group = MTLSize(width: width, height: height, depth: 1)

        if context.device.supportsFamily(.apple4) || !context.device.supportsFamily(.apple1) {
            encoder.dispatchThreads(
                MTLSize(width: output.width, height: output.height, depth: 1),
                threadsPerThreadgroup: group
            )
        } else {
            let groups = MTLSize(
                width: (output.width + width - 1) / width,
                height: (output.height + height - 1) / height,
                depth: 1
            )
            encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: group)
        }
    }

    // After encoding, pass only this frame's resource snapshot and result-reading closures to the Metal completion handler.
    private struct MavPending: @unchecked Sendable {
        let keep: [Any]
        let read: () throws -> MavRenderProduct
    }

    func commit(
        read: @escaping () throws -> MavRenderProduct,
        completion: @escaping @Sendable (Result<MavRenderProduct, Error>) -> Void
    ) {
        let pending = MavPending(keep: retained, read: read)

        buffer.addCompletedHandler { finished in
            withExtendedLifetime(pending) {
                completion(
                    Result {
                        guard finished.status == .completed else {
                            throw MavError.gpuExecutionFailed(underlying: finished.error)
                        }

                        return try pending.read()
                    }
                )
            }
        }

        buffer.commit()
    }

}

// MARK: - Plan execution

extension MavRenderJob {
    func encode(_ frame: MavFrameContext, cancellation: Progress?) throws {
        for pass in frame.plan.passes {
            if cancellation?.isCancelled == true { throw CancellationError() }
            switch pass.kind {
            case .compute(let kernel, let dispatch):
                try compute(pass, frame: frame, kernel: kernel, dispatch: dispatch)
            case .render(let vertex, let fragment, let target):
                try render(pass, frame: frame, vertex: vertex, fragment: fragment, target: frame.texture(target))
            case .blitCopy(let src, let dst, let layout):
                try copy(frame, src: src, dst: dst, layout: layout)
            case .blitFill(let id, let offset, let length, let value):
                let target = try frame.buffer(id)
                guard let blit = buffer.makeBlitCommandEncoder() else { throw MavError.render("Cannot create the buffer clearing encoder.") }
                blit.fill(buffer: target, range: offset..<(offset + length), value: value)
                blit.endEncoding()
            }
        }
        try frame.encodeVideoCopies(self)
    }

    private func compute(_ pass: MavPassDescriptor, frame: MavFrameContext, kernel: String,
                         dispatch: MavDispatchDescriptor) throws {
        let bindings = frame.submission.bindings
        let legacy = pass.stepID.flatMap { bindings.legacy[$0] }
        let external = pass.stepID.flatMap { bindings.operations[$0] }
        let state: MTLComputePipelineState
        if let legacy { state = legacy.pipeline }
        else if let external {
            guard let op = external.passes[kernel] else {
                throw MavError.recipe(.invalidOperation, "Missing custom pipeline.", nodeIndex: pass.nodeIndex, stepID: pass.stepID)
            }
            state = op.pipeline
        } else {
            state = try context.computePipeline(named: kernel)
        }
        guard let enc = buffer.makeComputeCommandEncoder() else { throw MavError.render("Failed to create a compute encoder.") }
        defer { enc.endEncoding() }
        enc.label = pass.id
        enc.setComputePipelineState(state)
        for binding in pass.bindings {
            switch binding {
            case .texture(let id, let index, _, _): enc.setTexture(try frame.texture(id), index: index)
            case .buffer(let id, let index, _, let offset, _): enc.setBuffer(try frame.buffer(id), offset: offset, index: index)
            case .parameter(let slot, let index, let length, _, _):
                let data = try frame.parameter(pass, slot: slot, index: index)
                guard data.count == length, length <= 4096 else {
                    throw MavError.recipe(.invalidParameters, "Length mismatch for constant slot \(slot).", nodeIndex: pass.nodeIndex, stepID: pass.stepID)
                }
                data.withUnsafeBytes { raw in
                    if let base = raw.baseAddress { enc.setBytes(base, length: length, index: index) }
                }
            }
        }
        if let id = pass.stepID, let lut = bindings.luts[id] { enc.setTexture(lut.texture, index: 2) }
        try legacy?.bind(to: enc)
        switch dispatch {
        case .singleThread:
            enc.dispatchThreadgroups(.init(width: 1, height: 1, depth: 1), threadsPerThreadgroup: .init(width: 1, height: 1, depth: 1))
        case .threadgroups1D(let groups, let threads):
            guard threads <= state.maxTotalThreadsPerThreadgroup, threads <= context.device.maxThreadsPerThreadgroup.width else {
                throw MavError.recipe(.invalidParameters, "The device does not support the required threadgroup configuration.", nodeIndex: pass.nodeIndex, stepID: pass.stepID)
            }
            enc.dispatchThreadgroups(.init(width: groups, height: 1, depth: 1),
                                     threadsPerThreadgroup: .init(width: threads, height: 1, depth: 1))
        case .image2D(let w, let h):
            let x = min(state.threadExecutionWidth, state.maxTotalThreadsPerThreadgroup)
            let y = min(8, state.maxTotalThreadsPerThreadgroup / x)
            let size = MTLSize(width: x, height: y, depth: 1)
            if context.device.supportsFamily(.apple4) || !context.device.supportsFamily(.apple1) {
                enc.dispatchThreads(.init(width: w, height: h, depth: 1), threadsPerThreadgroup: size)
            } else {
                enc.dispatchThreadgroups(.init(width: (w - 1) / x + 1, height: (h - 1) / y + 1, depth: 1),
                                         threadsPerThreadgroup: size)
            }
        }
    }

    private func render(_ pass: MavPassDescriptor, frame: MavFrameContext,
                        vertex: String, fragment: String, target: MTLTexture) throws {
        let state = try context.renderPipeline(for: .init(vertex: vertex, fragment: fragment, colorPixelFormat: target.pixelFormat))
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = target
        descriptor.colorAttachments[0].loadAction = .dontCare
        descriptor.colorAttachments[0].storeAction = .store
        guard let enc = buffer.makeRenderCommandEncoder(descriptor: descriptor) else {
            throw MavError.render("Failed to create a render encoder.")
        }
        defer { enc.endEncoding() }
        enc.label = pass.id
        enc.setRenderPipelineState(state)
        for binding in pass.bindings {
            switch binding {
            case .texture(let id, let index, _, let stage):
                let texture = try frame.texture(id)
                if stage == .vertex { enc.setVertexTexture(texture, index: index) }
                else { enc.setFragmentTexture(texture, index: index) }
            case .buffer(let id, let index, _, let offset, let stage):
                let value = try frame.buffer(id)
                if stage == .vertex { enc.setVertexBuffer(value, offset: offset, index: index) }
                else { enc.setFragmentBuffer(value, offset: offset, index: index) }
            case .parameter(let slot, let index, let length, _, let stage):
                let data = try frame.parameter(pass, slot: slot, index: index)
                guard length == data.count, length <= 4096 else { throw MavError.render("Invalid render parameter length.") }
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    if stage == .vertex { enc.setVertexBytes(base, length: length, index: index) }
                    else { enc.setFragmentBytes(base, length: length, index: index) }
                }
            }
        }
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }

    private func copy(_ frame: MavFrameContext, src: String, dst: String, layout: MavBlitCopyLayout) throws {
        guard let blit = buffer.makeBlitCommandEncoder() else { throw MavError.render("Failed to create a blit encoder.") }
        defer { blit.endEncoding() }
        switch layout {
        case .texture:
            blit.copy(from: try frame.texture(src), to: try frame.texture(dst))
        case .buffer(let from, let to, let length):
            blit.copy(from: try frame.buffer(src), sourceOffset: from, to: try frame.buffer(dst), destinationOffset: to, size: length)
        case .bufferToTexture(let offset, let stride):
            let texture = try frame.texture(dst)
            blit.copy(from: try frame.buffer(src), sourceOffset: offset, sourceBytesPerRow: stride, sourceBytesPerImage: 0,
                      sourceSize: .init(width: texture.width, height: texture.height, depth: 1),
                      to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: .init())
        case .textureToBuffer(let offset, let stride):
            let texture = try frame.texture(src)
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(),
                      sourceSize: .init(width: texture.width, height: texture.height, depth: 1),
                      to: try frame.buffer(dst), destinationOffset: offset, destinationBytesPerRow: stride, destinationBytesPerImage: 0)
        }
    }
}

extension MavRenderJob {
    func present(_ texture: MTLTexture, drawable: CAMetalDrawable, mirrored: Bool) throws {
        let dst = drawable.texture
        guard dst.device === context.device, texture.device === context.device, dst.pixelFormat == .bgra8Unorm else {
            throw MavError.render("Preview texture or drawable belongs to a different device.")
        }
        let state = try context.renderPipeline(for: .init(vertex: "mav_present_vertex", fragment: "mav_present_fragment",
                                                         colorPixelFormat: dst.pixelFormat))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { throw MavError.render("Failed to encode the preview.") }
        let aspect = Float(dst.width) / Float(dst.height) * Float(texture.height) / Float(texture.width)
        let x = min(1, aspect) * (mirrored ? -1 : 1)
        let y = min(1, 1 / aspect)
        var uv = SIMD4<Float>(x, y, (1 - x) / 2, (1 - y) / 2)
        encoder.setRenderPipelineState(state)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.setFragmentBytes(&uv, length: 16, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
    }
}
