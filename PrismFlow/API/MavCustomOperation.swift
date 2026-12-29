import Foundation
import Metal

/// The host declares the compute pipeline and resource access. The renderer owns the encoder and primary command buffer.
public protocol MavCustomOperation: Sendable {
    associatedtype Parameters: Codable & Sendable
    static var id: String { get }
    static var version: Int { get }
    static var inputs: [String: MavRecipeValueType] { get }
    static var outputs: [String: MavRecipeValueType] { get }
    init(device: MTLDevice) throws
    func layout(inputs: [String: MavResourceDescriptor], parameters: Parameters) throws -> MavOperationLayout
    func passes(parameters: Parameters) throws -> [MavComputePass]
}

public extension MavCustomOperation {
    static var version: Int { 1 }
}

public struct MavOperationLayout: Sendable {
    public let outputs: [String: MavResourceDescriptor]
    public let temporaries: [String: MavResourceDescriptor]
    public let history: [String: MavHistoryRequirement]

    public init(outputs: [String: MavResourceDescriptor],
                temporaries: [String: MavResourceDescriptor] = [:],
                history: [String: MavHistoryRequirement] = [:]) {
        self.outputs = outputs
        self.temporaries = temporaries
        self.history = history
    }
}

public struct MavComputePass: @unchecked Sendable {
    public enum Resource: Sendable {
        case input(String), output(String), temporary(String), previous(String), current(String)
    }
    public enum Grid: Sendable {
        case texture(Resource)
        case explicit(MavDispatchDescriptor)
    }
    public struct Binding: Sendable {
        let resource: Resource
        let index: Int
        let access: MavResourceAccess
        let offset: Int

        public init(_ resource: Resource, index: Int, access: MavResourceAccess, offset: Int = 0) {
            self.resource = resource
            self.index = index
            self.access = access
            self.offset = offset
        }
    }

    let name: String
    let pipeline: MTLComputePipelineState
    let grid: Grid
    let bindings: [Binding]
    let constants: [Int: Data]

    /// Bind constant blocks by Metal buffer index. Each block can contain up to 4,096 bytes.
    public init(name: String, pipeline: MTLComputePipelineState, grid: Grid,
                bindings: [Binding], constants: [Int: Data] = [:]) {
        self.name = name
        self.pipeline = pipeline
        self.grid = grid
        self.bindings = bindings
        self.constants = constants
    }
}

public extension MavFilterStep {
    static func operation<T: MavCustomOperation>(
        _ type: T.Type, parameters: T.Parameters, id: String,
        inputs: [String: MavRecipeInput]
    ) throws -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try .init(id: id, kind: .custom(type.id, encoder.encode(parameters)), inputs: inputs, version: type.version)
    }
}

extension MavComputePass {
    private func resolve(_ reference: Resource, in e: MavOperationDescriptor.Expansion) throws -> String {
        switch reference {
        case .input(let port): return try e.inputID(port)
        case .output(let port): return try e.outputID(port)
        case .temporary(let name): return e.temporaryID(name)
        case .previous(let name): return e.previousID(name)
        case .current(let name): return e.currentID(name)
        }
    }

    func expand(into e: inout MavOperationDescriptor.Expansion, slot: inout Int) throws {
        let dispatch: MavDispatchDescriptor
        switch grid {
        case .explicit(let shape):
            dispatch = shape
        case .texture(let ref):
            let id = try resolve(ref, in: e)
            guard case .texture(let image) = e.resources[id] else {
                throw MavError.recipe(.typeMismatch, "Custom operations require a texture dispatch grid.", port: id)
            }
            dispatch = .image2D(width: image.width, height: image.height)
        }
        var resolved: [MavResourceBinding] = []
        for item in bindings {
            let id = try resolve(item.resource, in: e)
            guard item.index >= 0, item.index < 31 else {
                throw MavError.recipe(.invalidPort, "Custom binding index out of range.", port: id)
            }
            switch e.resources[id] {
            case .texture:
                guard item.offset == 0 else { throw MavError.recipe(.invalidPort, "Textures do not accept offsets.", port: id) }
                resolved.append(.texture(id, index: item.index, access: item.access))
            case .buffer:
                resolved.append(.buffer(id, index: item.index, access: item.access, offset: item.offset))
            case nil:
                throw MavError.recipe(.missingInput, "Custom operation references an undeclared resource.", port: id)
            }
        }
        for (index, bytes) in constants.sorted(by: { $0.key < $1.key }) {
            guard (0..<31).contains(index), (1...4096).contains(bytes.count) else {
                throw MavError.recipe(.invalidParameters, "Invalid constant index or length.", port: name)
            }
            resolved.append(.parameter(slot: slot, index: index, length: bytes.count, alignment: 1))
            slot += 1
        }
        try e.compute(name, dispatch: dispatch, resolved)
    }
}
