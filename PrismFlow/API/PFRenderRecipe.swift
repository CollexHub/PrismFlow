//
//  PFRenderRecipe.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import CoreGraphics

/// Places an external texture on the cropped canvas. Coordinates and dimensions are normalized from the top left.
public struct PFLayer: Codable, Equatable, Sendable {

    public var textureID: String

    public var maskID: String?

    public var rect: CGRect

    public var opacity: Float

    public init(
        textureID: String,
        maskID: String? = nil,
        rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        opacity: Float = 1.0
    ) {
        self.textureID = textureID
        self.maskID = maskID
        self.rect = rect
        self.opacity = opacity
    }

}

/// Implicit inputs follow array order. Explicit references identify a step instance and output port.
public struct PFRenderRecipe: Codable, Equatable, Sendable {

    public var effects: [PFFilterStep]

    public var crop: CGRect

    public var layers: [PFLayer]

    /// The result before layers. Defaults to the last step or the oriented, cropped canvas for an empty chain.
    public var primaryResult: PFRecipeInput?

    /// Named outputs may refer to intermediate results or select `.final` to include layers.
    public var outputs: [String: PFRecipeOutput]

    public init(
        effects: [PFFilterStep] = [],
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [PFLayer] = []
    ) {
        self.effects = effects
        self.crop = crop
        self.layers = layers
        self.primaryResult = nil
        self.outputs = [:]
    }

    public init(
        effects: [PFFilterStep] = [],
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [PFLayer] = [],
        primaryResult: PFRecipeInput?,
        outputs: [String: PFRecipeOutput] = [:]
    ) {
        self.effects = effects
        self.crop = crop
        self.layers = layers
        self.primaryResult = primaryResult
        self.outputs = outputs
    }

    var requiresRecipeCompiler: Bool {
        primaryResult != nil ||
        !outputs.isEmpty ||
        effects.contains(where: { $0.requiresRecipeCompiler })
    }

    public var enabledEffectCount: Int {
        effects.lazy.count { $0.isEnabled }
    }

    public var hasMultiOutputs: Bool {
        outputs.count > 1
    }

    public func effect(id: String) -> PFFilterStep? {
        return effects.first { $0.id == id }
    }

    public func index(of id: String) -> Int? {
        return effects.firstIndex { $0.id == id }
    }

    public func output(id: String) -> PFRecipeOutput? {
        return outputs[id]
    }

    /// A primary result takes precedence. Specify a name if several outputs exist without a primary result.
    public func selectedOutput(id: String? = nil) throws -> PFRecipeOutput {
        if let id {
            guard let output = outputs[id] else {
                throw PFError.recipe(.outputNotFound, "Recipe output not found.", port: id)
            }
            return output
        }
        if primaryResult != nil || outputs.isEmpty {
            return .final
        }
        if outputs.count == 1,
           let output = outputs.values.first {
            return output
        }
        throw PFError.recipe(.ambiguousOutput, "This recipe has multiple outputs. Specify an output name.")
    }

}

// MARK: - Building recipes

public extension PFRenderRecipe {

    /// Uses the image returned by the closure as the primary result, then composites layers in order.
    init(
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [PFLayer] = [],
        _ content: (PFRecipeBuilder.Image) throws -> PFRecipeBuilder.Image
    ) throws {
        let builder = PFRecipeBuilder(crop: crop, layers: layers)
        builder.primary(try content(builder.source))
        self = try builder.build()
    }

    /// Builds a recipe with named inputs, a primary result and multiple logical outputs.
    static func build(
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [PFLayer] = [],
        _ content: (PFRecipeBuilder) throws -> Void
    ) throws -> Self {
        let builder = PFRecipeBuilder(crop: crop, layers: layers)
        try content(builder)
        return try builder.build()
    }
}

// MARK: - Editing recipes

public extension PFRenderRecipe {

    /// Removes a step and reconnects implicit inputs in order. Remaining explicit references cause an error and leave the recipe intact.
    mutating func removeEffect(id: String) throws {
        try editEffect(id: id) { steps, index in
            steps.remove(at: index)
        }
    }

    /// Changes only the enabled flag and preserves all bindings.
    mutating func setEnabled(_ enabled: Bool, for id: String) throws {
        try editEffect(id: id) { steps, index in
            steps[index].isEnabled = enabled
        }
    }

    /// Rebinds the specified input port. The default is the standard filter port `input`.
    mutating func setInput(
        _ input: PFRecipeInput,
        for stepID: String,
        port: String = "input"
    ) throws {
        try editEffect(id: stepID) { steps, index in
            steps[index].inputs[port] = input
        }
    }

    private mutating func editEffect(
        id: String,
        _ change: (inout [PFFilterStep], Int) -> Void
    ) throws {
        guard let index = index(of: id) else {
            throw PFError.recipe(.stepNotFound, "Recipe step not found.", stepID: id)
        }
        guard effects.lastIndex(where: { $0.id == id }) == index else {
            throw PFError.recipe(.duplicateStepID, "Duplicate step IDs make the edit target ambiguous.",
                                  nodeIndex: index, stepID: id)
        }

        var candidate = self
        change(&candidate.effects, index)
        try candidate.validateReferences()
        self = candidate
    }
}

// MARK: - Subrecipes

extension PFRenderRecipe {

    /// Collects inputs in the current scope. Nested recipes contribute through their enclosing step's input map.
    var requiredInputNames: Set<String> {
        var names: Set<String> = []
        func collect(_ input: PFRecipeInput) {
            if case .input(let name) = input { names.insert(name) }
        }
        for step in effects {
            step.inputs.values.forEach(collect)
        }
        if let primaryResult { collect(primaryResult) }
        for case .value(let input) in outputs.values { collect(input) }
        return names
    }

    func replacingParameters(_ parameters: [String: PFFilterStep.PFKind]) throws -> Self {
        guard !parameters.isEmpty else { return self }
        var result = self
        var remaining = parameters
        for (index, step) in effects.enumerated() {
            guard let id = step.id, let replacement = remaining.removeValue(forKey: id) else {
                continue
            }
            guard step.kind.acceptsParameters(from: replacement) else {
                throw PFError.recipe(.invalidParameters, "A parameter override cannot change the operation type or custom filter ID.",
                                      nodeIndex: index, stepID: id)
            }
            result.effects[index].kind = replacement
        }
        if let missing = remaining.keys.min() {
            throw PFError.recipe(.stepNotFound, "Cannot find the step for the parameter override.", stepID: missing)
        }
        return result
    }
}

// MARK: - Reference validation

extension PFRenderRecipe {

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Validates a recipe after direct edits to `effects`. The compiler checks devices, resources and output specifications.
    public func validateReferences() throws {
        try validateReferences(ancestors: [])
    }

    private func validateReferences(ancestors: Set<String>) throws {
        // Collect all IDs first so reordering the array preserves references to later steps.
        var indices: [String: Int] = [:]
        for (index, step) in effects.enumerated() {
            guard step.supportsVersion else {
                throw PFError.recipe(.unsupportedOperationVersion, "Unsupported operation version \(step.version).",
                                      nodeIndex: index, stepID: step.id)
            }
            if let id = step.id {
                guard Self.isValidName(id) else {
                    throw PFError.recipe(.invalidName, "Invalid step ID.", nodeIndex: index, stepID: id)
                }
                if let first = indices.updateValue(index, forKey: id) {
                    throw PFError.recipe(.duplicateStepID, "Step ID duplicates effects[\(first)].",
                                          nodeIndex: index, stepID: id)
                }
            }
        }

        // The main canvas, named inputs, and static resources have no producer step. Only steps can use previous.
        func producer(
            of input: PFRecipeInput,
            port: String,
            before index: Int? = nil,
            expected: PFRecipeValueType? = nil
        ) throws -> Int? {
            let id = index.flatMap { effects[$0].id }
            switch input {
            case .source:
                return nil
            case .previous:
                guard let index else {
                    throw PFError.recipe(.invalidPort, "Outputs cannot reference previous.", port: port)
                }
                return index == 0 ? nil : index - 1
            case .input(let name), .resource(let name):
                guard Self.isValidName(name) else {
                    throw PFError.recipe(.invalidName, "Invalid input or resource name.",
                                          nodeIndex: index, stepID: id, port: port)
                }
                return nil
            case .result(let value):
                guard Self.isValidName(value.stepID), Self.isValidName(value.port) else {
                    throw PFError.recipe(.invalidName, "Invalid step ID or result port in reference.",
                                          nodeIndex: index, stepID: id, port: port)
                }
                guard let upstream = indices[value.stepID] else {
                    throw PFError.recipe(.stepNotFound, "Referenced step '\(value.stepID)' does not exist.",
                                          nodeIndex: index, stepID: id, port: port)
                }
                if let expected, expected != value.type {
                    throw PFError.recipe(.typeMismatch, "Expected \(expected.rawValue), received \(value.type.rawValue).",
                                          nodeIndex: index, stepID: id, port: port)
                }
                return upstream
            }
        }

        var dependents = [[Int]](repeating: [], count: effects.count)
        var pending = [Int](repeating: 0, count: effects.count)
        for (index, step) in effects.enumerated() {
            try validateOperation(step, index: index, ancestors: ancestors)
            let inputs = step.inputs.isEmpty ? ["input": PFRecipeInput.previous] : step.inputs
            for (port, input) in inputs {
                guard Self.isValidName(port) else {
                    throw PFError.recipe(.invalidName, "Invalid input port name.",
                                          nodeIndex: index, stepID: step.id, port: port)
                }
                let expected: PFRecipeValueType?
                if case .custom = step.kind { expected = nil }
                else { expected = port == "mask" ? .mask : .image }
                if let upstream = try producer(of: input, port: port, before: index, expected: expected) {
                    dependents[upstream].append(index)
                    pending[index] += 1
                }
            }

            // Check disabled bindings too, so removing a producer immediately reveals any broken references.
            if !step.isEnabled && step.bypassInput == nil {
                throw PFError.recipe(.invalidBypass, "This disabled step has no input to pass through.",
                                      nodeIndex: index, stepID: step.id)
            }
        }

        if let primaryResult {
            _ = try producer(of: primaryResult, port: "primaryResult", expected: .image)
        }
        for (name, output) in outputs {
            guard Self.isValidName(name) else {
                throw PFError.recipe(.invalidName, "Invalid output name.", port: name)
            }
            if case .value(let input) = output {
                _ = try producer(of: input, port: name)
            }
        }

        // Iteratively remove steps with no remaining dependencies to avoid recursion on long filter chains.
        var ready = pending.indices.filter { pending[$0] == 0 }
        while let index = ready.popLast() {
            for next in dependents[index] {
                pending[next] -= 1
                if pending[next] == 0 {
                    ready.append(next)
                }
            }
        }
        if let index = pending.firstIndex(where: { $0 > 0 }) {
            // An unresolved step may simply depend on a cycle. Trace its inputs back to the actual repeated instance.
            var positions: [Int: Int] = [:]
            var chain: [Int] = []
            var ports: [String] = []
            var cursor = index
            while positions[cursor] == nil {
                positions[cursor] = chain.count
                chain.append(cursor)
                let step = effects[cursor]
                let inputs = step.inputs.isEmpty ? ["input": PFRecipeInput.previous] : step.inputs
                for (port, input) in inputs.sorted(by: { $0.key < $1.key }) {
                    if let upstream = try producer(of: input, port: port, before: cursor), pending[upstream] > 0 {
                        ports.append(port)
                        cursor = upstream
                        break
                    }
                }
            }
            let start = positions[cursor] ?? 0
            let cycle = Array(chain.dropFirst(start)) + [cursor]
            let names = cycle.map { effects[$0].id ?? "effects[\($0)]" }
            throw PFError.recipe(.cyclicDependency, "Cyclic dependency \(names.joined(separator: " → "))",
                                  nodeIndex: cursor, stepID: effects[cursor].id, port: ports.dropFirst(start).first)
        }
    }

    private func validateOperation(_ step: PFFilterStep, index: Int, ancestors: Set<String>) throws {
        switch step.kind {
        case .custom:
            // Implementations can declare multiple named ports. The registry verifies them during dependency selection.
            break
        case .blend(_, let opacity):
            guard (0...1).contains(opacity) else {
                throw PFError.recipe(.invalidParameters, "Blend opacity must be in 0...1.", nodeIndex: index, stepID: step.id)
            }
            try validatePorts(of: step, index: index, required: ["background", "foreground"])
        case .composite(let uniform):
            guard uniform.isValid else {
                throw PFError.recipe(.invalidParameters, "Invalid composite rectangle or opacity.",
                                      nodeIndex: index, stepID: step.id)
            }
            try validatePorts(of: step, index: index, required: ["background", "foreground"], optional: ["mask"])

        case let .subrecipe(definitionID, body, output):
            guard Self.isValidName(definitionID) else {
                throw PFError.recipe(.invalidName, "Invalid subrecipe definition ID.", nodeIndex: index, stepID: step.id)
            }
            guard !ancestors.contains(definitionID) else {
                throw PFError.recipe(.recursiveSubrecipe, "Recursive reference to subrecipe '\(definitionID)'.",
                                      nodeIndex: index, stepID: step.id)
            }
            // Check each nested path separately so sibling instances can reuse the same definition.
            do {
                try body.validateReferences(ancestors: ancestors.union([definitionID]))
            } catch let error as PFError {
                throw error.inSubrecipe(step.id ?? "effects[\(index)]")
            }
            var required: Set<String> = ["input"]
            for name in body.requiredInputNames {
                required.insert("named.\(name)")
            }
            try validatePorts(of: step, index: index, required: required)

            let selected: PFRecipeOutput
            do {
                selected = try body.selectedOutput(id: output)
            } catch {
                throw PFError.recipe(output == nil ? .ambiguousOutput : .outputNotFound,
                                      "Cannot select a subrecipe output.", nodeIndex: index, stepID: step.id, port: output)
            }
            if case .value(.result(let value)) = selected, value.type != .image {
                throw PFError.recipe(.typeMismatch, "A subrecipe must return an image.",
                                      nodeIndex: index, stepID: step.id, port: output)
            }

        default:
            if let unexpected = step.inputs.keys.first(where: { $0 != "input" }) {
                throw PFError.recipe(.invalidPort, "Single-input filters accept only the input port.",
                                      nodeIndex: index, stepID: step.id, port: unexpected)
            }
        }
    }

    private func validatePorts(
        of step: PFFilterStep,
        index: Int,
        required: Set<String>,
        optional: Set<String> = []
    ) throws {
        let actual = Set(step.inputs.keys)
        if let missing = required.subtracting(actual).min() {
            throw PFError.recipe(.missingInput, "Missing required input.",
                                  nodeIndex: index, stepID: step.id, port: missing)
        }
        if let extra = actual.subtracting(required).subtracting(optional).min() {
            throw PFError.recipe(.invalidPort, "Undeclared input port.",
                                  nodeIndex: index, stepID: step.id, port: extra)
        }
    }
}

// MARK: - Recipe serialization

extension PFRenderRecipe {

    public static let currentSchemaVersion = 2

    private enum CodingKeys: String, CodingKey {
        case effects, crop, layers
        case schemaVersion, payload, primaryResult, outputs
    }

    /// Legacy recipes keep three top-level fields. Recipes with dependencies nest their data under `payload`.
    /// Older decoders reject archives without top-level `effects` so they cannot mistake a branch for a linear chain.
    public init(from decoder: Decoder) throws {
        let root = try decoder.container(keyedBy: CodingKeys.self)
        let versioned = root.contains(.schemaVersion)
        let fields: KeyedDecodingContainer<CodingKeys>
        if versioned {
            let version = try root.decode(Int.self, forKey: .schemaVersion)
            guard version == Self.currentSchemaVersion else {
                throw PFError.recipe(.unsupportedVersion, "Unsupported recipe archive version \(version).")
            }
            guard root.contains(.payload), !root.contains(.effects), !root.contains(.crop),
                  !root.contains(.layers), !root.contains(.primaryResult), !root.contains(.outputs) else {
                throw PFError.recipe(.invalidArchive, "Versioned recipe data must be stored entirely in payload.")
            }
            fields = try root.nestedContainer(keyedBy: CodingKeys.self, forKey: .payload)
        } else {
            guard !root.contains(.payload), !root.contains(.primaryResult), !root.contains(.outputs) else {
                throw PFError.recipe(.invalidArchive, "Explicit recipe is missing schemaVersion.")
            }
            fields = root
        }

        let steps = try fields.decode([PFFilterStep].self, forKey: .effects)
        if !versioned, let index = steps.firstIndex(where: { $0.requiresRecipeCompiler }) {
            throw PFError.recipe(.invalidArchive, "Legacy recipes cannot contain explicit step dependencies.",
                                  nodeIndex: index, stepID: steps[index].id)
        }
        self.init(
            effects: steps,
            crop: try fields.decode(CGRect.self, forKey: .crop),
            layers: try fields.decode([PFLayer].self, forKey: .layers),
            primaryResult: try fields.decodeIfPresent(PFRecipeInput.self, forKey: .primaryResult),
            outputs: versioned ? try fields.decode([String: PFRecipeOutput].self, forKey: .outputs) : [:]
        )
        try validateReferences()
    }

    public func encode(to encoder: Encoder) throws {
        try validateReferences()
        var root = encoder.container(keyedBy: CodingKeys.self)
        var fields: KeyedEncodingContainer<CodingKeys>
        if requiresRecipeCompiler {
            try root.encode(Self.currentSchemaVersion, forKey: .schemaVersion)
            fields = root.nestedContainer(keyedBy: CodingKeys.self, forKey: .payload)
            try fields.encodeIfPresent(primaryResult, forKey: .primaryResult)
            try fields.encode(outputs, forKey: .outputs)
        } else {
            fields = root
        }
        try fields.encode(effects, forKey: .effects)
        try fields.encode(crop, forKey: .crop)
        try fields.encode(layers, forKey: .layers)
    }
}
