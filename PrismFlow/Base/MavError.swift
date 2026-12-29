//
//  MavError.swift
//  PrismFlow
//  Created by Zhong Yu on 2026/11/21.
//

import Foundation
import Metal

/// Device, command buffer, shader, pipeline and texture errors in PrismFlow.
public enum MavError: LocalizedError {

    // MARK: - Metal Context

    case render(String)
    case offscreenCapacityExceeded(limit: Int)
    case unsupportedInput(String)
    case inputTextureDeviceMismatch
    case gpuExecutionFailed(underlying: (any Error)?)
    case deviceUnavailable
    case commandQueueCreationFailed
    case commandBufferCreationFailed
    case libraryLoadingFailed(bundleURL: URL, underlying: any Error)

    // MARK: - Shader Function

    case functionNotFound(String)
    case expectedKernel(String)
    case expectedVertex(String)
    case expectedFragment(String)

    // MARK: - Pipeline State

    case computePipelineCreationFailed(
        functionName: String,
        underlying: any Error
    )

    case renderPipelineCreationFailed(
        vertex: String,
        fragment: String,
        underlying: any Error
    )

    // MARK: - Texture Pool

    case commandBufferDeviceMismatch
    case commandBufferAlreadyCommitted

    case invalidTextureSize(
        width: Int,
        height: Int,
        limit: Int
    )

    case unsupportedTextureConfiguration(
        pixelFormat: MTLPixelFormat,
        usage: MTLTextureUsage,
        storageMode: MTLStorageMode
    )

    case textureAllocationFailed(
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat
    )

    // MARK: - Render Resource Store

    case invalidRenderResource(id: String, reason: String)
    case renderResourceDeviceMismatch(id: String)
    case renderResourceNotFound(kind: String, id: String)

    // MARK: - Filter Registry

    case invalidFilterID(String)
    case duplicateFilterID(String)
    case filterInitializationFailed(id: String, underlying: any Error)
    case filterPipelineDeviceMismatch(id: String)
    case filterNotRegistered(id: String, nodeIndex: Int)
    case filterParametersInvalid(id: String, nodeIndex: Int, underlying: any Error)
    case filterBindingFailed(id: String, nodeIndex: Int, underlying: any Error)

    // MARK: - Recipe

    /// Errors in recipe construction, editing and dependency validation.
    public enum MavRecipeErrorCode: String, Sendable {

        /// The name is empty or contains surrounding whitespace.
        case invalidName

        /// Two recipe steps share an ID.
        case duplicateStepID

        /// Two recipe outputs share a name.
        case duplicateOutput

        /// The requested step does not exist.
        case stepNotFound

        /// The requested input does not exist.
        case inputNotFound

        /// The requested output does not exist.
        case outputNotFound

        /// An input or output port is invalid.
        case invalidPort

        /// A required input is missing.
        case missingInput

        /// Input and output data types do not match.
        case typeMismatch

        /// The referenced result belongs to another builder.
        case crossBuilderReference

        /// The recipe contains a dependency cycle.
        case cyclicDependency

        /// A disabled step has no valid pass-through input.
        case invalidBypass

        /// A recipe parameter is invalid.
        case invalidParameters

        /// This recipe version is unsupported.
        case unsupportedVersion

        /// A step uses an unsupported operation version.
        case unsupportedOperationVersion

        /// The archive structure is invalid.
        case invalidArchive

        /// The operation or its parameter schema is unknown.
        case invalidOperation

        /// Multiple outputs have no default result.
        case ambiguousOutput

        /// A subrecipe recursively references its definition along one nesting path.
        case recursiveSubrecipe

        /// The current linear pipeline cannot execute this recipe.
        case compilerRequired
    }

    /// An error associated with a recipe.
    ///
    /// - Parameters:
    ///   - code: The error category.
    ///   - message: A detailed description.
    ///   - nodeIndex: The original index in `effects`.
    ///   - stepID: The step instance ID, including the outer path for a nested instance.
    ///   - port: The input or output port that triggered the error.
    case recipe(
        _ code: MavRecipeErrorCode,
        _ message: String,
        nodeIndex: Int? = nil,
        stepID: String? = nil,
        port: String? = nil
    )

    // MARK: - LocalizedError

    public var errorDescription: String? {
        switch self {
        case let .render(message), let .unsupportedInput(message): return message
        case let .offscreenCapacityExceeded(limit):
            return "This renderer already has \(limit) offscreen jobs. Wait for one to finish before submitting another."
        case .inputTextureDeviceMismatch: return "The input texture and renderer belong to different devices."
        case let .gpuExecutionFailed(cause): return cause?.localizedDescription ?? "GPU execution failed."
        case .deviceUnavailable:
            return "No Metal device is available."

        case .commandQueueCreationFailed:
            return "Failed to create a Metal command queue."

        case .commandBufferCreationFailed:
            return "Failed to create a Metal command buffer."

        case let .libraryLoadingFailed(bundleURL, underlying):
            return "Failed to load the default Metal library from \(bundleURL.path). \(underlying.localizedDescription)"

        case let .functionNotFound(name):
            return "Metal function '\(name)' was not found in the library."

        case let .expectedKernel(name):
            return "Metal function '\(name)' must be a kernel for this compute pipeline."

        case let .expectedVertex(name):
            return "'\(name)' must be a Metal vertex function."

        case let .expectedFragment(name):
            return "'\(name)' must be a Metal fragment function."

        case let .computePipelineCreationFailed(name, underlying):
            return "Failed to create the compute pipeline for '\(name)'. \(underlying.localizedDescription)"

        case let .renderPipelineCreationFailed(vertex, fragment, underlying):
            return "Failed to create a render pipeline with vertex function '\(vertex)' and fragment function '\(fragment)'. \(underlying.localizedDescription)"

        case .commandBufferDeviceMismatch:
            return "The command buffer and texture pool belong to different Metal devices."

        case .commandBufferAlreadyCommitted:
            return "The command buffer has already been committed. Request temporary textures before committing."

        case let .invalidTextureSize(width, height, limit):
            return "Invalid temporary texture dimensions \(width) × \(height). Width and height must both be in 1...\(limit)."

        case let .unsupportedTextureConfiguration(format, usage, storage):
            return "Unsupported texture pool configuration (pixelFormat=\(format.rawValue), usage=\(usage.rawValue), storageMode=\(storage.rawValue))."

        case let .textureAllocationFailed(width, height, format):
            return "Cannot allocate a \(width) × \(height) temporary texture with pixelFormat=\(format.rawValue)."

        case let .invalidRenderResource(id, reason):
            return "Invalid render resource '\(id)'. \(reason)"

        case let .renderResourceDeviceMismatch(id):
            return "Render resource '\(id)' and the resource store belong to different Metal devices."

        case let .renderResourceNotFound(kind, id):
            return "Cannot find \(kind) resource '\(id)'."

        case let .invalidFilterID(id):
            return "Invalid filter ID '\(id)'. IDs must be nonempty and have no leading or trailing whitespace."

        case let .duplicateFilterID(id):
            return "Filter '\(id)' is already registered or registration is in progress."

        case let .filterInitializationFailed(id, underlying):
            return "Failed to initialize filter '\(id)'. \(underlying.localizedDescription)"

        case let .filterPipelineDeviceMismatch(id):
            return "The compute pipeline for filter '\(id)' and the renderer belong to different Metal devices."

        case let .filterNotRegistered(id, index):
            return "Recipe step [\(index)] references filter '\(id)' before registration has completed."

        case let .filterParametersInvalid(id, index, underlying):
            return "Recipe step [\(index)] could not decode parameters for filter '\(id)'. \(underlying.localizedDescription)"

        case let .filterBindingFailed(id, index, underlying):
            return "Recipe step [\(index)] could not bind filter '\(id)'. \(underlying.localizedDescription)"

        case let .recipe(code, message, nodeIndex, stepID, port):

            var details: [String] = []

            if let nodeIndex {
                details.append("effects[\(nodeIndex)]")
            }

            if let stepID {
                details.append("stepID=\(String(reflecting: stepID))")
            }

            if let port {
                details.append("port=\(String(reflecting: port))")
            }

            let prefix = "Recipe error [\(code.rawValue)]"

            if details.isEmpty {
                return "\(prefix) \(message)"
            }

            return "\(prefix) \(message) (\(details.joined(separator: ", ")))"
        }
    }
}

extension MavError {

    /// Nested indices refer to the inner effects array. Use the instance path to identify the invocation.
    func inSubrecipe(_ instanceID: String) -> MavError {
        guard case let .recipe(code, message, index, id, port) = self else {
            return self
        }
        let path = id.map { "\(instanceID)/\($0)" } ?? instanceID
        return .recipe(code, message, nodeIndex: index, stepID: path, port: port)
    }
}
