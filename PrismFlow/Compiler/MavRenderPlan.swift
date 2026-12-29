//
//  MavRenderPlan.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Metal

/// An immutable plan shared by active outputs. The compiler orders operations and the planner assigns physical slots.
/// The plan holds specifications and IDs. Submission binds frames, history snapshots, Metal resources and parameter values.
struct MavRenderPlan: Hashable, Sendable {

    /// Primary and named inputs can carry multi-plane video. Static resources and video inputs have separate namespaces.
    enum Input: Hashable, Sendable {
        case source(plane: Int = 0)
        case named(String, plane: Int = 0)
        case resource(String)

        fileprivate func validate() throws {
            let name: String?
            let plane: Int
            switch self {
            case .source(let index): (name, plane) = (nil, index)
            case .named(let key, let index): (name, plane) = (key, index)
            case .resource(let key): (name, plane) = (key, 0)
            }
            if let name, !MavRenderRecipe.isValidName(name) {
                throw MavError.recipe(.invalidName, "Invalid input name.", port: name)
            }
            guard plane >= 0 else {
                throw MavError.recipe(.invalidParameters, "Input plane index must be nonnegative.", port: name)
            }
        }
    }

    /// The primary result uses no recipe name. Several deliveries can share one logical result.
    enum Output: Hashable, Sendable {
        case primary
        case named(String)
    }

    /// History keys combine instance paths and local names, so separate instances can use the same history entry name.
    struct HistoryBinding: Hashable, Sendable {
        let stepID: String
        let name: String
        let previousID: String
        let currentID: String
        let requirement: MavHistoryRequirement
    }

    /// The array index gives execution order. Each pass carries its full step path and original effects index.
    /// Use the pass ID to locate compiler-inserted conversions with no recipe index.
    let passes: [MavPassDescriptor]
    let resources: [String: MavResourceDescriptor]
    let inputs: [Input: String]
    let outputs: [Output: MavOperationValue]
    let historyRequirements: [HistoryBinding]

    /// Logical allocations for this frame. Existing owners provide external inputs, static resources and both history generations.
    let workingResourceIDs: Set<String>
    /// A nil mapping means logical compilation only. A planned pass-through can have an empty mapping.
    let slots: SlotLayout?
    /// Count logical allocations before planning and each physical slot once afterward, including deliveries generated this frame.
    let estimatedWorkingBytes: Int
    /// Count the previous snapshot and pending state separately. The session tracks actual in-flight frames and retained history.
    let estimatedHistoryBytes: Int

    /// Collect expanded operations in compiler order. Operation descriptor closures stay out of the plan.
    /// Empty chains and bypasses reference inputs directly. Register shared upstream resources only once.
    init(
        inputs: [Input: MavOperationValue],
        operations: [MavOperationDescriptor.Expansion],
        outputs: [Output: MavOperationValue]
    ) throws {
        var values: [String: MavOperationValue] = [:]
        var resources: [String: MavResourceDescriptor] = [:]
        var passes: [MavPassDescriptor] = []
        var history: [HistoryBinding] = []
        var steps: Set<String> = []

        for value in inputs.values {
            guard values.updateValue(value, forKey: value.resourceID) == nil else {
                throw MavError.recipe(.invalidOperation, "Different inputs cannot share logical resource '\(value.resourceID)'.")
            }
            resources[value.resourceID] = value.descriptor
        }

        for operation in operations {
            let stepID = operation.stepID
            let index = operation.nodeIndex
            guard steps.insert(stepID).inserted else {
                throw MavError.recipe(.duplicateStepID, "This operation instance has already been expanded.", nodeIndex: index, stepID: stepID)
            }
            for (port, input) in operation.inputs.sorted(by: { $0.key < $1.key }) {
                guard let upstream = values[input.resourceID] else {
                    throw MavError.recipe(.missingInput, "Upstream resource '\(input.resourceID)' is not yet available.",
                                          nodeIndex: index, stepID: stepID, port: port)
                }
                guard upstream == input else {
                    throw MavError.recipe(.typeMismatch, "Input type or specification differs from the upstream result.",
                                          nodeIndex: index, stepID: stepID, port: port)
                }
            }

            let inputIDs = Set(operation.inputs.values.map(\.resourceID))
            for (id, descriptor) in operation.resources where !inputIDs.contains(id) {
                guard resources.updateValue(descriptor, forKey: id) == nil else {
                    throw MavError.recipe(.invalidOperation, "Duplicate declaration of logical resource '\(id)'.",
                                          nodeIndex: index, stepID: stepID)
                }
            }
            // inferResources and expand return the same types. Only bypass outputs may forward upstream resources unchanged.
            let written = Set(operation.passes.flatMap(\.writes))
            if let id = written.intersection(inputIDs).min() {
                throw MavError.recipe(.invalidOperation, "The operation cannot overwrite upstream result '\(id)'.",
                                      nodeIndex: index, stepID: stepID)
            }
            for (port, value) in operation.outputs.sorted(by: { $0.key < $1.key }) {
                guard inputIDs.contains(value.resourceID) || written.contains(value.resourceID) else {
                    throw MavError.recipe(.outputNotFound, "No expanded pass writes this output.",
                                          nodeIndex: index, stepID: stepID, port: port)
                }
                values[value.resourceID] = value
            }
            for (name, requirement) in operation.history.sorted(by: { $0.key < $1.key }) {
                let binding = HistoryBinding(
                    stepID: stepID,
                    name: name,
                    previousID: operation.previousID(name),
                    currentID: operation.currentID(name),
                    requirement: requirement
                )
                history.append(binding)
            }
            passes.append(contentsOf: operation.passes)
        }

        for value in outputs.values {
            guard let result = values[value.resourceID] else {
                throw MavError.recipe(.outputNotFound, "No deliverable result found for port resource '\(value.resourceID)'.")
            }
            guard result == value else {
                throw MavError.recipe(.typeMismatch, "Result '\(value.resourceID)' has the wrong port type or specification.")
            }
        }
        try self.init(passes: passes, resources: resources, inputs: inputs.mapValues(\.resourceID),
                      outputs: outputs, historyRequirements: history)
    }

    /// Accepts an entire pass sequence so the compiler can insert decoding, geometry and readback between operations.
    /// Bind raw Y′ and CbCr planes directly by input plane index.
    init(
        passes: [MavPassDescriptor],
        resources: [String: MavResourceDescriptor],
        inputs: [Input: String],
        outputs: [Output: MavOperationValue],
        historyRequirements: [HistoryBinding] = []
    ) throws {
        guard !outputs.isEmpty else {
            throw MavError.recipe(.outputNotFound, "An execution plan requires at least one result for delivery.")
        }
        if let id = resources.keys.lazy.filter({ !MavRenderRecipe.isValidName($0) }).min() {
            throw MavError.recipe(.invalidName, "Invalid logical resource name '\(id)' in the execution plan.")
        }
        var readOnly: Set<String> = []
        for (input, id) in inputs {
            try input.validate()
            guard resources[id] != nil else {
                throw MavError.recipe(.inputNotFound, "Undeclared input resource '\(id)'.")
            }
            guard readOnly.insert(id).inserted else {
                throw MavError.recipe(.invalidOperation, "Different inputs cannot share logical resource '\(id)'.")
            }
        }

        var reserved = readOnly
        var historyNames: [String: Set<String>] = [:]
        for item in historyRequirements {
            guard MavRenderRecipe.isValidName(item.stepID), MavRenderRecipe.isValidName(item.name) else {
                throw MavError.recipe(.invalidName, "Invalid history instance path or name.", stepID: item.stepID, port: item.name)
            }
            guard historyNames[item.stepID, default: []].insert(item.name).inserted,
                  reserved.insert(item.previousID).inserted, reserved.insert(item.currentID).inserted else {
                throw MavError.recipe(.invalidOperation, "Duplicate history entry or conflict with an existing binding.", stepID: item.stepID, port: item.name)
            }
            guard resources[item.previousID] == item.requirement.descriptor,
                  resources[item.currentID] == item.requirement.descriptor else {
                throw MavError.recipe(.typeMismatch, "History resource does not match its declared specification.", stepID: item.stepID, port: item.name)
            }
            readOnly.insert(item.previousID)
        }

        var available = readOnly
        var passIDs: Set<String> = []
        for pass in passes {
            guard passIDs.insert(pass.id).inserted else {
                throw MavError.recipe(.invalidOperation, "Duplicate pass '\(pass.id)'.",
                                      nodeIndex: pass.nodeIndex, stepID: pass.stepID)
            }
            // A pass may use a local resource table. After merging, recheck bindings and copy ranges against the final specifications.
            _ = try MavPassDescriptor(id: pass.id, stepID: pass.stepID, nodeIndex: pass.nodeIndex,
                                      kind: pass.kind, bindings: pass.bindings, resources: resources)
            if let id = pass.reads.subtracting(available).min() {
                throw MavError.recipe(.missingInput, "Pass '\(pass.id)' reads resource '\(id)' before it is written.",
                                      nodeIndex: pass.nodeIndex, stepID: pass.stepID)
            }
            if let id = pass.writes.intersection(readOnly).min() {
                throw MavError.recipe(.invalidOperation, "Pass '\(pass.id)' cannot overwrite input or history snapshot '\(id)'.",
                                      nodeIndex: pass.nodeIndex, stepID: pass.stepID)
            }
            available.formUnion(pass.writes)
        }
        for item in historyRequirements where !available.contains(item.currentID) {
            throw MavError.recipe(.outputNotFound, "This frame did not write its history state.", stepID: item.stepID, port: item.name)
        }
        for (output, value) in outputs {
            if case .named(let name) = output, !MavRenderRecipe.isValidName(name) {
                throw MavError.recipe(.invalidName, "Invalid delivery name.", port: name)
            }
            guard available.contains(value.resourceID) else {
                throw MavError.recipe(.outputNotFound, "Requested result '\(value.resourceID)' was not produced.")
            }
            guard resources[value.resourceID] == value.descriptor else {
                throw MavError.recipe(.typeMismatch, "Result '\(value.resourceID)' does not match the delivery specification.")
            }
        }

        let workingIDs = available.subtracting(reserved)
        let historyIDs = reserved.subtracting(inputs.values)
        self.passes = passes
        self.resources = resources
        self.inputs = inputs
        self.outputs = outputs
        self.historyRequirements = historyRequirements
        self.workingResourceIDs = workingIDs
        self.slots = nil
        self.estimatedWorkingBytes = try Self.totalBytes(workingIDs.compactMap { resources[$0] })
        self.estimatedHistoryBytes = try Self.totalBytes(historyIDs.compactMap { resources[$0] })
    }

    private static func totalBytes(_ descriptors: [MavResourceDescriptor]) throws -> Int {
        try descriptors.reduce(0) { total, descriptor in
            let (bytes, overflow) = total.addingReportingOverflow(descriptor.estimatedBytes)
            guard !overflow else {
                throw MavError.recipe(.invalidParameters, "Execution plan resource byte count overflow.")
            }
            return bytes
        }
    }
}

// MARK: - Physical slots

extension MavRenderPlan {

    /// Indices are local to each resource pool and independent of shader texture and buffer indices.
    enum Slot: Hashable, Sendable {
        case texture(Int)
        case buffer(Int)
    }

    /// The planner can map resources with disjoint lifetimes to a single slot.
    struct SlotLayout: Hashable, Sendable {
        let textures: [MavTextureDescriptor]
        let buffers: [MavBufferDescriptor]
        let mapping: [String: Slot]

        fileprivate func supports(_ descriptor: MavResourceDescriptor, in slot: Slot) -> Bool {
            switch (slot, descriptor) {
            case let (.texture(index), .texture(required)):
                guard textures.indices.contains(index) else { return false }
                let texture = textures[index]
                // Logical resources define pixel semantics. Physical textures only need matching dimensions, format, usage, and storage mode.
                return texture.width == required.width && texture.height == required.height &&
                    texture.pixelFormat == required.pixelFormat && texture.storageMode == required.storageMode &&
                    texture.usage.isSuperset(of: required.usage)
            case let (.buffer(index), .buffer(required)):
                guard buffers.indices.contains(index) else { return false }
                let buffer = buffers[index]
                return buffer.storageMode == required.storageMode && buffer.alignment >= required.alignment &&
                    buffer.alignedLength >= required.alignedLength
            default:
                return false
            }
        }
    }

    /// Binds slots to a validated logical plan while preserving the original mapping for in-flight jobs.
    init(plan: MavRenderPlan, slots: SlotLayout) throws {
        try plan.validate(slots)
        self.passes = plan.passes
        self.resources = plan.resources
        self.inputs = plan.inputs
        self.outputs = plan.outputs
        self.historyRequirements = plan.historyRequirements
        self.workingResourceIDs = plan.workingResourceIDs
        self.slots = slots
        self.estimatedWorkingBytes = try Self.totalBytes(
            slots.textures.map(MavResourceDescriptor.texture) + slots.buffers.map(MavResourceDescriptor.buffer)
        )
        self.estimatedHistoryBytes = plan.estimatedHistoryBytes
    }

    private func validate(_ layout: SlotLayout) throws {
        if let id = workingResourceIDs.subtracting(layout.mapping.keys).min() {
            throw MavError.recipe(.missingInput, "No slot assigned to working resource '\(id)'.")
        }
        for (id, slot) in layout.mapping {
            guard workingResourceIDs.contains(id), let resource = resources[id] else {
                throw MavError.recipe(.invalidOperation, "'\(id)' is not an allocatable working resource for this frame.")
            }
            guard layout.supports(resource, in: slot) else {
                throw MavError.recipe(.typeMismatch, "The slot for resource '\(id)' is out of range or incompatible.")
            }
        }
        guard Set(layout.mapping.values).count == layout.textures.count + layout.buffers.count else {
            throw MavError.recipe(.invalidOperation, "The slot table contains an unreferenced physical resource.")
        }

        // Track the last logical value written to each slot in execution order. It must remain valid when another branch reads it.
        var contents: [Slot: String] = [:]
        for pass in passes {
            var used: [Slot: String] = [:]
            for id in pass.reads.union(pass.writes).sorted() {
                guard let slot = layout.mapping[id] else { continue }
                if let other = used.updateValue(id, forKey: slot) {
                    throw MavError.recipe(.invalidOperation, "Pass '\(pass.id)' binds '\(other)' and '\(id)' to the same slot.",
                                          nodeIndex: pass.nodeIndex, stepID: pass.stepID)
                }
                if pass.reads.contains(id), contents[slot] != id {
                    throw MavError.recipe(.invalidOperation, "Pass '\(pass.id)' reads '\(id)' after it has been overwritten.",
                                          nodeIndex: pass.nodeIndex, stepID: pass.stepID)
                }
            }
            // Check each logical ID once for readWrite access and update the slot only after the read.
            for id in pass.writes {
                if let slot = layout.mapping[id] { contents[slot] = id }
            }
        }
        for value in outputs.values {
            if let slot = layout.mapping[value.resourceID], contents[slot] != value.resourceID {
                throw MavError.recipe(.invalidOperation, "Result '\(value.resourceID)' was overwritten before execution finished.")
            }
        }
    }
}
