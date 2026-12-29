//
//  MavCustomFilter.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/11/22.
//

import Foundation
import Metal

/// A single-input, single-output compute filter supplied by the host or a separate module.
public protocol MavCustomFilter {

    /// The SDK encodes the parameters when saving a recipe and decodes them before rendering. Prefer a value type.
    associatedtype MavParameters: Codable & Sendable

    /// A stable identifier for this filter.
    static var id: String { get }

    /// Build the pipeline and read-only resources on the device supplied by the renderer.
    init(device: any MTLDevice) throws

    /// The compute pipeline for this filter.
    var pipeline: any MTLComputePipelineState { get }

    /// Bind parameters and auxiliary resources synchronously.
    ///
    /// The pipeline has already bound the input at texture(0) and the output at texture(1).
    /// Use buffer(0) and subsequent slots for parameters. Auxiliary textures start at texture(2).
    func bind(
        _ parameters: MavParameters,
        to encoder: any MTLComputeCommandEncoder
    ) throws

}
