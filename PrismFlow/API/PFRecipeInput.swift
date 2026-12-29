//
//  PFRecipeInput.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/20.
//

import Foundation

// Input source for a recipe step
public enum PFRecipeInput: Codable, Hashable, Sendable {
    // Primary input
    case source
    // Previous step
    case previous
    // Named input
    case input(String)
    // Result of a specific recipe step
    case result(PFRecipeValue)
    // Static resource
    case resource(String)
}

public extension PFRecipeInput {

    // Reference the image output of a specific step.
    static func image(stepID: String, port: String = "output") -> Self {
        return .result(
            PFRecipeValue(
                stepID: stepID,
                port: port,
                type: .image
            )
        )
    }

    // Reference the mask output of a specific step.
    static func mask(stepID: String, port: String = "mask") -> Self {
        return .result(
            PFRecipeValue(
                stepID: stepID,
                port: port,
                type: .mask
            )
        )
    }

    // Reference the luminance output of a specific step.
    static func luminance(stepID: String, port: String = "output") -> Self {
        return .result(
            PFRecipeValue(
                stepID: stepID,
                port: port,
                type: .luminance
            )
        )
    }

}
