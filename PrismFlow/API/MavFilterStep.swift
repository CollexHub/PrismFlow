//
//  MavFilterStep.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import CoreGraphics

/// The normalized foreground rectangle in the background, measured from the top left. The step stores references in `inputs`.
public struct MavCompositeUniform: Codable, Equatable, Sendable {
    public var rect: CGRect
    public var opacity: Float

    public init(
        rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        opacity: Float = 1
    ) {
        self.rect = rect
        self.opacity = opacity
    }

    var isValid: Bool {
        let width = Float(rect.width)
        let height = Float(rect.height)
        return Float(rect.origin.x).isFinite && Float(rect.origin.y).isFinite &&
            width.isFinite && height.isFinite && width > 0 && height > 0 &&
            (0...1).contains(opacity)
    }
}

/// One filter instance. Repeated uses of the same filter have independent parameters and enabled states.
public struct MavFilterStep: Codable, Equatable, Sendable {

    public enum MavKind: Codable, Equatable, Sendable {
        case exposure(Float)
        case llie(MavLLIEUniform)
        case hlc(MavHLCUniform)
        case blc(MavBLCUniform)
        case dcp(MavDCPUniform)
        case lut(String, Float)
        case custom(String, Data)
        case composite(MavCompositeUniform)
        case gaussianBlur(radius: Int)
        case blend(mode: MavBlendMode, opacity: Float)
        indirect case subrecipe(definitionID: String, body: MavRenderRecipe, output: String?)
    }

    /// Legacy linear steps may omit the ID. Explicit references follow the instance ID when a step moves.
    public var id: String?

    /// The operation version, independent of the recipe archive format.
    public var version: Int

    /// Inputs keyed by port name. An empty dictionary implicitly reads the previous step.
    public var inputs: [String: MavRecipeInput]

    public var kind: MavKind

    public var isEnabled: Bool

    public var isEnable: Bool {
        get { isEnabled }
        set { isEnabled = newValue }
    }

    public init(kind: MavKind, isEnabled: Bool = true) {
        self.kind = kind
        self.isEnabled = isEnabled
        self.id = nil
        self.version = 1
        self.inputs = [:]
    }

    public init(kind: MavKind, isEnable: Bool) {
        self.init(kind: kind, isEnabled: isEnable)
    }

    public init(
        id: String,
        kind: MavKind,
        inputs: [String: MavRecipeInput],
        version: Int = 1,
        isEnabled: Bool = true
    ) {
        self.id = id
        self.kind = kind
        self.inputs = inputs
        self.version = version
        self.isEnabled = isEnabled
    }

    public func identified(_ id: String, inputs: [String: MavRecipeInput]? = nil) -> Self {
        var copy = self
        copy.id = id
        if let inputs {
            copy.inputs = inputs
        }
        return copy
    }

    public func input(_ value: MavRecipeInput, for port: String = "input") -> Self {
        var copy = self
        copy.inputs[port] = value
        return copy
    }

    public func enabled(_ enabled: Bool) -> Self {
        var copy = self
        copy.isEnabled = enabled
        return copy
    }

    public func input(for port: String) -> MavRecipeInput? {
        return inputs[port]
    }

    /// Disabling a step preserves its bindings for reuse. Other multi-input layouts have no default bypass.
    var bypassInput: MavRecipeInput? {
        switch kind {
        case .subrecipe:
            return inputs["input"]
        case .composite, .blend:
            return inputs["background"]
        default:
            return inputs.isEmpty ? .previous : inputs["input"]
        }
    }

    var requiresRecipeCompiler: Bool {
        switch kind {
        case .composite, .subrecipe, .gaussianBlur, .blend:
            return true
        default:
            return id != nil || !inputs.isEmpty || version != 1
        }
    }

    private enum MavCodingKeys: String, CodingKey {
        case id
        case kind
        case isEnable
        case isEnabled
        case version
        case inputs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: MavCodingKeys.self)
        let index = decoder.codingPath.last?.intValue
        id = try values.decodeIfPresent(String.self, forKey: .id)
        let hasVersion = values.contains(.version)
        version = hasVersion ? try values.decode(Int.self, forKey: .version) : 1
        do {
            kind = try values.decode(MavKind.self, forKey: .kind)
        } catch let error as MavError {
            if let parent = id ?? index.map({ "effects[\($0)]" }) {
                throw error.inSubrecipe(parent)
            }
            throw error
        } catch {
            throw MavError.recipe(.invalidOperation, "Cannot decode the operation or its parameters. \(error.localizedDescription)",
                                  nodeIndex: index, stepID: id)
        }
        if values.contains(.isEnable) {
            isEnabled = try values.decode(Bool.self, forKey: .isEnable)
        } else {
            isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
        }
        inputs = values.contains(.inputs)
            ? try values.decode([String: MavRecipeInput].self, forKey: .inputs)
            : [:]
        guard supportsVersion else {
            throw MavError.recipe(.unsupportedOperationVersion, "Unsupported operation version \(version).", nodeIndex: index, stepID: id)
        }
        if requiresRecipeCompiler && !hasVersion {
            throw MavError.recipe(.unsupportedOperationVersion, "Explicit step is missing its operation version.",
                                  nodeIndex: index, stepID: id)
        }
    }

    var supportsVersion: Bool {
        if case .custom = kind { return version > 0 }
        return version == 1
    }

    public func encode(to encoder: Encoder) throws {
        guard supportsVersion else {
            throw MavError.recipe(.unsupportedOperationVersion, "Unsupported operation version \(version).",
                                  nodeIndex: encoder.codingPath.last?.intValue, stepID: id)
        }
        var values = encoder.container(keyedBy: MavCodingKeys.self)
        try values.encode(kind, forKey: .kind)
        try values.encode(isEnabled, forKey: .isEnable)
        try values.encodeIfPresent(id, forKey: .id)
        if requiresRecipeCompiler {
            try values.encode(version, forKey: .version)
        }
        if !inputs.isEmpty {
            try values.encode(inputs, forKey: .inputs)
        }
    }

}

extension MavFilterStep {

    public static func exposure(ev: Float) -> Self {
        Self(kind: .exposure(ev))
    }

    /// Applies gamma correction to linear luminance in low light, using SDK defaults for omitted parameters.
    public static func llie(_ uniform: MavLLIEUniform = .init()) -> Self {
        Self(kind: .llie(uniform))
    }

    /// Compresses local highlights based on neighborhood luminance and highlight coverage.
    public static func hlc(_ uniform: MavHLCUniform = .init()) -> Self {
        Self(kind: .hlc(uniform))
    }

    /// Compensates for backlighting using the luminance difference between an elliptical subject and its surroundings.
    public static func blc(_ uniform: MavBLCUniform = .init()) -> Self {
        Self(kind: .blc(uniform))
    }

    /// Estimates atmospheric light and transmission with the dark channel prior, then refines transmission using source luminance.
    public static func dcp(_ uniform: MavDCPUniform = .init()) -> Self {
        Self(kind: .dcp(uniform))
    }

    public static func lut(id: String, intensity: Float = 1) -> Self {
        Self(kind: .lut(id, intensity))
    }

    /// Compositing requires background and foreground inputs and accepts an optional mask.
    public static func composite(_ uniform: MavCompositeUniform = .init()) -> Self {
        Self(kind: .composite(uniform))
    }

    public static func custom<MavFilter: MavCustomFilter>(_ type: MavFilter.Type, parameters: MavFilter.MavParameters) throws -> Self {
        do {
            let data = try JSONEncoder().encode(parameters)
            return Self(kind: .custom(type.id, data))
        } catch {
            throw MavError.render("Cannot encode parameters for filter \(type.id). \(error.localizedDescription)")
        }
    }

}

extension MavFilterStep.MavKind {

    /// Subrecipe overrides preserve operation types, custom filter IDs and port bindings.
    func acceptsParameters(from replacement: Self) -> Bool {
        switch (self, replacement) {
        case (.exposure, .exposure), (.llie, .llie), (.hlc, .hlc),
             (.blc, .blc), (.dcp, .dcp), (.lut, .lut), (.composite, .composite),
             (.gaussianBlur, .gaussianBlur), (.blend, .blend):
            return true
        case let (.custom(id, _), .custom(newID, _)):
            return id == newID
        default:
            return false
        }
    }
}
