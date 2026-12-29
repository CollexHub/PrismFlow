//
//  PFRecipeBuilder.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Foundation
import CoreGraphics

// MARK: - Recipe Builder

/// Records a recipe serially without allocating GPU resources.
public final class PFRecipeBuilder {

    /// A temporary image handle. Only its reference survives in the recipe.
    public struct Image {
        fileprivate let owner: PFRecipeBuilder
        fileprivate let reference: PFRecipeInput

        fileprivate init(owner: PFRecipeBuilder, reference: PFRecipeInput) {
            self.owner = owner
            self.reference = reference
        }
    }

    private var recipe: PFRenderRecipe
    private var usedStepIDs: Set<String> = []
    private var nextStepNumber = 1
    private var firstError: PFError?

    public init(
        crop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        layers: [PFLayer] = []
    ) {
        self.recipe = PFRenderRecipe(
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
        guard PFRenderRecipe.isValidName(name) else {
            return record(.recipe(.invalidName, "Input names must be nonempty and have no leading or trailing whitespace.", port: name))
        }
        return Image(owner: self, reference: .input(name))
    }

    // MARK: - Steps

    /// Applies a filter with unbound inputs, keeping its explicit instance ID and enabled state.
    public func apply(_ step: PFFilterStep, to image: Image) -> Image {
        append(step, bindings: ["input": image])
    }

    fileprivate func append(_ step: PFFilterStep, bindings: [String: Image]) -> Image {
        guard firstError == nil else { return source }
        let index = recipe.effects.count
        let id = step.id ?? makeStepID()
        guard step.inputs.isEmpty else {
            return record(.recipe(.invalidPort, "The builder cannot override an input that is already bound.",
                                  nodeIndex: index, stepID: id))
        }
        guard PFRenderRecipe.isValidName(id) else {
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

    private func registerOutput(_ output: PFRecipeOutput, id: String) {
        guard PFRenderRecipe.isValidName(id) else {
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
    public func build() throws -> PFRenderRecipe {
        do {
            if let firstError { throw firstError }
            try recipe.validateReferences()
            PFLog.debug(Self.self, "Built recipe with \(recipe.effects.count) steps and \(recipe.outputs.count) named outputs.")
            return recipe
        } catch {
            PFLog.error(Self.self, "Failed to build recipe.", error: error)
            throw error
        }
    }

    @discardableResult
    fileprivate func record(_ error: PFError) -> Image {
        if firstError == nil { firstError = error }
        // This placeholder only completes the chain. A failed builder cannot produce a recipe.
        return source
    }
}

// MARK: - Image processing

public extension PFRecipeBuilder.Image {

    func applying(_ step: PFFilterStep) -> Self {
        owner.apply(step, to: self)
    }

    func exposure(ev: Float) -> Self {
        applying(.exposure(ev: ev))
    }

    func llie(_ uniform: PFLLIEUniform = .init()) -> Self {
        applying(.llie(uniform))
    }

    func hlc(_ uniform: PFHLCUniform = .init()) -> Self {
        applying(.hlc(uniform))
    }

    func blc(_ uniform: PFBLCUniform = .init()) -> Self {
        applying(.blc(uniform))
    }

    func dcp(_ uniform: PFDCPUniform = .init()) -> Self {
        applying(.dcp(uniform))
    }

    func lut(id: String, intensity: Float = 1) -> Self {
        applying(.lut(id: id, intensity: intensity))
    }

    func custom<Filter: PFCustomFilter>(
        _ type: Filter.Type,
        parameters: Filter.PFParameters
    ) throws -> Self {
        applying(try PFFilterStep.custom(type, parameters: parameters))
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
        let uniform = PFCompositeUniform(rect: rect, opacity: opacity)
        return owner.append(.composite(uniform), bindings: bindings)
    }

    /// Each invocation captures its own parameters. Compilation expands it by instance path.
    /// Map `inputs` by subrecipe input name and override `parameters` by step ID within that subrecipe.
    func applying(
        _ recipe: PFRenderRecipe,
        definitionID: String,
        instanceID: String? = nil,
        inputs: [String: Self] = [:],
        parameters: [String: PFFilterStep.PFKind] = [:],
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
            let kind = PFFilterStep.PFKind.subrecipe(definitionID: definitionID, body: body, output: output)
            return owner.append(PFFilterStep(kind: kind).identified(callID), bindings: bindings)
        } catch let error as PFError {
            return owner.record(error.inSubrecipe(callID))
        } catch {
            return owner.record(.recipe(.invalidParameters, error.localizedDescription, stepID: callID))
        }
    }
}

public extension PFRecipeBuilder.Image {
    func gaussianBlur(radius: Int) -> Self {
        applying(.gaussianBlur(radius: radius))
    }

    func blend(_ foreground: Self, mode: PFBlendMode = .normal, opacity: Float = 1) -> Self {
        owner.append(.blend(mode: mode, opacity: opacity), bindings: ["background": self, "foreground": foreground])
    }
}
