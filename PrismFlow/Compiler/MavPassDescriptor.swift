//
//  MavPassDescriptor.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Metal

// MARK: - Execution modes

/// A logical compute grid. The encoder checks device and pipeline limits.
public enum MavDispatchDescriptor: Hashable, Sendable {
    /// A pixel grid with explicit thread counts for width and height, independent of output indices.
    case image2D(width: Int, height: Int)

    /// Full one-dimensional threadgroups. Inactive lanes still participate in reduction barriers.
    /// For example, 257 elements at 256 threads per group require two complete groups.
    case threadgroups1D(groups: Int, threadsPerGroup: Int)

    /// One thread, as used to derive a DCP threshold from the histogram.
    case singleThread
}

/// Copies the entire 2D texture plane. Buffer offsets, lengths and row strides are in bytes.
enum MavBlitCopyLayout: Hashable, Sendable {
    case texture
    case buffer(sourceOffset: Int = 0, destinationOffset: Int = 0, length: Int)
    case bufferToTexture(offset: Int = 0, bytesPerRow: Int)
    case textureToBuffer(offset: Int = 0, bytesPerRow: Int)
}

/// A pass performs one dispatch, draw, copy or fill. Only compute passes take dispatch parameters.
enum MavPassKind: Hashable, Sendable {
    case compute(kernel: String, dispatch: MavDispatchDescriptor)

    /// Draws the preview's full-screen triangle and stores its result in color attachment zero.
    case render(vertex: String, fragment: String, target: String)

    /// Blits reference logical resources directly without using shader texture or buffer indices.
    case blitCopy(source: String, destination: String, layout: MavBlitCopyLayout)
    case blitFill(buffer: String, offset: Int = 0, length: Int, value: UInt8 = 0)
}

// MARK: - Shader bindings

enum MavShaderStage: Hashable, Sendable {
    case compute
    case vertex
    case fragment
}

public enum MavResourceAccess: Hashable, Sendable {
    case read
    case write
    /// Reads and writes a resource through one binding, as in the DCP histogram buffer.
    case readWrite
}

/// The name identifies a logical resource and the index matches the Metal function signature.
/// Read-only slots may alias. For example, single-plane decoding binds the same resource at texture(0) and texture(2).
enum MavResourceBinding: Hashable, Sendable {
    case texture(String, index: Int, access: MavResourceAccess, stage: MavShaderStage = .compute)
    case buffer(String, index: Int, access: MavResourceAccess, offset: Int = 0, stage: MavShaderStage = .compute)

    /// The slot identifies a frame parameter snapshot. Length and alignment specify the block's byte layout.
    /// Constants and ordinary buffers share a stage's buffer indices. Parameter values live outside the plan.
    case parameter(slot: Int, index: Int, length: Int, alignment: Int, stage: MavShaderStage = .compute)
}

// MARK: - Pass descriptors

/// One compiled GPU operation. Different passes can call the same kernel with separate parameter slots.
///
/// For example, mav_dcp_statsx reads textures 0 and 2, writes textures 1 and 3
/// and reads constants from buffer 0. The mav_dcp_threshold kernel only accesses buffer 1.
struct MavPassDescriptor: Hashable, Sendable {
    /// The compiler checks pass ID uniqueness across the complete plan.
    let id: String
    /// The recipe instance path and original effects index. Automatic conversions may omit both.
    let stepID: String?
    let nodeIndex: Int?
    let kind: MavPassKind
    let bindings: [MavResourceBinding]

    /// Derived from bindings, color attachments and blits. Read-write bindings contribute to both sets.
    let reads: Set<String>
    let writes: Set<String>

    /// Resources validate the logical layout. Later stages provide physical slots, GPU objects and frame parameters.
    init(
        id: String,
        stepID: String? = nil,
        nodeIndex: Int? = nil,
        kind: MavPassKind,
        bindings: [MavResourceBinding] = [],
        resources: [String: MavResourceDescriptor]
    ) throws {
        var validator = Validator(id: id, stepID: stepID, nodeIndex: nodeIndex, resources: resources)
        try validator.validate(kind, bindings: bindings)

        self.id = id
        self.stepID = stepID
        self.nodeIndex = nodeIndex
        self.kind = kind
        self.bindings = bindings
        self.reads = validator.reads
        self.writes = validator.writes
    }
}

// MARK: - Compile-time validation

private extension MavPassDescriptor {

    /// Local to pass construction. Each shader stage numbers its texture and buffer slots separately.
    struct Validator {
        let id: String
        let stepID: String?
        let nodeIndex: Int?
        let resources: [String: MavResourceDescriptor]

        var reads: Set<String> = []
        var writes: Set<String> = []
        var textureIndices: [MavShaderStage: Set<Int>] = [:]
        var bufferIndices: [MavShaderStage: Set<Int>] = [:]
        var parameterLayouts: [Int: (length: Int, alignment: Int)] = [:]

        func error(_ code: MavError.MavRecipeErrorCode, _ message: String) -> MavError {
            .recipe(code, "Pass '\(id)' \(message)", nodeIndex: nodeIndex, stepID: stepID)
        }

        mutating func validate(_ kind: MavPassKind, bindings: [MavResourceBinding]) throws {
            guard MavRenderRecipe.isValidName(id),
                  stepID.map(MavRenderRecipe.isValidName) ?? true else {
                throw error(.invalidName, "Invalid ID or parent step path.")
            }
            if let nodeIndex, nodeIndex < 0 {
                throw error(.invalidParameters, "The parent step index must be nonnegative.")
            }

            switch kind {
            case let .compute(kernel, dispatch):
                guard MavRenderRecipe.isValidName(kernel) else {
                    throw error(.invalidName, "Invalid compute function name.")
                }
                try validateDispatch(dispatch)
                for binding in bindings {
                    try bind(binding, stages: [.compute])
                }
                guard !writes.isEmpty else {
                    throw error(.invalidOperation, "Compute operation requires a writable texture or buffer.")
                }

            case let .render(vertex, fragment, target):
                guard MavRenderRecipe.isValidName(vertex), MavRenderRecipe.isValidName(fragment) else {
                    throw error(.invalidName, "Invalid vertex or fragment function name.")
                }
                guard try texture(target).usage.contains(.renderTarget) else {
                    throw error(.typeMismatch, "Color attachment '\(target)' requires renderTarget usage.")
                }
                try record(target, access: .write)
                for binding in bindings {
                    try bind(binding, stages: [.vertex, .fragment])
                }

            case let .blitCopy(source, destination, layout):
                guard bindings.isEmpty else {
                    throw error(.invalidPort, "Copy operations cannot bind shader parameters.")
                }
                try validateCopy(from: source, to: destination, layout: layout)
                try record(source, access: .read)
                try record(destination, access: .write)

            case let .blitFill(name, offset, length, _):
                guard bindings.isEmpty else {
                    throw error(.invalidPort, "Fill operations cannot bind shader parameters.")
                }
                try validateRange(in: name, offset: offset, length: length)
                try record(name, access: .write)
            }
        }

        func validateDispatch(_ dispatch: MavDispatchDescriptor) throws {
            switch dispatch {
            case let .image2D(width, height):
                guard width > 0, height > 0, width <= Int.max / height else {
                    throw error(.invalidParameters, "Invalid or overflowing 2D dispatch size \(width) × \(height).")
                }
            case let .threadgroups1D(groups, threads):
                guard groups > 0, threads > 0, groups <= Int.max / threads else {
                    throw error(.invalidParameters, "Invalid or overflowing 1D threadgroup configuration \(groups) × \(threads).")
                }
            case .singleThread:
                break
            }
        }

        mutating func bind(_ binding: MavResourceBinding, stages: Set<MavShaderStage>) throws {
            switch binding {
            case let .texture(name, index, access, stage):
                guard stages.contains(stage), index >= 0,
                      textureIndices[stage, default: []].insert(index).inserted else {
                    throw error(.invalidPort, "Invalid or duplicate stage or texture index for \(stage) texture(\(index)).")
                }
                let usage = try texture(name).usage
                if access != .write && !usage.contains(.shaderRead) {
                    throw error(.typeMismatch, "Texture '\(name)' requires shaderRead usage.")
                }
                if access != .read && !usage.contains(.shaderWrite) {
                    throw error(.typeMismatch, "Texture '\(name)' requires shaderWrite usage.")
                }
                try record(name, access: access)

            case let .buffer(name, index, access, offset, stage):
                try reserveBuffer(index, stage: stage, stages: stages)
                let spec = try buffer(name)
                guard offset >= 0, offset < spec.length, offset.isMultiple(of: spec.alignment) else {
                    throw error(.invalidParameters, "Buffer '\(name)' offset \(offset) is out of bounds or misaligned. Required alignment is \(spec.alignment) bytes.")
                }
                try record(name, access: access)

            case let .parameter(slot, index, length, alignment, stage):
                try reserveBuffer(index, stage: stage, stages: stages)
                guard slot >= 0, length > 0, alignment > 0, alignment.nonzeroBitCount == 1,
                      length <= Int.max - (alignment - 1) else {
                    throw error(.invalidParameters, "Invalid index, length, or alignment for parameter slot \(slot).")
                }
                // Vertex and fragment stages may share a parameter snapshot if they use the same layout.
                if let layout = parameterLayouts[slot], layout != (length, alignment) {
                    throw error(.typeMismatch, "Parameter slot \(slot) has a different length or alignment from its existing binding.")
                }
                parameterLayouts[slot] = (length, alignment)
            }
        }

        mutating func reserveBuffer(_ index: Int, stage: MavShaderStage, stages: Set<MavShaderStage>) throws {
            guard stages.contains(stage), index >= 0,
                  bufferIndices[stage, default: []].insert(index).inserted else {
                throw error(.invalidPort, "Invalid or duplicate stage or buffer index for \(stage) buffer(\(index)).")
            }
        }

        /// In-place access within a pass requires a single explicit read-write binding.
        mutating func record(_ name: String, access: MavResourceAccess) throws {
            guard !writes.contains(name), access == .read || !reads.contains(name) else {
                throw error(.invalidOperation, "Resource '\(name)' has conflicting read and write bindings.")
            }
            if access != .write { reads.insert(name) }
            if access != .read { writes.insert(name) }
        }

        func resource(_ name: String) throws -> MavResourceDescriptor {
            guard MavRenderRecipe.isValidName(name) else {
                throw error(.invalidName, "Invalid logical resource name.")
            }
            guard let descriptor = resources[name] else {
                throw error(.missingInput, "Logical resource '\(name)' not found.")
            }
            return descriptor
        }

        func texture(_ name: String) throws -> MavTextureDescriptor {
            guard case let .texture(spec) = try resource(name) else {
                throw error(.typeMismatch, "Resource '\(name)' must be a texture.")
            }
            return spec
        }

        func buffer(_ name: String) throws -> MavBufferDescriptor {
            guard case let .buffer(spec) = try resource(name) else {
                throw error(.typeMismatch, "Resource '\(name)' must be a buffer.")
            }
            return spec
        }

        // MARK: - Blit ranges

        func validateCopy(from source: String, to destination: String, layout: MavBlitCopyLayout) throws {
            switch layout {
            case .texture:
                let input = try texture(source)
                let output = try texture(destination)
                guard input.width == output.width, input.height == output.height,
                      input.pixelFormat == output.pixelFormat, input.content == output.content else {
                    throw error(.typeMismatch, "Full-image copies require matching dimensions, pixel formats, and content semantics.")
                }
            case let .buffer(sourceOffset, destinationOffset, length):
                try validateRange(in: source, offset: sourceOffset, length: length)
                try validateRange(in: destination, offset: destinationOffset, length: length)
            case let .bufferToTexture(offset, bytesPerRow):
                try validateRows(texture: destination, buffer: source, offset: offset, bytesPerRow: bytesPerRow)
            case let .textureToBuffer(offset, bytesPerRow):
                try validateRows(texture: source, buffer: destination, offset: offset, bytesPerRow: bytesPerRow)
            }
        }

        func validateRange(in name: String, offset: Int, length: Int) throws {
            let capacity = try buffer(name).length
            guard offset >= 0, length > 0, length <= capacity, offset <= capacity - length else {
                throw error(.invalidParameters, "Buffer '\(name)' range is out of bounds at offset \(offset) with length \(length).")
            }
        }

        /// Only active pixels must fit in the last row. Derive the row count from remaining capacity to avoid stride multiplication overflow.
        func validateRows(texture image: String, buffer name: String, offset: Int, bytesPerRow: Int) throws {
            let spec = try texture(image)
            let capacity = try buffer(name).length
            let rowBytes = spec.estimatedBytes / spec.height
            let pixelBytes = rowBytes / spec.width
            guard offset >= 0, offset <= capacity, bytesPerRow >= rowBytes,
                  offset.isMultiple(of: pixelBytes), bytesPerRow.isMultiple(of: pixelBytes),
                  rowBytes <= capacity - offset,
                  spec.height - 1 <= (capacity - offset - rowBytes) / bytesPerRow else {
                throw error(.invalidParameters, "Buffer '\(name)' with offset \(offset) and row stride \(bytesPerRow) cannot copy texture '\(image)'.")
            }
        }
    }
}
