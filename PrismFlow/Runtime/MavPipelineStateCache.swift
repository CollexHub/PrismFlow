//
//  MavPipelineStateCache.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/21.
//

import Foundation
import Metal

/// Caches compute and render pipelines created from one Metal library.
final class MavPipelineStateCache {

    struct MavRenderKey: Hashable {
        let vertex: String
        let fragment: String
        let colorPixelFormat: MTLPixelFormat
    }

    private let library: MTLLibrary

    private let lock: NSLock = NSLock()

    private var computeStates: [String: MTLComputePipelineState] = [:]

    private var renderStates: [MavRenderKey: MTLRenderPipelineState] = [:]

    init(library: MTLLibrary) {
        self.library = library
    }

    func computePipeline(named name: String) throws -> MTLComputePipelineState {
        try lock.withLock {
            if let state = computeStates[name] {
                return state
            }

            let kernel = try function(named: name)
            guard kernel.functionType == .kernel else {
                throw MavError.expectedKernel(name)
            }

            do {
                let state = try library.device.makeComputePipelineState(function: kernel)

                computeStates[name] = state
                MavLog.debug(Self.self, "Created compute pipeline '\(name)'.")

                return state
            } catch {
                throw MavError.computePipelineCreationFailed(functionName: name, underlying: error)
            }
        }
    }

    func renderPipeline(for key: MavRenderKey) throws -> MTLRenderPipelineState {
        try lock.withLock {
            if let state = renderStates[key] {
                return state
            }

            let vertex = try function(named: key.vertex)
            let fragment = try function(named: key.fragment)

            guard vertex.functionType == .vertex else {
                throw MavError.expectedVertex(key.vertex)
            }
            guard fragment.functionType == .fragment else {
                throw MavError.expectedFragment(key.fragment)
            }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.label = "\(key.vertex) + \(key.fragment)"
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = key.colorPixelFormat

            let state: MTLRenderPipelineState
            do {
                state = try library.device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                throw MavError.renderPipelineCreationFailed(vertex: key.vertex, fragment: key.fragment, underlying: error)
            }

            renderStates[key] = state
            MavLog.debug(Self.self, "Created render pipeline '\(key.vertex)' + '\(key.fragment)' with pixel format \(key.colorPixelFormat.rawValue).")

            return state
        }
    }

    private func function(named name: String) throws -> MTLFunction {
        guard let function = library.makeFunction(name: name) else {
            throw MavError.functionNotFound(name)
        }

        return function
    }
}
