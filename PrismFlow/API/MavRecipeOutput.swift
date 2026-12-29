//
//  MavRecipeOutput.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/20.
//

import Foundation

// A logical output the recipe can deliver
public enum MavRecipeOutput: Codable, Equatable, Sendable {
    // Final canvas after compositing all layers over the primary result
    case final
    // A specific input or step result
    case value(MavRecipeInput)
}
