//
//  MavFilterRegistry.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import Metal

/// Each renderer owns a long-lived registry.
/// Registered filter instances and pipelines belong to that renderer's device.
final class MavFilterRegistry: @unchecked Sendable {
    struct Key: Hashable {
        let id: String
        let version: Int
    }

    struct PreparedOperation: @unchecked Sendable {
        let descriptor: MavOperationDescriptor
        let passes: [String: MavComputePass]
    }

    private typealias OperationFactory = (MavRecipeCompiler.Step, Data) throws -> PreparedOperation
    private var operations: [Key: OperationFactory] = [:]
    private var registering: Set<Key> = []

    /// A resolved custom filter node.
    ///
    /// Nodes of the same filter may share a pipeline.
    /// The binding closure captures this node's decoded parameters.
    struct MavPreparedStep: @unchecked Sendable {
        let id: String
        let nodeIndex: Int
        let pipeline: MTLComputePipelineState

        fileprivate let bindParameters: (MTLComputeCommandEncoder) throws -> Void

        /// Call on the renderer's serial encoding queue.
        /// Preserve the underlying binding error and add the filter ID and recipe location.
        func bind(to encoder: MTLComputeCommandEncoder) throws {
            do {
                try bindParameters(encoder)
            } catch {
                throw MavError.filterBindingFailed(
                    id: id,
                    nodeIndex: nodeIndex,
                    underlying: error
                )
            }
        }
    }

    /// Each filter has its own MavParameters type.
    /// Capture the concrete type at registration and accept encoded parameters through a common interface.
    private typealias MavMakeStep = (
        _ data: Data,
        _ nodeIndex: Int
    ) throws -> MavPreparedStep

    private let device: MTLDevice

    private let lock: NSLock = NSLock()

    /// Filters that have completed initialization and device validation.
    private var factories: [String: MavMakeStep] = [:]

    /// IDs being initialized. Prevents concurrent requests from building two pipelines for one ID.
    private var registeringIDs: Set<String> = []

    init(device: MTLDevice) {
        self.device = device
    }

    /// Registers a custom filter type. An ID can be registered only once per renderer.
    func register<MavFilter: MavCustomFilter>(_ type: MavFilter.Type) throws {
        let id = type.id

        guard !id.isEmpty,
              id == id.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw MavError.invalidFilterID(id)
        }

        // Reserve only the ID under the lock. Loading an external Metal library and creating pipelines can take time.
        // Perform that work outside the lock so other registered filters remain available for lookup.
        try lock.withLock {
            let key = Key(id: id, version: 1)
            guard factories[id] == nil, operations[key] == nil, !registering.contains(key),
                  registeringIDs.insert(id).inserted else {
                throw MavError.duplicateFilterID(id)
            }
        }

        defer {
            lock.withLock {
                _ = registeringIDs.remove(id)
            }
        }

        let filter: MavFilter
        do {
            filter = try type.init(device: device)
        } catch {
            throw MavError.filterInitializationFailed(
                id: id,
                underlying: error
            )
        }

        let pipeline = filter.pipeline

        guard pipeline.device === device else {
            throw MavError.filterPipelineDeviceMismatch(id: id)
        }

        // MavFilter is still a concrete type here, so we can decode MavFilter.MavParameters precisely.
        // Each makeStep call decodes a separate parameter set for one recipe node.
        let makeStep: MavMakeStep = { data, nodeIndex in
            let parameters = try JSONDecoder().decode(
                MavFilter.MavParameters.self,
                from: data
            )

            return MavPreparedStep(
                id: id,
                nodeIndex: nodeIndex,
                pipeline: pipeline,
                bindParameters: { encoder in
                    try filter.bind(parameters, to: encoder)
                }
            )
        }

        lock.withLock {
            factories[id] = makeStep
        }
        MavLog.info(Self.self, "Registered custom filter \(MavFilter.self).")
    }

    /// Prepares a custom filter node for encoding.
    ///
    /// - Parameters:
    ///   - id: The filter ID stored in the recipe.
    ///   - parameterData: Parameters encoded by JSONEncoder when the node was created.
    ///   - nodeIndex: The zero-based index in the original recipe.effects array.
    func prepare(
        id: String,
        parameterData: Data,
        nodeIndex: Int
    ) throws -> MavPreparedStep {
        guard let makeStep = lock.withLock({ factories[id] }) else {
            throw MavError.filterNotRegistered(
                id: id,
                nodeIndex: nodeIndex
            )
        }

        // Custom MavParameters types can implement their own Decodable initializer.
        // Decode parameters outside the registry lock for that reason.
        do {
            return try makeStep(parameterData, nodeIndex)
        } catch {
            throw MavError.filterParametersInvalid(
                id: id,
                nodeIndex: nodeIndex,
                underlying: error
            )
        }
    }

}

extension MavFilterRegistry {
    func registerOperation<T: MavCustomOperation>(_ type: T.Type) throws {
        let key = Key(id: type.id, version: type.version)
        guard MavRenderRecipe.isValidName(key.id), key.version > 0 else { throw MavError.invalidFilterID(key.id) }
        try lock.withLock {
            guard operations[key] == nil,
                  key.version != 1 || (factories[key.id] == nil && !registeringIDs.contains(key.id)),
                  registering.insert(key).inserted else { throw MavError.duplicateFilterID(key.id) }
        }
        defer { lock.withLock { _ = registering.remove(key) } }
        let operation: T
        do { operation = try type.init(device: device) }
        catch { throw MavError.filterInitializationFailed(id: key.id, underlying: error) }
        let factory: OperationFactory = { [device] step, data in
            let parameters: T.Parameters
            do { parameters = try JSONDecoder().decode(T.Parameters.self, from: data) }
            catch { throw MavError.filterParametersInvalid(id: key.id, nodeIndex: step.nodeIndex, underlying: error) }
            let passes = try operation.passes(parameters: parameters)
            var map: [String: MavComputePass] = [:]
            for pass in passes {
                guard pass.pipeline.device === device else { throw MavError.filterPipelineDeviceMismatch(id: key.id) }
                guard MavRenderRecipe.isValidName(pass.name), map.updateValue(pass, forKey: pass.name) == nil else {
                    throw MavError.recipe(.invalidOperation, "Duplicate or invalid custom pass name.", port: pass.name)
                }
            }
            let descriptor = try MavOperationDescriptor(
                typeID: key.id, version: key.version, stepID: step.id, nodeIndex: step.nodeIndex,
                inputs: T.inputs.mapValues { .init($0) }, outputs: T.outputs.mapValues { .init($0) },
                parameters: parameters, validate: { _ in }, inferLayout: { p, inputs in
                    let layout = try operation.layout(inputs: inputs, parameters: p)
                    return .init(outputs: layout.outputs, temporaries: layout.temporaries, history: layout.history)
                }, makePasses: { _, e in
                    var slot = 0
                    for pass in passes { try pass.expand(into: &e, slot: &slot) }
                })
            return PreparedOperation(descriptor: descriptor, passes: map)
        }
        lock.withLock { operations[key] = factory }
    }

    func operation(_ step: MavRecipeCompiler.Step, id: String, data: Data) throws -> PreparedOperation? {
        let factory = lock.withLock { operations[Key(id: id, version: step.version)] }
        if let factory { return try factory(step, data) }
        guard step.version == 1 else {
            throw MavError.recipe(.unsupportedOperationVersion, "No registration found for \(id) version \(step.version).")
        }
        return nil
    }
}
