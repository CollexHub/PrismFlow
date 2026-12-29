//
//  MavMetalContext.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/21.
//

import Foundation
import Metal

/// The Metal rendering context.
/// Retained by MavRenderer for its lifetime.
/// Manages the command queue, shader library and compute pipeline cache for one device.
/// Creates a command buffer per frame. The pipeline controls submission.
final class MavMetalContext {

    let device: MTLDevice

    private let commandQueue: MTLCommandQueue

    private let pipelineCache: MavPipelineStateCache

    /// Creates a Metal context.
    /// - Parameters:
    ///   - device: An existing host device or nil to use the system default.
    ///   - shaderBundle: The bundle containing default.metallib.
    init(device: MTLDevice? = nil, shaderBundle: Bundle? = nil) throws {
        guard let metalDevice = device ?? MTLCreateSystemDefaultDevice() else {
            throw MavError.deviceUnavailable
        }

        guard let queue = metalDevice.makeCommandQueue() else {
            throw MavError.commandQueueCreationFailed
        }

        queue.label = "PrismFlow.CommandQueue"

        let bundle = shaderBundle ?? Bundle(for: MavMetalContext.self)

        do {
            let library = try metalDevice.makeDefaultLibrary(bundle: bundle)

            self.pipelineCache = MavPipelineStateCache(library: library)
        } catch {
            throw MavError.libraryLoadingFailed(bundleURL: bundle.bundleURL, underlying: error)
        }

        self.device = metalDevice
        self.commandQueue = queue
    }


    /// Creates a command buffer.
    /// - Parameter label: A name displayed in Xcode GPU Frame Capture.
    /// - Returns: The command buffer for this render.
    func makeCommandBuffer(label: String) throws -> MTLCommandBuffer {
        guard let commandBuffer = self.commandQueue.makeCommandBuffer() else {
            throw MavError.commandBufferCreationFailed
        }

        commandBuffer.label = label

        return commandBuffer
    }


    /// Creates a compute pipeline.
    /// - Parameter functionName: The shader function name.
    /// - Returns: The compute pipeline state.
    func computePipeline(named functionName: String) throws -> MTLComputePipelineState {
        try pipelineCache.computePipeline(named: functionName)
    }

    func renderPipeline(for key: MavPipelineStateCache.MavRenderKey) throws -> MTLRenderPipelineState {
        try pipelineCache.renderPipeline(for: key)
    }
}
