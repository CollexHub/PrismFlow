//
//  MavOperationDescriptor.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Foundation
import Metal

// MARK: - Ports and logical resources

/// A resolved port value. Several inputs can share an upstream resource.
struct MavOperationValue: Hashable, Sendable {
    let resourceID: String
    let type: MavRecipeValueType
    let descriptor: MavResourceDescriptor

    /// Infer ordinary types from their descriptors. Declare structured analysis results explicitly and pass them in buffers.
    init(resourceID: String, descriptor: MavResourceDescriptor, type: MavRecipeValueType? = nil) throws {
        guard MavRenderRecipe.isValidName(resourceID) else {
            throw MavError.recipe(.invalidName, "Invalid port resource name.")
        }
        guard let type = type ?? descriptor.valueType,
              descriptor.valueType == type || (type == .analysis && descriptor.valueType == .buffer) else {
            throw MavError.recipe(.typeMismatch, "Resource '\(resourceID)' is incompatible with the recipe port type.")
        }
        self.resourceID = resourceID
        self.descriptor = descriptor
        self.type = type
    }
}

/// Each history entry binds a completed, read-only snapshot and a pending value for the current frame.
/// This describes dependencies only. Sessions isolate state by stream, instance path and generation and publish it after success.
public struct MavHistoryRequirement: Hashable, Sendable {
    public enum Policy: Hashable, Sendable {
        /// Use the latest available snapshot to allow concurrent frames, as in BLC exposure smoothing.
        case latestCompleted
        /// Wait for the previous frame's state before processing this frame.
        case previousFrame
    }

    public let descriptor: MavResourceDescriptor
    public let policy: Policy
    /// The maximum valid time gap in seconds. A nil value imposes no additional limit.
    public let maximumInterval: TimeInterval?

    public init(
        descriptor: MavResourceDescriptor,
        policy: Policy,
        maximumInterval: TimeInterval? = nil
    ) throws {
        if let maximumInterval, !maximumInterval.isFinite || maximumInterval <= 0 {
            throw MavError.recipe(.invalidParameters, "The history validity interval must be finite and positive.")
        }
        self.descriptor = descriptor
        self.policy = policy
        self.maximumInterval = maximumInterval
    }
}

// MARK: - Operation definitions

/// Compilation rules for one operation with any number of outputs, passes and independent history entries.
/// Only the expanded plan survives compilation. Frame parameters and Metal objects bind at runtime.
struct MavOperationDescriptor: Sendable {
    struct Input: Hashable, Sendable {
        let type: MavRecipeValueType
        let isOptional: Bool

        init(_ type: MavRecipeValueType, isOptional: Bool = false) {
            self.type = type
            self.isOptional = isOptional
        }
    }

    struct Output: Hashable, Sendable {
        let type: MavRecipeValueType
        /// The port to forward during bypass. A composite may forward its background and leave its mask without a bypass.
        let bypassInput: String?

        init(_ type: MavRecipeValueType, bypassInput: String? = nil) {
            self.type = type
            self.bypassInput = bypassInput
        }
    }

    /// Infer all outputs, transient resources and history together once the inputs are known.
    /// All three dictionaries use names local to this operation.
    struct Layout: Hashable, Sendable {
        let outputs: [String: MavResourceDescriptor]
        let temporaries: [String: MavResourceDescriptor]
        let history: [String: MavHistoryRequirement]

        init(
            outputs: [String: MavResourceDescriptor],
            temporaries: [String: MavResourceDescriptor] = [:],
            history: [String: MavHistoryRequirement] = [:]
        ) {
            self.outputs = outputs
            self.temporaries = temporaries
            self.history = history
        }
    }

    /// Instances may share an algorithm ID and version. The step ID is the complete expanded instance path.
    let typeID: String
    let version: Int
    let stepID: String
    let nodeIndex: Int
    let inputs: [String: Input]
    let outputs: [String: Output]
    let isBypassed: Bool

    private let inferLayout: @Sendable ([String: MavResourceDescriptor]) throws -> Layout
    private let makePasses: @Sendable (inout Expansion) throws -> Void

    /// Generics let each algorithm use its own uniform type and validation rules during descriptor construction.
    ///
    /// - Parameters:
    ///   - validate: Check enabled operations before testing bypass, even at zero strength.
    ///   - isBypassed: Test validated parameters. Disabled steps use the output port's explicit bypass mapping.
    ///   - inferLayout: Infer resources from named input specifications and parameters. Check input sizes and color constraints here.
    ///   - makePasses: Call `Expansion.addPass` in order to describe the work without creating a command buffer.
    init<Parameters: Sendable>(
        typeID: String,
        version: Int = 1,
        stepID: String,
        nodeIndex: Int,
        isEnabled: Bool = true,
        inputs: [String: Input] = ["input": Input(.image)],
        outputs: [String: Output] = ["output": Output(.image, bypassInput: "input")],
        parameters: Parameters,
        validate: (Parameters) throws -> Void,
        isBypassed: (Parameters) -> Bool = { _ in false },
        inferLayout: @escaping @Sendable (Parameters, [String: MavResourceDescriptor]) throws -> Layout,
        makePasses: @escaping @Sendable (Parameters, inout Expansion) throws -> Void
    ) throws {
        guard MavRenderRecipe.isValidName(typeID), MavRenderRecipe.isValidName(stepID) else {
            throw MavError.recipe(.invalidName, "Invalid operation type or instance path.", nodeIndex: nodeIndex, stepID: stepID)
        }
        guard version > 0 else {
            throw MavError.recipe(.unsupportedOperationVersion, "Operation version must be positive.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }
        guard nodeIndex >= 0, !outputs.isEmpty else {
            throw MavError.recipe(.invalidOperation, "Step indices must be nonnegative and each operation needs at least one output.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }
        for port in (Array(inputs.keys) + outputs.keys).sorted() where !MavRenderRecipe.isValidName(port) {
            throw MavError.recipe(.invalidPort, "Invalid operation port name.", nodeIndex: nodeIndex, stepID: stepID, port: port)
        }
        for (port, output) in outputs.sorted(by: { $0.key < $1.key }) {
            if let input = output.bypassInput, inputs[input]?.type != output.type {
                throw MavError.recipe(.invalidBypass, "Bypass input '\(input)' is missing or has the wrong type.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
        }

        if isEnabled {
            do {
                try validate(parameters)
            } catch {
                throw Self.located(error, nodeIndex: nodeIndex, stepID: stepID, fallback: .invalidParameters)
            }
        }

        self.typeID = typeID
        self.version = version
        self.stepID = stepID
        self.nodeIndex = nodeIndex
        self.inputs = inputs
        self.outputs = outputs
        self.isBypassed = !isEnabled || isBypassed(parameters)
        self.inferLayout = { try inferLayout(parameters, $0) }
        self.makePasses = { try makePasses(parameters, &$0) }
    }

    /// Checks output dependencies before resolving actual resources. Returns nil for normal execution.
    /// Only consumed outputs need a bypass mapping.
    func bypassInput(for output: String) throws -> String? {
        guard let declaration = outputs[output] else {
            throw MavError.recipe(.invalidPort, "The operation does not declare this output.",
                                  nodeIndex: nodeIndex, stepID: stepID, port: output)
        }
        guard isBypassed else { return nil }
        guard let input = declaration.bypassInput else {
            throw MavError.recipe(.invalidBypass, "This output has no input to pass through.",
                                  nodeIndex: nodeIndex, stepID: stepID, port: output)
        }
        return input
    }

    /// Infers resources for downstream operations. Bypass retains only dependencies of the requested results.
    /// An active multi-output kernel still declares every write target even when only one result is consumed.
    func inferResources(
        inputs values: [String: MavOperationValue],
        requestedOutputs: Set<String>? = nil
    ) throws -> Expansion {
        let requested = requestedOutputs ?? Set(outputs.keys)
        guard !requested.isEmpty else {
            throw MavError.recipe(.invalidOperation, "Specify at least one output when expanding an operation.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }

        var forwarded: [String: MavOperationValue] = [:]
        var aliases: [String: MavOperationValue] = [:]
        for port in requested.sorted() {
            if let input = try bypassInput(for: port) {
                guard let value = values[input] else {
                    throw MavError.recipe(.invalidBypass, "Missing bypass input '\(input)'.",
                                          nodeIndex: nodeIndex, stepID: stepID, port: port)
                }
                forwarded[input] = value
                aliases[port] = value
            }
        }
        try validateInputs(values)
        do {
            if isBypassed {
                return try Expansion(operation: self, inputs: forwarded, aliases: aliases)
            }
            let layout = try inferLayout(values.mapValues(\.descriptor))
            return try Expansion(operation: self, inputs: values, layout: layout)
        } catch {
            throw Self.located(error, nodeIndex: nodeIndex, stepID: stepID, fallback: .invalidOperation)
        }
    }

    /// Expands an active operation into ordered passes. A bypass creates no temporaries, passes or history updates.
    func expand(
        inputs: [String: MavOperationValue],
        requestedOutputs: Set<String>? = nil
    ) throws -> Expansion {
        var result = try inferResources(inputs: inputs, requestedOutputs: requestedOutputs)
        guard !isBypassed else { return result }
        do {
            try makePasses(&result)
            try result.validatePasses()
            return result
        } catch {
            throw Self.located(error, nodeIndex: nodeIndex, stepID: stepID, fallback: .invalidOperation)
        }
    }

    private func validateInputs(_ values: [String: MavOperationValue]) throws {
        for (port, value) in values.sorted(by: { $0.key < $1.key }) {
            guard let input = inputs[port] else {
                throw MavError.recipe(.invalidPort, "The operation does not declare this input.", nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            guard value.type == input.type else {
                throw MavError.recipe(.typeMismatch, "Expected \(input.type.rawValue), received \(value.type.rawValue).",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
        }
        guard !isBypassed else { return }
        for (port, input) in inputs.sorted(by: { $0.key < $1.key }) where !input.isOptional && values[port] == nil {
            throw MavError.recipe(.missingInput, "Missing required operation input.", nodeIndex: nodeIndex, stepID: stepID, port: port)
        }
    }

    /// Adds step locations to uniform, resource and pass errors while preserving port and error details.
    private static func located(
        _ error: Error,
        nodeIndex: Int,
        stepID: String,
        fallback: MavError.MavRecipeErrorCode
    ) -> MavError {
        if case let MavError.recipe(code, message, index, id, port) = error {
            return .recipe(code, message, nodeIndex: index ?? nodeIndex, stepID: id ?? stepID, port: port)
        }
        return .recipe(fallback, error.localizedDescription, nodeIndex: nodeIndex, stepID: stepID)
    }
}

// MARK: - Internal pass expansion

extension MavOperationDescriptor {

    /// Expanded resources and execution order. Inputs retain upstream IDs. Other names are scoped by instance path and purpose.
    struct Expansion: Sendable {
        let stepID: String
        let nodeIndex: Int
        let inputs: [String: MavOperationValue]
        let history: [String: MavHistoryRequirement]
        private(set) var outputs: [String: MavOperationValue]
        private(set) var resources: [String: MavResourceDescriptor] = [:]
        private(set) var passes: [MavPassDescriptor] = []

        fileprivate init(
            operation: MavOperationDescriptor,
            inputs: [String: MavOperationValue],
            layout: Layout? = nil,
            aliases: [String: MavOperationValue] = [:]
        ) throws {
            self.stepID = operation.stepID
            self.nodeIndex = operation.nodeIndex
            self.inputs = inputs
            self.outputs = aliases
            self.history = layout?.history ?? [:]

            for (port, value) in inputs.sorted(by: { $0.key < $1.key }) {
                if let existing = resources[value.resourceID], existing != value.descriptor {
                    throw MavError.recipe(.typeMismatch, "Conflicting specifications for the same upstream resource.", port: port)
                }
                resources[value.resourceID] = value.descriptor
            }
            guard let layout else { return }

            if let extra = Set(layout.outputs.keys).subtracting(operation.outputs.keys).min() {
                throw MavError.recipe(.invalidPort, "Inferred an undeclared output.", port: extra)
            }
            for (port, declaration) in operation.outputs.sorted(by: { $0.key < $1.key }) {
                guard let descriptor = layout.outputs[port] else {
                    throw MavError.recipe(.outputNotFound, "Missing inferred output specification.", port: port)
                }
                let id = scopedID("output", port)
                do {
                    outputs[port] = try MavOperationValue(resourceID: id, descriptor: descriptor, type: declaration.type)
                } catch let MavError.recipe(code, message, _, _, _) {
                    throw MavError.recipe(code, message, port: port)
                }
                try declare(id, descriptor: descriptor)
            }
            for (name, descriptor) in layout.temporaries.sorted(by: { $0.key < $1.key }) {
                guard MavRenderRecipe.isValidName(name) else {
                    throw MavError.recipe(.invalidName, "Invalid temporary resource name.", port: name)
                }
                try declare(temporaryID(name), descriptor: descriptor)
            }
            for (name, requirement) in history.sorted(by: { $0.key < $1.key }) {
                guard MavRenderRecipe.isValidName(name) else {
                    throw MavError.recipe(.invalidName, "Invalid history state name.", port: name)
                }
                try declare(previousID(name), descriptor: requirement.descriptor)
                try declare(currentID(name), descriptor: requirement.descriptor)
            }
        }

        /// Local names may contain slashes. Prefix the instance path with its length to prevent nested name collisions.
        private func scopedID(_ scope: String, _ name: String) -> String {
            "\(stepID.utf8.count):\(stepID)/\(scope)/\(name)"
        }

        func inputID(_ port: String = "input") throws -> String {
            guard let input = inputs[port] else {
                throw MavError.recipe(.missingInput, "Bound input not found.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            return input.resourceID
        }

        func outputID(_ port: String = "output") throws -> String {
            guard let output = outputs[port] else {
                throw MavError.recipe(.outputNotFound, "Inferred output not found.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            return output.resourceID
        }

        func temporaryID(_ name: String) -> String { scopedID("temporary", name) }
        func previousID(_ name: String) -> String { scopedID("previous", name) }
        func currentID(_ name: String) -> String { scopedID("current", name) }

        private mutating func declare(_ id: String, descriptor: MavResourceDescriptor) throws {
            guard resources[id] == nil else {
                throw MavError.recipe(.invalidOperation, "Duplicate declaration of logical resource '\(id)'.")
            }
            resources[id] = descriptor
        }

        /// Uses `MavPassDescriptor` to check shader indices, usage, dispatch ranges and blit bounds.
        mutating func addPass(
            _ name: String,
            kind: MavPassKind,
            bindings: [MavResourceBinding] = []
        ) throws {
            guard MavRenderRecipe.isValidName(name) else {
                throw MavError.recipe(.invalidName, "Invalid internal pass name.", nodeIndex: nodeIndex, stepID: stepID)
            }
            let pass = try MavPassDescriptor(
                id: scopedID("pass", name),
                stepID: stepID,
                nodeIndex: nodeIndex,
                kind: kind,
                bindings: bindings,
                resources: resources
            )
            passes.append(pass)
        }

        /// Checks dependencies within one operation. The recipe compiler sorts across operations.
        fileprivate func validatePasses() throws {
            let readOnly = Set(inputs.values.map(\.resourceID)).union(history.keys.map(previousID))
            var available = readOnly
            var passIDs: Set<String> = []
            var layouts: [Int: (length: Int, alignment: Int)] = [:]

            for pass in passes {
                guard passIDs.insert(pass.id).inserted else {
                    throw MavError.recipe(.invalidOperation, "Duplicate internal pass '\(pass.id)'.")
                }
                if let id = pass.writes.intersection(readOnly).min() {
                    throw MavError.recipe(.invalidOperation, "Pass '\(pass.id)' cannot overwrite input or history snapshot '\(id)'.")
                }
                if let id = pass.reads.subtracting(available).min() {
                    throw MavError.recipe(.missingInput, "Pass '\(pass.id)' reads resource '\(id)' before it is written.")
                }
                for case let .parameter(slot, _, length, alignment, _) in pass.bindings {
                    if let existing = layouts[slot], existing != (length, alignment) {
                        throw MavError.recipe(.typeMismatch, "Pass '\(pass.id)' uses a different layout for parameter slot \(slot) than an earlier pass.")
                    }
                    layouts[slot] = (length, alignment)
                }
                available.formUnion(pass.writes)
            }

            for (port, value) in outputs.sorted(by: { $0.key < $1.key }) where !available.contains(value.resourceID) {
                throw MavError.recipe(.outputNotFound, "No internal pass writes this output.", port: port)
            }
            for name in history.keys.sorted() where !available.contains(currentID(name)) {
                throw MavError.recipe(.outputNotFound, "No internal pass writes this frame's history state.", port: name)
            }
        }
    }
}

// MARK: - Built-in image operations

extension MavOperationDescriptor {
    static func image(
        _ step: MavRecipeCompiler.Step, kernel: String,
        layout: @escaping @Sendable (MavTextureDescriptor) throws -> Layout,
        passes: @escaping @Sendable (inout Expansion, MavTextureDescriptor) throws -> Void
    ) throws -> Self {
        try Self(typeID: kernel, version: step.version, stepID: step.id, nodeIndex: step.nodeIndex,
                 parameters: (), validate: { _ in }, inferLayout: { _, inputs in
            guard case .texture(let texture) = inputs["input"], texture.pixelFormat == .rgba16Float,
                  case .image(.linear, .premultiplied) = texture.content else {
                throw MavError.recipe(.typeMismatch, "This algorithm requires a linear working image with premultiplied alpha.", port: "input")
            }
            return try layout(MavTextureDescriptor(width: texture.width, height: texture.height))
        }, makePasses: { _, expansion in
            guard case .texture(let target) = expansion.outputs["output"]?.descriptor else {
                throw MavError.recipe(.outputNotFound, "Missing working image output.")
            }
            try passes(&expansion, target)
        })
    }
}

extension MavOperationDescriptor.Expansion {
    mutating func compute(
        _ name: String, kernel: String? = nil, dispatch: MavDispatchDescriptor,
        _ bindings: [MavResourceBinding]
    ) throws {
        try addPass(name, kind: .compute(kernel: kernel ?? name, dispatch: dispatch), bindings: bindings)
    }
}
