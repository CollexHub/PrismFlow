//
//  MavRecipeBuilder.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Foundation
import CoreGraphics

// MARK: - Recipe Builder

/// Records a recipe serially without allocating GPU resources.
public final class MavRecipeBuilder {

    /// A temporary image handle. Only its reference survives in the recipe.
    public struct Image {
        fileprivate let owner: MavRecipeBuilder
        fileprivate let reference: MavRecipeInput

        fileprivate init(owner: MavRecipeBuilder, reference: MavRecipeInput) {
            self.owner = owner
            self.reference = reference
        }
    }

    private var recipe: MavRenderRecipe
    private var usedStepIDs: Set<String> = []
    private var nextStepNumber = 1
    private var firstError: MavError?

    public init(
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [MavLayer] = []
    ) {
        self.recipe = MavRenderRecipe(
            crop: crop,
            layers: layers
        )
    }

    // MARK: - Inputs

    /// The main canvas after orientation correction and cropping.
    public var source: Image {
        Image(owner: self, reference: .source)
    }

    public func input(_ name: String) -> Image {
        guard MavRenderRecipe.isValidName(name) else {
            return record(.recipe(.invalidName, "Input names must be nonempty and have no leading or trailing whitespace.", port: name))
        }
        return Image(owner: self, reference: .input(name))
    }

    // MARK: - Steps

    /// Applies a filter with unbound inputs, keeping its explicit instance ID and enabled state.
    public func apply(_ step: MavFilterStep, to image: Image) -> Image {
        append(step, bindings: ["input": image])
    }

    fileprivate func append(_ step: MavFilterStep, bindings: [String: Image]) -> Image {
        guard firstError == nil else { return source }
        let index = recipe.effects.count
        let id = step.id ?? makeStepID()
        guard step.inputs.isEmpty else {
            return record(.recipe(.invalidPort, "The builder cannot override an input that is already bound.",
                                  nodeIndex: index, stepID: id))
        }
        guard MavRenderRecipe.isValidName(id) else {
            return record(.recipe(.invalidName, "Invalid step ID.", nodeIndex: index, stepID: id))
        }
        for (port, image) in bindings where image.owner !== self {
            return record(.recipe(.crossBuilderReference, "Input belongs to another builder.",
                                  nodeIndex: index, stepID: id, port: port))
        }
        guard usedStepIDs.insert(id).inserted else {
            return record(.recipe(.duplicateStepID, "Duplicate step ID.", nodeIndex: index, stepID: id))
        }

        recipe.effects.append(step.identified(id, inputs: bindings.mapValues(\.reference)))
        return Image(owner: self, reference: .image(stepID: id))
    }

    fileprivate func makeStepID() -> String {
        while true {
            let id = "step_\(nextStepNumber)"
            nextStepNumber += 1
            if !usedStepIDs.contains(id) { return id }
        }
    }

    // MARK: - Outputs

    /// Layers are composited over the primary result before delivery.
    public func primary(_ image: Image) {
        guard image.owner === self else {
            record(.recipe(.crossBuilderReference, "Primary result belongs to another builder.", port: "primaryResult"))
            return
        }
        recipe.primaryResult = image.reference
    }

    /// Exports an intermediate result directly, skipping additional layers.
    public func output(_ image: Image, id: String) {
        guard image.owner === self else {
            record(.recipe(.crossBuilderReference, "Output belongs to another builder.", port: id))
            return
        }
        registerOutput(.value(image.reference), id: id)
    }

    public func outputFinal(id: String) {
        registerOutput(.final, id: id)
    }

    private func registerOutput(_ output: MavRecipeOutput, id: String) {
        guard MavRenderRecipe.isValidName(id) else {
            record(.recipe(.invalidName, "Invalid output name.", port: id))
            return
        }
        guard recipe.outputs[id] == nil else {
            record(.recipe(.duplicateOutput, "Duplicate output name.", port: id))
            return
        }
        recipe.outputs[id] = output
    }

    /// Returns an independent value snapshot and throws the first error encountered while building the chain.
    public func build() throws -> MavRenderRecipe {
        do {
            if let firstError { throw firstError }
            try recipe.validateReferences()
            MavLog.debug(Self.self, "Built recipe with \(recipe.effects.count) steps and \(recipe.outputs.count) named outputs.")
            return recipe
        } catch {
            MavLog.error(Self.self, "Failed to build recipe.", error: error)
            throw error
        }
    }

    @discardableResult
    fileprivate func record(_ error: MavError) -> Image {
        if firstError == nil { firstError = error }
        // This placeholder only completes the chain. A failed builder cannot produce a recipe.
        return source
    }
}

// MARK: - Image processing

public extension MavRecipeBuilder.Image {

    func applying(_ step: MavFilterStep) -> Self {
        owner.apply(step, to: self)
    }

    func exposure(ev: Float) -> Self {
        applying(.exposure(ev: ev))
    }

    func llie(_ uniform: MavLLIEUniform = .init()) -> Self {
        applying(.llie(uniform))
    }

    func hlc(_ uniform: MavHLCUniform = .init()) -> Self {
        applying(.hlc(uniform))
    }

    func blc(_ uniform: MavBLCUniform = .init()) -> Self {
        applying(.blc(uniform))
    }

    func dcp(_ uniform: MavDCPUniform = .init()) -> Self {
        applying(.dcp(uniform))
    }

    func lut(id: String, intensity: Float = 1) -> Self {
        applying(.lut(id: id, intensity: intensity))
    }

    func custom<Filter: MavCustomFilter>(
        _ type: Filter.Type,
        parameters: Filter.MavParameters
    ) throws -> Self {
        applying(try MavFilterStep.custom(type, parameters: parameters))
    }

    /// Composites a foreground over this canvas. The host may register a mask by resource ID.
    func composite(
        _ foreground: Self,
        rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        opacity: Float = 1,
        maskID: String? = nil
    ) -> Self {
        var bindings = ["background": self, "foreground": foreground]
        if let maskID {
            bindings["mask"] = Self(owner: owner, reference: .resource(maskID))
        }
        let uniform = MavCompositeUniform(rect: rect, opacity: opacity)
        return owner.append(.composite(uniform), bindings: bindings)
    }

    /// Each invocation captures its own parameters. Compilation expands it by instance path.
    /// Map `inputs` by subrecipe input name and override `parameters` by step ID within that subrecipe.
    func applying(
        _ recipe: MavRenderRecipe,
        definitionID: String,
        instanceID: String? = nil,
        inputs: [String: Self] = [:],
        parameters: [String: MavFilterStep.MavKind] = [:],
        output: String? = nil
    ) -> Self {
        // Parameter overrides can fail, so establish the instance path before entering the subrecipe.
        let callID = instanceID ?? owner.makeStepID()
        var bindings = ["input": self]
        for (name, image) in inputs {
            bindings["named.\(name)"] = image
        }
        do {
            let body = try recipe.replacingParameters(parameters)
            let kind = MavFilterStep.MavKind.subrecipe(definitionID: definitionID, body: body, output: output)
            return owner.append(MavFilterStep(kind: kind).identified(callID), bindings: bindings)
        } catch let error as MavError {
            return owner.record(error.inSubrecipe(callID))
        } catch {
            return owner.record(.recipe(.invalidParameters, error.localizedDescription, stepID: callID))
        }
    }
}

public extension MavRecipeBuilder.Image {
    func gaussianBlur(radius: Int) -> Self {
        applying(.gaussianBlur(radius: radius))
    }

    func blend(_ foreground: Self, mode: MavBlendMode = .normal, opacity: Float = 1) -> Self {
        owner.append(.blend(mode: mode, opacity: opacity), bindings: ["background": self, "foreground": foreground])
    }
}
