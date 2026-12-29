//
//  PFOperationDescriptor.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Foundation
import Metal

// MARK: - Ports and logical resources

/// A resolved port value. Several inputs can share an upstream resource.
struct PFOperationValue: Hashable, Sendable {
    let resourceID: String
    let type: PFRecipeValueType
    let descriptor: PFResourceDescriptor

    /// Infer ordinary types from their descriptors. Declare structured analysis results explicitly and pass them in buffers.
    init(resourceID: String, descriptor: PFResourceDescriptor, type: PFRecipeValueType? = nil) throws {
        guard PFRenderRecipe.isValidName(resourceID) else {
            throw PFError.recipe(.invalidName, "Invalid port resource name.")
        }
        guard let type = type ?? descriptor.valueType,
              descriptor.valueType == type || (type == .analysis && descriptor.valueType == .buffer) else {
            throw PFError.recipe(.typeMismatch, "Resource '\(resourceID)' is incompatible with the recipe port type.")
        }
        self.resourceID = resourceID
        self.descriptor = descriptor
        self.type = type
    }
}

/// Each history entry binds a completed, read-only snapshot and a pending value for the current frame.
/// This describes dependencies only. Sessions isolate state by stream, instance path and generation and publish it after success.
public struct PFHistoryRequirement: Hashable, Sendable {
    public enum Policy: Hashable, Sendable {
        /// Use the latest available snapshot to allow concurrent frames, as in BLC exposure smoothing.
        case latestCompleted
        /// Wait for the previous frame's state before processing this frame.
        case previousFrame
    }

    public let descriptor: PFResourceDescriptor
    public let policy: Policy
    /// The maximum valid time gap in seconds. A nil value imposes no additional limit.
    public let maximumInterval: TimeInterval?

    public init(
        descriptor: PFResourceDescriptor,
        policy: Policy,
        maximumInterval: TimeInterval? = nil
    ) throws {
        if let maximumInterval, !maximumInterval.isFinite || maximumInterval <= 0 {
            throw PFError.recipe(.invalidParameters, "The history validity interval must be finite and positive.")
        }
        self.descriptor = descriptor
        self.policy = policy
        self.maximumInterval = maximumInterval
    }
}

// MARK: - Operation definitions

/// Compilation rules for one operation with any number of outputs, passes and independent history entries.
/// Only the expanded plan survives compilation. Frame parameters and Metal objects bind at runtime.
struct PFOperationDescriptor: Sendable {
    struct Input: Hashable, Sendable {
        let type: PFRecipeValueType
        let isOptional: Bool

        init(_ type: PFRecipeValueType, isOptional: Bool = false) {
            self.type = type
            self.isOptional = isOptional
        }
    }

    struct Output: Hashable, Sendable {
        let type: PFRecipeValueType
        /// The port to forward during bypass. A composite may forward its background and leave its mask without a bypass.
        let bypassInput: String?

        init(_ type: PFRecipeValueType, bypassInput: String? = nil) {
            self.type = type
            self.bypassInput = bypassInput
        }
    }

    /// Infer all outputs, transient resources and history together once the inputs are known.
    /// All three dictionaries use names local to this operation.
    struct Layout: Hashable, Sendable {
        let outputs: [String: PFResourceDescriptor]
        let temporaries: [String: PFResourceDescriptor]
        let history: [String: PFHistoryRequirement]

        init(
            outputs: [String: PFResourceDescriptor],
            temporaries: [String: PFResourceDescriptor] = [:],
            history: [String: PFHistoryRequirement] = [:]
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

    private let inferLayout: @Sendable ([String: PFResourceDescriptor]) throws -> Layout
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
        inferLayout: @escaping @Sendable (Parameters, [String: PFResourceDescriptor]) throws -> Layout,
        makePasses: @escaping @Sendable (Parameters, inout Expansion) throws -> Void
    ) throws {
        guard PFRenderRecipe.isValidName(typeID), PFRenderRecipe.isValidName(stepID) else {
            throw PFError.recipe(.invalidName, "Invalid operation type or instance path.", nodeIndex: nodeIndex, stepID: stepID)
        }
        guard version > 0 else {
            throw PFError.recipe(.unsupportedOperationVersion, "Operation version must be positive.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }
        guard nodeIndex >= 0, !outputs.isEmpty else {
            throw PFError.recipe(.invalidOperation, "Step indices must be nonnegative and each operation needs at least one output.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }
        for port in (Array(inputs.keys) + outputs.keys).sorted() where !PFRenderRecipe.isValidName(port) {
            throw PFError.recipe(.invalidPort, "Invalid operation port name.", nodeIndex: nodeIndex, stepID: stepID, port: port)
        }
        for (port, output) in outputs.sorted(by: { $0.key < $1.key }) {
            if let input = output.bypassInput, inputs[input]?.type != output.type {
                throw PFError.recipe(.invalidBypass, "Bypass input '\(input)' is missing or has the wrong type.",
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
            throw PFError.recipe(.invalidPort, "The operation does not declare this output.",
                                  nodeIndex: nodeIndex, stepID: stepID, port: output)
        }
        guard isBypassed else { return nil }
        guard let input = declaration.bypassInput else {
            throw PFError.recipe(.invalidBypass, "This output has no input to pass through.",
                                  nodeIndex: nodeIndex, stepID: stepID, port: output)
        }
        return input
    }

    /// Infers resources for downstream operations. Bypass retains only dependencies of the requested results.
    /// An active multi-output kernel still declares every write target even when only one result is consumed.
    func inferResources(
        inputs values: [String: PFOperationValue],
        requestedOutputs: Set<String>? = nil
    ) throws -> Expansion {
        let requested = requestedOutputs ?? Set(outputs.keys)
        guard !requested.isEmpty else {
            throw PFError.recipe(.invalidOperation, "Specify at least one output when expanding an operation.",
                                  nodeIndex: nodeIndex, stepID: stepID)
        }

        var forwarded: [String: PFOperationValue] = [:]
        var aliases: [String: PFOperationValue] = [:]
        for port in requested.sorted() {
            if let input = try bypassInput(for: port) {
                guard let value = values[input] else {
                    throw PFError.recipe(.invalidBypass, "Missing bypass input '\(input)'.",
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
        inputs: [String: PFOperationValue],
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

    private func validateInputs(_ values: [String: PFOperationValue]) throws {
        for (port, value) in values.sorted(by: { $0.key < $1.key }) {
            guard let input = inputs[port] else {
                throw PFError.recipe(.invalidPort, "The operation does not declare this input.", nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            guard value.type == input.type else {
                throw PFError.recipe(.typeMismatch, "Expected \(input.type.rawValue), received \(value.type.rawValue).",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
        }
        guard !isBypassed else { return }
        for (port, input) in inputs.sorted(by: { $0.key < $1.key }) where !input.isOptional && values[port] == nil {
            throw PFError.recipe(.missingInput, "Missing required operation input.", nodeIndex: nodeIndex, stepID: stepID, port: port)
        }
    }

    /// Adds step locations to uniform, resource and pass errors while preserving port and error details.
    private static func located(
        _ error: Error,
        nodeIndex: Int,
        stepID: String,
        fallback: PFError.PFRecipeErrorCode
    ) -> PFError {
        if case let PFError.recipe(code, message, index, id, port) = error {
            return .recipe(code, message, nodeIndex: index ?? nodeIndex, stepID: id ?? stepID, port: port)
        }
        return .recipe(fallback, error.localizedDescription, nodeIndex: nodeIndex, stepID: stepID)
    }
}

// MARK: - Internal pass expansion

extension PFOperationDescriptor {

    /// Expanded resources and execution order. Inputs retain upstream IDs. Other names are scoped by instance path and purpose.
    struct Expansion: Sendable {
        let stepID: String
        let nodeIndex: Int
        let inputs: [String: PFOperationValue]
        let history: [String: PFHistoryRequirement]
        private(set) var outputs: [String: PFOperationValue]
        private(set) var resources: [String: PFResourceDescriptor] = [:]
        private(set) var passes: [PFPassDescriptor] = []

        fileprivate init(
            operation: PFOperationDescriptor,
            inputs: [String: PFOperationValue],
            layout: Layout? = nil,
            aliases: [String: PFOperationValue] = [:]
        ) throws {
            self.stepID = operation.stepID
            self.nodeIndex = operation.nodeIndex
            self.inputs = inputs
            self.outputs = aliases
            self.history = layout?.history ?? [:]

            for (port, value) in inputs.sorted(by: { $0.key < $1.key }) {
                if let existing = resources[value.resourceID], existing != value.descriptor {
                    throw PFError.recipe(.typeMismatch, "Conflicting specifications for the same upstream resource.", port: port)
                }
                resources[value.resourceID] = value.descriptor
            }
            guard let layout else { return }

            if let extra = Set(layout.outputs.keys).subtracting(operation.outputs.keys).min() {
                throw PFError.recipe(.invalidPort, "Inferred an undeclared output.", port: extra)
            }
            for (port, declaration) in operation.outputs.sorted(by: { $0.key < $1.key }) {
                guard let descriptor = layout.outputs[port] else {
                    throw PFError.recipe(.outputNotFound, "Missing inferred output specification.", port: port)
                }
                let id = scopedID("output", port)
                do {
                    outputs[port] = try PFOperationValue(resourceID: id, descriptor: descriptor, type: declaration.type)
                } catch let PFError.recipe(code, message, _, _, _) {
                    throw PFError.recipe(code, message, port: port)
                }
                try declare(id, descriptor: descriptor)
            }
            for (name, descriptor) in layout.temporaries.sorted(by: { $0.key < $1.key }) {
                guard PFRenderRecipe.isValidName(name) else {
                    throw PFError.recipe(.invalidName, "Invalid temporary resource name.", port: name)
                }
                try declare(temporaryID(name), descriptor: descriptor)
            }
            for (name, requirement) in history.sorted(by: { $0.key < $1.key }) {
                guard PFRenderRecipe.isValidName(name) else {
                    throw PFError.recipe(.invalidName, "Invalid history state name.", port: name)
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
                throw PFError.recipe(.missingInput, "Bound input not found.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            return input.resourceID
        }

        func outputID(_ port: String = "output") throws -> String {
            guard let output = outputs[port] else {
                throw PFError.recipe(.outputNotFound, "Inferred output not found.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
            return output.resourceID
        }

        func temporaryID(_ name: String) -> String { scopedID("temporary", name) }
        func previousID(_ name: String) -> String { scopedID("previous", name) }
        func currentID(_ name: String) -> String { scopedID("current", name) }

        private mutating func declare(_ id: String, descriptor: PFResourceDescriptor) throws {
            guard resources[id] == nil else {
                throw PFError.recipe(.invalidOperation, "Duplicate declaration of logical resource '\(id)'.")
            }
            resources[id] = descriptor
        }

        /// Uses `PFPassDescriptor` to check shader indices, usage, dispatch ranges and blit bounds.
        mutating func addPass(
            _ name: String,
            kind: PFPassKind,
            bindings: [PFResourceBinding] = []
        ) throws {
            guard PFRenderRecipe.isValidName(name) else {
                throw PFError.recipe(.invalidName, "Invalid internal pass name.", nodeIndex: nodeIndex, stepID: stepID)
            }
            let pass = try PFPassDescriptor(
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
                    throw PFError.recipe(.invalidOperation, "Duplicate internal pass '\(pass.id)'.")
                }
                if let id = pass.writes.intersection(readOnly).min() {
                    throw PFError.recipe(.invalidOperation, "Pass '\(pass.id)' cannot overwrite input or history snapshot '\(id)'.")
                }
                if let id = pass.reads.subtracting(available).min() {
                    throw PFError.recipe(.missingInput, "Pass '\(pass.id)' reads resource '\(id)' before it is written.")
                }
                for case let .parameter(slot, _, length, alignment, _) in pass.bindings {
                    if let existing = layouts[slot], existing != (length, alignment) {
                        throw PFError.recipe(.typeMismatch, "Pass '\(pass.id)' uses a different layout for parameter slot \(slot) than an earlier pass.")
                    }
                    layouts[slot] = (length, alignment)
                }
                available.formUnion(pass.writes)
            }

            for (port, value) in outputs.sorted(by: { $0.key < $1.key }) where !available.contains(value.resourceID) {
                throw PFError.recipe(.outputNotFound, "No internal pass writes this output.", port: port)
            }
            for name in history.keys.sorted() where !available.contains(currentID(name)) {
                throw PFError.recipe(.outputNotFound, "No internal pass writes this frame's history state.", port: name)
            }
        }
    }
}

// MARK: - Built-in image operations

extension PFOperationDescriptor {
    static func image(
        _ step: PFRecipeCompiler.Step, kernel: String,
        layout: @escaping @Sendable (PFTextureDescriptor) throws -> Layout,
        passes: @escaping @Sendable (inout Expansion, PFTextureDescriptor) throws -> Void
    ) throws -> Self {
        try Self(typeID: kernel, version: step.version, stepID: step.id, nodeIndex: step.nodeIndex,
                 parameters: (), validate: { _ in }, inferLayout: { _, inputs in
            guard case .texture(let texture) = inputs["input"], texture.pixelFormat == .rgba16Float,
                  case .image(.linear, .premultiplied) = texture.content else {
                throw PFError.recipe(.typeMismatch, "This algorithm requires a linear working image with premultiplied alpha.", port: "input")
            }
            return try layout(PFTextureDescriptor(width: texture.width, height: texture.height))
        }, makePasses: { _, expansion in
            guard case .texture(let target) = expansion.outputs["output"]?.descriptor else {
                throw PFError.recipe(.outputNotFound, "Missing working image output.")
            }
            try passes(&expansion, target)
        })
    }
}

extension PFOperationDescriptor.Expansion {
    mutating func compute(
        _ name: String, kernel: String? = nil, dispatch: PFDispatchDescriptor,
        _ bindings: [PFResourceBinding]
    ) throws {
        try addPass(name, kind: .compute(kernel: kernel ?? name, dispatch: dispatch), bindings: bindings)
    }
}
