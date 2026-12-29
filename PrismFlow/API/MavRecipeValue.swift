//
//  MavRecipeValue.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/20.
//

import Foundation

// Data type of a recipe result
public enum MavRecipeValueType: String, Codable, Hashable, Sendable {
    // Color image
    case image
    // Grayscale image
    case mask
    // Luminance image
    case luminance
    // Frame buffer
    case buffer
    // Structured analysis result
    case analysis
}

// Reference to a step output in a recipe
public struct MavRecipeValue: Codable, Hashable, Sendable {
    /// The instance ID of the producing step.
    public let stepID: String
    /// The name of the output port.
    public let port: String
    /// The result type expected by the consumer.
    public let type: MavRecipeValueType

    /// Creates a reference to a step result.
    ///
    /// - Parameters:
    ///   - stepID: The step instance ID in the recipe.
    ///   - port: The output port name. Defaults to `output`.
    ///   - type: The output data type. Defaults to a color image.
    public init(stepID: String, port: String = "output", type: MavRecipeValueType = .image) {
        self.stepID = stepID
        self.port = port
        self.type = type
    }
}
