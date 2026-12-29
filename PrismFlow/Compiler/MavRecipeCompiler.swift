//
//  MavRecipeCompiler.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/22.
//

import Foundation
import CoreGraphics
import ImageIO
import Metal

/// Compiles a reusable logical plan. Each invocation collects its own dependencies, port values and expansions.
/// Compilation needs only input specifications. The executor leases textures, binds frame parameters and encodes commands.
struct MavRecipeCompiler: Sendable {
    typealias Input = MavRenderPlan.Input
    typealias Output = MavRenderPlan.Output

    /// A recipe accepts complete images or typed port values. Both NV12 planes share an input name.
    struct Plane: Equatable, Sendable {
        let resourceID: String
        let texture: MavTextureDescriptor
    }

    enum Source: Equatable, Sendable {
        case value(MavOperationValue, orientation: CGImagePropertyOrientation = .up)
        case nv12(luma: Plane, chroma: Plane, color: MavFrameColor, orientation: CGImagePropertyOrientation = .up)

        var type: MavRecipeValueType {
            switch self {
            case .value(let value, _): return value.type
            case .nv12: return .image
            }
        }
    }

    struct Target: Equatable, Sendable {
        enum Sampling: Hashable, Sendable {
            /// Resize the canvas first so neighborhood filters sample at the target resolution.
            case outputPixels
            /// Filter and composite at the cropped source resolution, then resize.
            case sourcePixels
        }

        enum Encoding: Equatable, Sendable {
            case working
            case encoded(format: MTLPixelFormat, transfer: MavFrameColor.MavTransfer, alpha: MavFrameColor.MavAlpha)
            /// Allocate a CPU-visible readback buffer for this delivery only when it explicitly requests a CGImage.
            case cgImage

            var needsReadback: Bool {
                if case .cgImage = self { return true }
                return false
            }
        }

        var size: MavRenderSize = .source
        /// An upright region within the recipe crop. Layer coordinates refer to this canvas.
        var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        var sampling: Sampling = .outputPixels
        var mirrored = false
        var encoding: Encoding = .working
    }

    /// Maps target pixel centers to normalized storage coordinates using the same convention as mav_geometry.
    struct Geometry: Hashable, Sendable {
        let orientation: CGImagePropertyOrientation
        let crop: CGRect
        let mirrored: Bool
        let width: Int
        let height: Int

        func sourceUV(x: Int, y: Int) -> CGPoint {
            let u = (CGFloat(x) + 0.5) / CGFloat(width)
            let v = (CGFloat(y) + 0.5) / CGFloat(height)
            let s = crop.origin.x + (mirrored ? 1 - u : u) * crop.width
            let t = crop.origin.y + v * crop.height
            switch orientation {
            case .up: return CGPoint(x: s, y: t)
            case .upMirrored: return CGPoint(x: 1 - s, y: t)
            case .down: return CGPoint(x: 1 - s, y: 1 - t)
            case .downMirrored: return CGPoint(x: s, y: 1 - t)
            case .leftMirrored: return CGPoint(x: t, y: s)
            case .right: return CGPoint(x: t, y: 1 - s)
            case .rightMirrored: return CGPoint(x: 1 - t, y: 1 - s)
            case .left: return CGPoint(x: 1 - t, y: s)
            @unknown default: return CGPoint(x: s, y: t)
            }
        }
    }

    /// Pass implicit transform parameters to frame binding by pass ID, outside the cached plan.
    enum Transform: Hashable, Sendable {
        case decode(SIMD4<UInt32>)
        case geometry(Geometry)
        case encode(SIMD4<UInt32>)
    }

    /// Readback layout. The output owns the staging buffer. The encoded texture lives through the last GPU read.
    struct Readback: Hashable, Sendable {
        let textureID: String
        let buffer: MavOperationValue
        let width: Int
        let height: Int
        let bytesPerRow: Int
    }

    struct Compilation: Equatable, Sendable {
        let plan: MavRenderPlan
        let transforms: [String: Transform]
        /// Multiple captures of the same encoded texture share one copy.
        let readbacks: [Output: Readback]
        /// Count each full instance path once per processing specification, including multi-pass operations.
        let operationCounts: [String: Int]

        var readbackCount: Int { Set(readbacks.values.map(\.buffer.resourceID)).count }
    }

    /// A normalized step with explicit reads. Layers and recipe composites use the same operation.
    struct Step: Sendable {
        enum Kind: Sendable {
            case crop(CGRect)
            case filter(MavFilterStep.MavKind)
            /// The caller sees only the selected image. Subrecipe returns and disabled steps add no passes.
            case subrecipeOutput
            case bypass
        }

        let id: String
        let nodeIndex: Int
        let version: Int
        let kind: Kind
        let inputs: [String: MavRecipeInput]
    }

    /// Resolves a descriptor per instance. A nil result selects built-in rules. Errors retain the step location.
    typealias OperationResolver = @Sendable (Step) throws -> MavOperationDescriptor?
    private let resolveOperation: OperationResolver?

    init(resolveOperation: OperationResolver? = nil) {
        self.resolveOperation = resolveOperation
    }

    /// Inputs bind decoded, upright working images and static resources before applying the recipe crop to the primary input.
    /// Outputs use single-result selection by default. Multiple names expand shared dependencies only once.
    /// Inspect `plan.executionOrder` for pass order. The resource planner assigns physical slots separately.
    func compile(
        recipe: MavRenderRecipe,
        inputs: [Input: MavOperationValue],
        outputs: Set<Output> = [.primary]
    ) throws -> MavRenderPlan {
        let targets = Dictionary(uniqueKeysWithValues: outputs.map { ($0, Target()) })
        return try compile(recipe: recipe, sources: inputs.mapValues { .value($0) }, targets: targets).plan
    }

    /// Compiles for delivery requirements. Only selected inputs need decoding and orientation. Encoding and mirroring end each branch.
    func compile(
        recipe: MavRenderRecipe,
        sources: [Input: Source],
        targets: [Output: Target]
    ) throws -> Compilation {
        try prepare(recipe: recipe, targets: targets) { key, _ in sources[key] }.expand()
    }

    /// Resolves active dependencies so the executor can capture frame resources and check the cache before expanding a plan.
    struct Preparation {
        let steps: [Step]
        let sources: [Input: Source]
        let expand: () throws -> Compilation
    }

    func prepare(
        recipe: MavRenderRecipe, targets: [Output: Target],
        source: (Input, MavRecipeValueType?) throws -> Source?
    ) throws -> Preparation {
        // Check references and recursion in each local scope. Expanded paths must never expose another instance's internal steps.
        do {
            try recipe.validateReferences()
        } catch let MavError.recipe(.stepNotFound, message, index, id, port) {
            let hint = "Step references are local to a recipe. Use input mappings or subrecipe results to pass values between recipes."
            throw MavError.recipe(.stepNotFound, "\(message). \(hint)",
                                  nodeIndex: index, stepID: id ?? index.map { "effects[\($0)]" }, port: port)
        } catch let error as MavError {
            guard case .recipe(.cyclicDependency, _, _, _, _) = error else { throw error }
            // Archive validation catches cycles before expansion. Recover full instance paths and ports from the original bindings.
            throw reportCycle(structuralCycle(in: recipe, scope: .root) ?? error)
        }
        var index = StepIndex()
        let deliveries = try normalize(recipe, requesting: Set(targets.keys), scope: .root, into: &index)
        let selection = try select(index, inputs: source, outputs: deliveries)
        let ordered = try executionOrder(index, active: selection.steps)
        return Preparation(steps: ordered.map(\.step), sources: selection.inputs) {
            try self.expand(ordered, selection: selection, targets: targets)
        }
    }
}

// MARK: - Recipe scopes and instance indices

private extension MavRecipeCompiler {
    /// A final output must be an image. A value output can carry masks, luminance or other operation results.
    struct Delivery {
        let key: Output
        let input: MavRecipeInput
        let isFinal: Bool
    }

    /// Each invocation gets its own path. Resolve inputs once in the parent scope and reuse them inside the subrecipe.
    enum Scope {
        case root
        case instance(id: String, bindings: [String: MavRecipeInput])

        func path(_ localID: String) -> String {
            // Escape each segment to distinguish a single step named a/b from step b inside instance a.
            let component = localID.replacingOccurrences(of: "~", with: "~0")
                .replacingOccurrences(of: "/", with: "~1")
            switch self {
            case .root: return component
            case .instance(let id, _): return "\(id)/\(component)"
            }
        }

        /// Compilation and diagnostics use the same names for anonymous steps.
        func generatedPath(_ base: String, reserving ids: inout Set<String>) -> String {
            var id = base
            while !ids.insert(id).inserted { id = "$" + id }
            return path(id)
        }

        func input(_ name: String? = nil) throws -> MavRecipeInput {
            switch self {
            case .root:
                return name.map(MavRecipeInput.input) ?? .source
            case .instance(let id, let bindings):
                let port = name.map { "named.\($0)" } ?? "input"
                guard let binding = bindings[port] else {
                    throw MavError.recipe(.missingInput, "Missing subrecipe input mapping.", stepID: id, port: port)
                }
                return binding
            }
        }
    }

    /// Keep declaration order in an array and index paths for forward references. Record the conflicting step on duplicates.
    struct StepIndex {
        private(set) var steps: [Step] = []
        private var positions: [String: Int] = [:]

        subscript(id: String) -> Step? {
            positions[id].map { steps[$0] }
        }

        mutating func append(_ step: Step) throws {
            guard positions[step.id] == nil else {
                throw MavError.recipe(.duplicateStepID, "Duplicate expanded instance path.",
                                      nodeIndex: step.nodeIndex, stepID: step.id)
            }
            positions[step.id] = steps.count
            steps.append(step)
        }
    }
}

// MARK: - Normalizing legacy chains, subrecipes, crops, and layers

private extension MavRecipeCompiler {
    /// Check known single-image outputs before pruning. Check custom ports once their active descriptors are available.
    func hasFixedImageOutput(_ effect: MavFilterStep) -> Bool {
        if !effect.isEnabled { return true }
        switch effect.kind {
        case .subrecipe: return true
        case .exposure, .llie, .hlc, .composite, .blend, .gaussianBlur: return resolveOperation == nil
        case .custom, .blc, .dcp, .lut: return false
        }
    }

    func normalize(
        _ recipe: MavRenderRecipe,
        requesting outputs: Set<Output>,
        scope: Scope,
        into instances: inout StepIndex
    ) throws -> [Delivery] {
        guard !outputs.isEmpty else {
            throw MavError.recipe(.outputNotFound, "Compilation requires at least one output.")
        }

        // Reserve explicit IDs first. Generated paths are local to this compilation and preserve legacy equality and archives.
        var declared: [String: Int] = [:]
        for (index, effect) in recipe.effects.enumerated() {
            if let id = effect.id { declared[id] = index }
        }
        var ids = Set(declared.keys)

        var source = try scope.input()
        // Preserve effects indices. Number generated crop and layer steps after the array. Dependencies determine execution order.
        let cropIndex = recipe.effects.count
        // Compare raw origins and dimensions so CGRect normalization cannot turn negative extents into a full-canvas match.
        if recipe.crop.origin != .zero || recipe.crop.size != Grid.native.crop.size {
            let id = scope.generatedPath("crop", reserving: &ids)
            try Grid.validate(recipe.crop, port: "crop", nodeIndex: cropIndex, stepID: id)
            try instances.append(Step(id: id, nodeIndex: cropIndex, version: 1, kind: .crop(recipe.crop),
                                      inputs: ["input": source]))
            source = .image(stepID: id)
        }

        // The first previous reference and the primary result of an empty chain use the cropped canvas. Explicit source branches start here.
        var previous = source
        func reference(_ input: MavRecipeInput) throws -> MavRecipeInput {
            switch input {
            case .source: return source
            case .previous: return previous
            case .input(let name): return try scope.input(name)
            case .resource: return input
            case .result(let value):
                let path = scope.path(value.stepID)
                guard let index = declared[value.stepID] else {
                    throw MavError.recipe(.stepNotFound, "Referenced step is outside the current recipe.",
                                          stepID: path, port: value.port)
                }
                let producer = recipe.effects[index]
                if hasFixedImageOutput(producer) {
                    guard value.port == "output" else {
                        throw MavError.recipe(producer.isEnabled ? .invalidPort : .invalidBypass,
                                              "This step provides only the output port.", nodeIndex: index, stepID: path, port: value.port)
                    }
                    guard value.type == .image else {
                        throw MavError.recipe(.typeMismatch, "This step outputs an image but the reference specifies \(value.type.rawValue).",
                                              nodeIndex: index, stepID: path, port: value.port)
                    }
                }
                return .result(MavRecipeValue(stepID: path, port: value.port, type: value.type))
            }
        }

        for (index, effect) in recipe.effects.enumerated() {
            let id = effect.id.map(scope.path) ?? scope.generatedPath("effects[\(index)]", reserving: &ids)
            // Check original bindings, including inactive foreground and mask ports on disabled composites. Read only recipe values here.
            let original = try effect.inputs.mapValues(reference)
            switch effect.kind {
            case .lut(let name, _), .custom(let name, _):
                guard MavRenderRecipe.isValidName(name) else {
                    throw MavError.recipe(.invalidName, "Invalid LUT or custom operation ID.", nodeIndex: index, stepID: id)
                }
            default:
                break
            }
            let kind: Step.Kind
            let bindings: [String: MavRecipeInput]
            if !effect.isEnabled {
                guard let input = effect.bypassInput else {
                    throw MavError.recipe(.invalidBypass, "The disabled step has no input to pass through.", nodeIndex: index, stepID: id)
                }
                kind = .bypass
                bindings = ["input": try reference(input)]
            } else if case let .subrecipe(_, body, output) = effect.kind {
                // The body already contains parameter overrides. Expose one image per invocation and retain its ID for outer references.
                let child = Scope.instance(id: id, bindings: original)
                let key = output.map(Output.named) ?? .primary
                let results = try normalize(body, requesting: [key], scope: child, into: &instances)
                guard let result = results.first else {
                    throw MavError.recipe(.outputNotFound, "The subrecipe has no deliverable result.",
                                          nodeIndex: index, stepID: id, port: output)
                }
                kind = .subrecipeOutput
                bindings = ["input": result.input]
            } else {
                kind = .filter(effect.kind)
                bindings = original.isEmpty ? ["input": previous] : original
            }
            try instances.append(Step(id: id, nodeIndex: index, version: effect.version, kind: kind, inputs: bindings))
            previous = .image(stepID: id)
        }

        var final = try recipe.primaryResult.map(reference) ?? previous
        for (index, layer) in recipe.layers.enumerated() {
            let id = scope.generatedPath("layers[\(index)]", reserving: &ids)
            let nodeIndex = cropIndex + 1 + index
            let uniform = MavCompositeUniform(rect: layer.rect, opacity: layer.opacity)
            guard uniform.isValid, layer.rect.size.width > 0, layer.rect.size.height > 0 else {
                throw MavError.recipe(.invalidParameters, "Invalid layer rectangle or opacity.", nodeIndex: nodeIndex, stepID: id)
            }
            guard MavRenderRecipe.isValidName(layer.textureID) else {
                throw MavError.recipe(.invalidName, "Invalid layer resource name.",
                                      nodeIndex: nodeIndex, stepID: id, port: "foreground")
            }
            var bindings: [String: MavRecipeInput] = [
                "background": final,
                "foreground": .resource(layer.textureID)
            ]
            if let mask = layer.maskID {
                guard MavRenderRecipe.isValidName(mask) else {
                    throw MavError.recipe(.invalidName, "Invalid mask resource name.",
                                          nodeIndex: nodeIndex, stepID: id, port: "mask")
                }
                bindings["mask"] = .resource(mask)
            }
            try instances.append(Step(id: id, nodeIndex: nodeIndex, version: 1,
                                      kind: .filter(.composite(uniform)), inputs: bindings))
            final = .image(stepID: id)
        }

        // Unrequested named outputs still require valid local ports. Defer loading their resources and external implementations.
        for (_, output) in recipe.outputs.sorted(by: { $0.key < $1.key }) {
            if case .value(.result(let value)) = output {
                _ = try reference(.result(value))
            }
        }
        return try outputs.sorted(by: { $0.label < $1.label }).map { output -> Delivery in
            let name: String?
            switch output {
            case .primary: name = nil
            case .named(let id): name = id
            }
            switch try recipe.selectedOutput(id: name) {
            case .final: return Delivery(key: output, input: final, isFinal: true)
            case .value(let input): return Delivery(key: output, input: try reference(input), isFinal: false)
            }
        }
    }
}

// MARK: - Tracing active operations from outputs

private extension MavRecipeCompiler {
    /// Built-in cropping needs the source orientation and the target sampling grid. Wait for both before generating geometry.
    enum Implementation {
        case crop(CGRect)
        case descriptor(MavOperationDescriptor)

        var inputs: [String: MavOperationDescriptor.Input] {
            switch self {
            case .crop: return ["input": .init(.image)]
            case .descriptor(let operation): return operation.inputs
            }
        }
    }

    /// Resolve each instance once. Disabled steps and subrecipe returns need no descriptor.
    enum Route {
        case forward(String)
        case operation(Implementation)

        /// Each operation declares pass-through support by output. Report missing bypasses only for requested results.
        func selecting(
            _ ref: MavRecipeValue,
            from step: Step,
            consumer: Step?,
            port: String
        ) throws -> Route {
            switch self {
            case .forward:
                guard ref.port == "output", ref.type == .image else {
                    throw MavError.recipe(.invalidBypass, "Only the output image port supports pass-through.",
                                          nodeIndex: step.nodeIndex, stepID: step.id, port: ref.port)
                }
                return self
            case .operation(.crop):
                guard ref.port == "output", ref.type == .image else {
                    throw MavError.recipe(.invalidPort, "Cropping provides only the output image port.",
                                          nodeIndex: step.nodeIndex, stepID: step.id, port: ref.port)
                }
                return self
            case .operation(.descriptor(let operation)):
                guard let output = operation.outputs[ref.port] else {
                    throw MavError.recipe(.invalidPort, "The operation does not declare this output.",
                                          nodeIndex: step.nodeIndex, stepID: step.id, port: ref.port)
                }
                guard output.type == ref.type else {
                    let message = "'\(step.id).\(ref.port)' is declared as \(output.type.rawValue) but referenced as \(ref.type.rawValue)."
                    throw MavError.recipe(.typeMismatch, message, nodeIndex: consumer?.nodeIndex ?? step.nodeIndex,
                                          stepID: consumer?.id ?? step.id, port: port)
                }
                if let name = try operation.bypassInput(for: ref.port) { return .forward(name) }
                return self
            }
        }
    }

    struct ActiveStep {
        let step: Step
        let operation: Implementation
        /// Resolves through bypasses to the actual producing step or external input for this frame.
        var inputs: [String: MavRecipeInput] = [:]
        var outputs: Set<String> = []
    }

    struct Selection {
        var steps: [String: ActiveStep] = [:]
        var inputs: [Input: Source] = [:]
        var outputs: [Delivery] = []
    }

    /// Look up implementations and external inputs on demand. Unselected branches require no frames, textures or history.
    func select(
        _ index: StepIndex,
        inputs: (Input, MavRecipeValueType?) throws -> Source?,
        outputs: [Delivery]
    ) throws -> Selection {
        var selection = Selection()
        var routes: [String: Route] = [:]
        var aliases: [MavRecipeValue: MavRecipeInput] = [:]
        var pending: [String] = []

        /// Follow pass-through ports iteratively. Cache by output port so different results can forward different inputs.
        func resolve(
            _ input: MavRecipeInput,
            expected: MavRecipeValueType?,
            port: String,
            consumer: Step? = nil
        ) throws -> MavRecipeInput {
            var current = input
            var required = expected
            var owner = consumer
            var inputPort = port
            var path: [MavRecipeValue] = []

            func checkType(_ type: MavRecipeValueType) throws {
                if let required, type != required {
                    throw MavError.recipe(.typeMismatch, "Expected \(required.rawValue), received \(type.rawValue).",
                                          nodeIndex: owner?.nodeIndex, stepID: owner?.id, port: inputPort)
                }
            }

            trace: while case .result(let ref) = current {
                try checkType(ref.type)
                if let resolved = aliases[ref] {
                    current = resolved
                    break
                }
                guard let step = index[ref.stepID] else {
                    throw MavError.recipe(.stepNotFound, "Cannot find the step that produced the result.", stepID: ref.stepID, port: ref.port)
                }
                let route: Route
                if let existing = routes[step.id] {
                    route = existing
                } else {
                    route = try self.route(for: step)
                    routes[step.id] = route
                }

                switch try route.selecting(ref, from: step, consumer: owner, port: inputPort) {
                case .operation(let operation):
                    // Merge all output requests for an instance first, then split by actual sampling requirements during expansion.
                    if selection.steps[step.id] == nil {
                        selection.steps[step.id] = ActiveStep(step: step, operation: operation)
                        pending.append(step.id)
                    }
                    selection.steps[step.id]?.outputs.insert(ref.port)
                    break trace
                case .forward(let name):
                    guard let upstream = step.inputs[name] else {
                        throw MavError.recipe(.invalidBypass, "Missing pass-through input for '\(ref.port)'.",
                                              nodeIndex: step.nodeIndex, stepID: step.id, port: name)
                    }
                    path.append(ref)
                    current = upstream
                    required = ref.type
                    owner = step
                    inputPort = name
                }
            }

            if let key = current.externalInput {
                guard let value = try selection.inputs[key] ?? inputs(key, required) else {
                    throw MavError.recipe(.missingInput, "No input specification supplied for '\(key.label)'.",
                                          nodeIndex: owner?.nodeIndex, stepID: owner?.id, port: inputPort)
                }
                if case .source = key, value.type != .image {
                    throw MavError.recipe(.typeMismatch, "The primary input must be an image.",
                                          nodeIndex: owner?.nodeIndex, stepID: owner?.id, port: inputPort)
                }
                try checkType(value.type)
                selection.inputs[key] = value
            } else if case .previous = current {
                throw MavError.recipe(.invalidPort, "The step still contains an unresolved reference to previous.",
                                      nodeIndex: owner?.nodeIndex, stepID: owner?.id, port: inputPort)
            }
            for ref in path { aliases[ref] = current }
            return current
        }

        for output in outputs {
            let input = try resolve(output.input, expected: output.isFinal ? .image : nil, port: output.key.label)
            selection.outputs.append(Delivery(key: output.key, input: input, isFinal: output.isFinal))
        }
        // All inputs of an active operation determine its outputs and state writes. Visit it once without recursing down long chains.
        while let id = pending.popLast() {
            guard let work = selection.steps[id] else { continue }
            let step = work.step
            for (port, declaration) in work.operation.inputs.sorted(by: { $0.key < $1.key }) {
                guard let input = step.inputs[port] else {
                    if declaration.isOptional { continue }
                    throw MavError.recipe(.missingInput, "Missing required operation input.",
                                          nodeIndex: step.nodeIndex, stepID: id, port: port)
                }
                let source = try resolve(input, expected: declaration.type, port: port, consumer: step)
                selection.steps[id]?.inputs[port] = source
            }
        }
        return selection
    }
}

// MARK: - Same-frame dependencies and stable topological order

private extension MavRecipeCompiler {
    /// Use expanded declaration order for priority. Nested node indices can repeat and serve only to locate errors.
    /// Look up producers by instance path. Two identical exposure steps still occupy different positions.
    func executionOrder(_ index: StepIndex, active: [String: ActiveStep]) throws -> [ActiveStep] {
        let work = index.steps.compactMap { active[$0.id] }
        var positions: [String: Int] = [:]
        for (position, item) in work.enumerated() {
            positions[item.step.id] = position
        }

        var graph = FrameGraph(work.map { ($0.step.id, $0.step.nodeIndex) })
        for (consumer, item) in work.enumerated() {
            // Only step results create same-frame dependencies. Record prior-frame snapshots separately in historyRequirements after expansion.
            for (port, input) in item.inputs {
                guard case .result(let ref) = input else { continue }
                guard let producer = positions[ref.stepID] else {
                    throw MavError.recipe(.stepNotFound, "Execution order is missing upstream instance '\(ref.stepID)'.",
                                          nodeIndex: item.step.nodeIndex, stepID: item.step.id, port: port)
                }
                graph.connect(producer, output: ref.port, to: consumer, input: port)
            }
        }
        switch graph.order() {
        case .success(let order): return order.map { work[$0] }
        case .failure(let error): throw reportCycle(error)
        }
    }

    struct FrameGraph {
        struct Dependency {
            let producer: Int
            let output: String
            let input: String
        }

        typealias Instance = (id: String, nodeIndex: Int)
        private let instances: [Instance]
        private var incoming: [[Dependency]]

        init(_ instances: [Instance]) {
            self.instances = instances
            self.incoming = Array(repeating: [], count: instances.count)
        }

        mutating func connect(_ producer: Int, output: String, to consumer: Int, input: String) {
            incoming[consumer].append(Dependency(producer: producer, output: output, input: input))
        }

        /// Kahn's algorithm waits once for a shared upstream instance while retaining both port bindings for diagnostics.
        func order() -> Result<[Int], MavError> {
            var remaining = Array(repeating: 0, count: instances.count)
            var consumers = [[Int]](repeating: [], count: instances.count)
            var ready = ReadySteps()
            for consumer in instances.indices {
                // Process each consumer's ports consecutively. Comparing the last entry avoids allocating a set per step.
                for edge in incoming[consumer] {
                    guard consumers[edge.producer].last != consumer else { continue }
                    consumers[edge.producer].append(consumer)
                    remaining[consumer] += 1
                }
                if remaining[consumer] == 0 { ready.insert(consumer) }
            }

            var order: [Int] = []
            order.reserveCapacity(instances.count)
            while let index = ready.popFirst() {
                order.append(index)
                for next in consumers[index] {
                    remaining[next] -= 1
                    if remaining[next] == 0 { ready.insert(next) }
                }
            }
            if let blocked = remaining.firstIndex(where: { $0 > 0 }) {
                return .failure(cycleError(from: blocked, remaining: remaining))
            }
            return .success(order)
        }

        /// A blocked step may only depend on a cycle. Trace backward to the first repeated node to isolate the loop.
        /// Select dependencies by port name for deterministic error paths regardless of dictionary order.
        private func cycleError(from blocked: Int, remaining: [Int]) -> MavError {
            var visited: [Int: Int] = [:]
            var chain: [(consumer: Int, edge: Dependency)] = []
            var cursor = blocked
            while visited[cursor] == nil {
                visited[cursor] = chain.count
                let unresolved = incoming[cursor].lazy.filter { remaining[$0.producer] > 0 }
                guard let edge = unresolved.min(by: { $0.input < $1.input }) else {
                    let step = instances[cursor]
                    return .recipe(.invalidOperation, "Remaining step dependencies do not match the inputs.",
                                   nodeIndex: step.nodeIndex, stepID: step.id)
                }
                chain.append((cursor, edge))
                cursor = edge.producer
            }

            let step = instances[cursor]
            let cycle = chain.dropFirst(visited[cursor] ?? 0)
            let path = cycle.map { instances[$0.consumer].id } + [step.id]
            let bindings = cycle.map { consumer, edge in
                "\(instances[consumer].id).\(edge.input) ← \(instances[edge.producer].id).\(edge.output)"
            }
            let message = "Cyclic dependency in this frame \(path.joined(separator: " → ")). \(bindings.joined(separator: ", "))"
            return .recipe(.cyclicDependency, message, nodeIndex: step.nodeIndex,
                           stepID: step.id, port: cycle.first?.edge.input)
        }
    }

    /// Track ready instances by declaration order. Earlier steps take priority as soon as their dependencies are ready.
    /// A min-heap inserts and removes the earliest step in O(log n) time.
    struct ReadySteps {
        private var heap: [Int] = []

        mutating func insert(_ position: Int) {
            var child = heap.count
            heap.append(position)
            while child > 0 {
                let parent = (child - 1) / 2
                guard heap[parent] > heap[child] else { break }
                heap.swapAt(parent, child)
                child = parent
            }
        }

        mutating func popFirst() -> Int? {
            guard let first = heap.first, let last = heap.popLast() else { return nil }
            guard !heap.isEmpty else { return first }
            heap[0] = last
            var parent = 0
            while parent < heap.count / 2 {
                let left = parent * 2 + 1
                let right = left + 1
                let child = right < heap.count && heap[right] < heap[left] ? right : left
                guard heap[parent] > heap[child] else { break }
                heap.swapAt(parent, child)
                parent = child
            }
            return first
        }
    }
}

// MARK: - Cycle diagnostics during recipe validation

private extension MavRecipeCompiler {
    /// Run only after validateReferences detects a cycle. Recover the original dependencies by scope,
    /// including disabled steps, unrequested branches and implicit previous inputs without loading implementations or resources.
    func structuralCycle(in recipe: MavRenderRecipe, scope: Scope) -> MavError? {
        var positions: [String: Int] = [:]
        for (index, effect) in recipe.effects.enumerated() {
            if let id = effect.id { positions[id] = index }
        }
        var ids = Set(positions.keys)
        var instances: [FrameGraph.Instance] = []
        for (index, effect) in recipe.effects.enumerated() {
            let id = effect.id.map(scope.path) ?? scope.generatedPath("effects[\(index)]", reserving: &ids)
            instances.append((id, index))
            if case .subrecipe(_, let body, _) = effect.kind {
                let child = Scope.instance(id: id, bindings: effect.inputs)
                if let error = structuralCycle(in: body, scope: child) { return error }
            }
        }

        var graph = FrameGraph(instances)
        for (index, effect) in recipe.effects.enumerated() {
            let bindings = effect.inputs.isEmpty ? ["input": MavRecipeInput.previous] : effect.inputs
            for (port, input) in bindings {
                switch input {
                case .previous:
                    if index > 0 {
                        graph.connect(index - 1, output: "output", to: index, input: port)
                    }
                case .result(let ref):
                    if let producer = positions[ref.stepID] {
                        graph.connect(producer, output: ref.port, to: index, input: port)
                    }
                case .source, .input, .resource:
                    break
                }
            }
        }
        if case .failure(let error) = graph.order() { return error }
        return nil
    }

    func reportCycle(_ error: MavError) -> MavError {
        MavLog.error(Self.self, "Cannot determine the execution order for this frame.", error: error)
        return error
    }
}

private extension MavRecipeInput {
    var externalInput: MavRenderPlan.Input? {
        switch self {
        case .source: return .source()
        case .input(let name): return .named(name)
        case .resource(let name): return .resource(name)
        case .result, .previous: return nil
        }
    }
}

// MARK: - Canvas specifications and branching

private extension MavRecipeCompiler {
    /// A nil size preserves the upright, cropped pixel count. Native delivery and post-filter scaling share a processing grid.
    struct Grid: Hashable {
        let pixels: SIMD2<Int>?
        let crop: CGRect

        static let native = Grid(pixels: nil, crop: CGRect(x: 0, y: 0, width: 1, height: 1))

        init(pixels: SIMD2<Int>?, crop: CGRect) {
            self.pixels = pixels
            self.crop = crop
        }

        init(_ target: Target, port: String) throws {
            try Self.validate(target.crop, port: port)
            crop = target.crop
            switch target.size {
            case .source:
                pixels = nil
            case .pixel(let width, let height):
                guard width > 0, height > 0 else {
                    throw MavError.recipe(.invalidParameters, "Output width and height must be positive.", port: port)
                }
                pixels = target.sampling == .outputPixels ? SIMD2(width, height) : nil
            }
        }

        /// Adding, renaming or removing deliveries must leave history keys stable for other branches.
        var historyPrefix: String {
            if self == .native { return "" }
            let size = pixels.map { "\($0.x)x\($0.y)" } ?? "native"
            let region = [crop.minX, crop.minY, crop.width, crop.height]
                .map { String(Double($0).bitPattern, radix: 16) }.joined(separator: ".")
            return "~\(pixels == nil ? "source" : "output"):\(size):\(region):"
        }

        static func validate(_ rect: CGRect, port: String, nodeIndex: Int? = nil, stepID: String? = nil) throws {
            guard rect.origin.x >= 0, rect.origin.y >= 0, rect.size.width > 0, rect.size.height > 0,
                  rect.maxX <= 1, rect.maxY <= 1, Float(rect.width) > 0, Float(rect.height) > 0 else {
                throw MavError.recipe(.invalidParameters, "The crop must lie inside the upright canvas and have positive dimensions.",
                                      nodeIndex: nodeIndex, stepID: stepID, port: port)
            }
        }

        /// Combine two normalized crops in one sample to avoid rounding the inner crop to whole pixels.
        func inside(_ rect: CGRect) -> Grid {
            if crop == Grid.native.crop { return Grid(pixels: pixels, crop: rect) }
            let x = rect.minX + crop.minX * rect.width
            let y = rect.minY + crop.minY * rect.height
            let region = CGRect(x: x, y: y, width: min(1 - x, crop.width * rect.width),
                                height: min(1 - y, crop.height * rect.height))
            return Grid(pixels: pixels, crop: region)
        }

        func geometry(for texture: MavTextureDescriptor, orientation: CGImagePropertyOrientation,
                      mirrored: Bool = false) throws -> Geometry {
            let size: MavRenderSize = pixels.map { .pixel(width: $0.x, height: $0.y) } ?? .source
            try Self.validate(crop, port: "crop")
            let dimensions = try MavRenderOptions(size: size).dimensions(
                input: (texture.width, texture.height), orientation: orientation, crop: crop
            )
            return Geometry(orientation: orientation, crop: crop, mirrored: mirrored,
                            width: dimensions.0, height: dimensions.1)
        }
    }

    typealias PortValues = [String: MavOperationValue]

    struct StepResult {
        let values: PortValues
        let remaining: Grid
    }

    /// Propagate sizes back along the main canvas only. Composite samples the original foreground and mask with normalized coordinates.
    func inputGrid(_ grid: Grid, for work: ActiveStep, port: String) -> Grid {
        if case .crop = work.step.kind { return .native }
        if case .filter(.composite) = work.step.kind, port != "background" { return .native }
        return work.operation.inputs[port]?.type == .image ? grid : .native
    }

    /// Propagate requirements backward from deliveries, then infer resources forward in stable topological order.
    func expand(_ steps: [ActiveStep], selection: Selection, targets: [Output: Target]) throws -> Compilation {
        var requests: [String: [Grid]] = [:]
        var deliveries: [(Delivery, Target, Grid)] = []
        func request(_ input: MavRecipeInput, grid: Grid) {
            guard case .result(let ref) = input, requests[ref.stepID]?.contains(grid) != true else { return }
            requests[ref.stepID, default: []].append(grid)
        }
        // Keep persistent outputs first so a snapshot request preserves their order and processing specification IDs.
        let orderedOutputs = selection.outputs.sorted {
            targets[$0.key]?.encoding.needsReadback == false && targets[$1.key]?.encoding.needsReadback == true
        }
        for output in orderedOutputs {
            guard let target = targets[output.key] else {
                throw MavError.recipe(.outputNotFound, "Missing delivery specification.", port: output.key.label)
            }
            let grid = try Grid(target, port: output.key.label)
            deliveries.append((output, target, grid))
            request(output.input, grid: grid)
        }
        for work in steps.reversed() {
            for grid in requests[work.step.id] ?? [] {
                for (port, input) in work.inputs.sorted(by: { $0.key < $1.key }) {
                    request(input, grid: inputGrid(grid, for: work, port: port))
                }
            }
        }

        var layout = Layout()
        for (key, source) in selection.inputs.sorted(by: { $0.key.label < $1.key.label }) {
            try layout.register(source, for: key)
        }
        for work in steps {
            let step = work.step
            var shared: [PortValues: PortValues] = [:]
            for grid in requests[step.id] ?? [] {
                do {
                    let operation: MavOperationDescriptor
                    switch work.operation {
                    case .crop(let rect):
                        guard let input = work.inputs["input"] else {
                            throw MavError.recipe(.missingInput, "Cropping requires a source canvas.", port: "input")
                        }
                        let surface = try layout.surface(input, grid: .native)
                        let value = try layout.resample(surface, grid: grid.inside(rect), step: step)
                        let result = StepResult(values: ["output": value], remaining: .native)
                        layout.results[step.id, default: [:]][grid] = result
                        continue
                    case .descriptor(let descriptor):
                        operation = descriptor
                    }
                    var bindings: PortValues = [:]
                    var consumesCanvas = false
                    for (port, input) in work.inputs.sorted(by: { $0.key < $1.key }) {
                        let requested = inputGrid(grid, for: work, port: port)
                        bindings[port] = try layout.value(input, grid: requested)
                        if operation.inputs[port]?.type == .image, requested == grid { consumesCanvas = true }
                    }
                    // Resampling already assigns distinct IDs for different sample positions or sizes. Reuse the actual bindings within an instance
                    // to avoid expanding the same operation twice when an explicit size matches the source size.
                    let values: PortValues
                    if let cached = shared[bindings] {
                        values = cached
                    } else {
                        let expansion = try operation.expand(inputs: bindings, requestedOutputs: work.outputs)
                        values = try layout.append(expansion, variant: shared.count, grid: consumesCanvas ? grid : .native)
                        shared[bindings] = values
                    }
                    // A standalone image generator has no upstream canvas. Crop and scale its result on first use.
                    let remaining = consumesCanvas ? Grid(pixels: grid.pixels, crop: Grid.native.crop) : grid
                    layout.results[step.id, default: [:]][grid] = StepResult(values: values, remaining: remaining)
                } catch let MavError.recipe(code, message, index, id, port) {
                    throw MavError.recipe(code, message, nodeIndex: index ?? step.nodeIndex, stepID: id ?? step.id, port: port)
                } catch {
                    throw MavError.recipe(.invalidParameters, error.localizedDescription,
                                          nodeIndex: step.nodeIndex, stepID: step.id)
                }
            }
        }

        var outputs: [Output: MavOperationValue] = [:]
        var readbacks: [Output: Readback] = [:]
        var copies: [String: Readback] = [:]
        for (delivery, target, grid) in deliveries {
            let value = try layout.value(delivery.input, grid: grid)
            let result = try layout.deliver(value, target: target, port: delivery.key.label)
            if target.encoding.needsReadback {
                let copy = try copies[result.resourceID] ?? layout.readback(result, port: delivery.key.label)
                copies[result.resourceID] = copy
                readbacks[delivery.key] = copy
                outputs[delivery.key] = copy.buffer
            } else {
                outputs[delivery.key] = result
            }
        }
        let plan = try MavRenderPlan(passes: layout.passes, resources: layout.resources,
                                     inputs: layout.inputs, outputs: outputs, historyRequirements: layout.history)
        return Compilation(plan: plan, transforms: layout.transforms, readbacks: readbacks,
                           operationCounts: layout.operationCounts)
    }
}

// MARK: - Input planes and working images

private extension MavRecipeCompiler {
    /// Keep the stored orientation during decoding and resample once the canvas size and crop are known.
    struct Surface {
        let value: MavOperationValue
        let orientation: CGImagePropertyOrientation
    }

    struct ConversionKey: Hashable {
        let source: String
        let chroma: String?
        let transform: Transform
        let target: MavTextureDescriptor
        let stepID: String?
    }

    struct Layout {
        var inputs: [Input: String] = [:]
        var resources: [String: MavResourceDescriptor] = [:]
        var passes: [MavPassDescriptor] = []
        var history: [MavRenderPlan.HistoryBinding] = []
        var transforms: [String: Transform] = [:]
        var operationCounts: [String: Int] = [:]
        var results: [String: [Grid: StepResult]] = [:]
        private var surfaces: [Input: Surface] = [:]
        private var conversions: [ConversionKey: MavOperationValue] = [:]

        private mutating func bind(_ id: String, descriptor: MavResourceDescriptor, to key: Input) throws {
            guard MavRenderRecipe.isValidName(id) else {
                throw MavError.recipe(.invalidName, "Invalid input resource name.", port: key.label)
            }
            guard inputs[key] == nil, resources[id] == nil else {
                throw MavError.recipe(.invalidOperation, "Duplicate declaration of input resource '\(id)'.", port: key.label)
            }
            inputs[key] = id
            resources[id] = descriptor
        }

        mutating func register(_ source: Source, for key: Input) throws {
            switch source {
            case .value(let value, let orientation):
                try bind(value.resourceID, descriptor: value.descriptor, to: key)
                guard value.type == .image || orientation == .up else {
                    throw MavError.recipe(.typeMismatch, "Only image inputs can specify storage orientation.", port: key.label)
                }
                surfaces[key] = Surface(value: value, orientation: orientation)

            case .nv12(let luma, let chroma, let color, let orientation):
                let chromaKey: Input
                switch key {
                case .source(0): chromaKey = .source(plane: 1)
                case .named(let name, 0): chromaKey = .named(name, plane: 1)
                default:
                    throw MavError.recipe(.invalidPort, "NV12 requires planes 0 and 1 from the primary or a named frame.", port: key.label)
                }
                let y = luma.texture
                let uv = chroma.texture
                guard y.content == .lumaPlane, uv.content == .chromaPlane,
                      uv.width == y.width / 2 + y.width % 2,
                      uv.height == y.height / 2 + y.height % 2 else {
                    throw MavError.recipe(.typeMismatch, "NV12 requires full-resolution Y and half-resolution CbCr planes.", port: key.label)
                }
                // Y′ is nonlinear and cannot bind to a .luminance port. Image operations require decoded input.
                try bind(luma.resourceID, descriptor: .texture(y), to: key)
                try bind(chroma.resourceID, descriptor: .texture(uv), to: chromaKey)
                let flags: UInt32 = 1 | (color.videoRange ? 2 : 0) | (color.chromaSite.rawValue << 2)
                let parameters = SIMD4<UInt32>(color.transfer.rawValue, MavFrameColor.MavAlpha.opaque.rawValue,
                                               color.matrix.rawValue, flags)
                let target = try MavTextureDescriptor(width: y.width, height: y.height)
                let image = try convert(luma.resourceID, chroma: chroma.resourceID, target: target,
                                        transform: .decode(parameters))
                surfaces[key] = Surface(value: image, orientation: orientation)
            }
        }

        mutating func surface(_ input: MavRecipeInput, grid: Grid) throws -> Surface {
            if let key = input.externalInput, let surface = surfaces[key] { return surface }
            if case .result(let ref) = input, let result = results[ref.stepID]?[grid],
               let value = result.values[ref.port] {
                let surface = Surface(value: value, orientation: .up)
                let image = try resample(surface, grid: result.remaining)
                return Surface(value: image, orientation: .up)
            }
            throw MavError.recipe(.outputNotFound, "No upstream result matches the required sampling specification.")
        }

        mutating func value(_ input: MavRecipeInput, grid: Grid) throws -> MavOperationValue {
            let source = try surface(input, grid: grid)
            // Intermediate results already occupy their processing grid. Applying crop again would change the field of view.
            if input.externalInput == nil { return source.value }
            return try resample(source, grid: grid)
        }

        /// Restore linear premultiplied values before interpolating images from external frames or custom operations.
        private mutating func decoded(_ value: MavOperationValue) throws -> MavOperationValue {
            guard case .texture(let texture) = value.descriptor,
                  case .image(let transfer, let alpha) = texture.content else {
                throw MavError.recipe(.typeMismatch, "A color image is required.", port: value.resourceID)
            }
            if texture.pixelFormat == .rgba16Float, transfer == .linear, alpha == .premultiplied {
                return value
            }
            let target = try MavTextureDescriptor(width: texture.width, height: texture.height)
            let parameters = SIMD4<UInt32>(transfer.rawValue, alpha.rawValue, 0, 0)
            return try convert(value.resourceID, target: target, transform: .decode(parameters))
        }

        mutating func resample(
            _ surface: Surface, grid: Grid, mirrored: Bool = false, step: Step? = nil
        ) throws -> MavOperationValue {
            guard surface.value.type == .image else {
                guard grid == .native, !mirrored else {
                    throw MavError.recipe(.typeMismatch, "Canvas transforms require an image port.", port: surface.value.resourceID)
                }
                return surface.value
            }
            let value = try decoded(surface.value)
            if grid == .native, surface.orientation == .up, !mirrored { return value }
            let image = try MavRecipeCompiler.workingImage(value.descriptor, port: value.resourceID)
            let geometry = try grid.geometry(for: image, orientation: surface.orientation, mirrored: mirrored)
            if geometry.orientation == .up, geometry.crop == Grid.native.crop, !mirrored,
               geometry.width == image.width, geometry.height == image.height {
                return value
            }
            let target = try MavTextureDescriptor(width: geometry.width, height: geometry.height)
            return try convert(value.resourceID, target: target, transform: .geometry(geometry), step: step)
        }

        mutating func deliver(_ value: MavOperationValue, target: Target, port: String) throws -> MavOperationValue {
            guard value.type == .image else {
                guard case .source = target.size, case .working = target.encoding,
                      target.crop == Grid.native.crop, !target.mirrored else {
                    throw MavError.recipe(.typeMismatch, "Non-image results must keep their original specifications.", port: port)
                }
                return value
            }
            // Filters receive a cropped input. Branches that sample at native resolution adjust the delivery size only here.
            let pixels: SIMD2<Int>?
            switch target.size {
            case .source: pixels = nil
            case .pixel(let width, let height): pixels = SIMD2(width, height)
            }
            let grid = Grid(pixels: pixels, crop: Grid.native.crop)
            let surface = Surface(value: value, orientation: .up)
            let format: MTLPixelFormat
            let transfer: MavFrameColor.MavTransfer
            let alpha: MavFrameColor.MavAlpha
            switch target.encoding {
            case .working:
                return try resample(surface, grid: grid, mirrored: target.mirrored)
            case .encoded(let pixelFormat, let curve, let mode):
                guard pixelFormat == .bgra8Unorm || pixelFormat == .rgba8Unorm else {
                    throw MavError.recipe(.invalidParameters, "Output encoding supports only BGRA8 or RGBA8 Unorm.", port: port)
                }
                (format, transfer, alpha) = (pixelFormat, curve, mode)
            case .cgImage:
                // Match MavCGImageAdapter's color space and bitmap layout to share video encoding at the same specification.
                (format, transfer, alpha) = (.bgra8Unorm, .sRGB, .premultiplied)
            }
            let scaled = try resample(surface, grid: grid)
            let image = try MavRecipeCompiler.workingImage(scaled.descriptor, port: port)
            let output = try MavTextureDescriptor(width: image.width, height: image.height, pixelFormat: format,
                                                  content: .image(transfer: transfer, alpha: alpha))
            let parameters = SIMD4<UInt32>(transfer.rawValue, alpha.rawValue, target.mirrored ? 1 : 0, 0)
            return try convert(scaled.resourceID, target: output, transform: .encode(parameters))
        }

        /// Record the final texture read in the logical plan. The executor allocates, waits for completion and builds the image.
        mutating func readback(_ image: MavOperationValue, port: String) throws -> Readback {
            guard case .texture(let texture) = image.descriptor, texture.pixelFormat == .bgra8Unorm,
                  texture.content == .image(transfer: .sRGB, alpha: .premultiplied) else {
                throw MavError.recipe(.typeMismatch, "CGImage readback requires an sRGB BGRA8 image with premultiplied alpha.", port: port)
            }
            // The validated texture size includes every row. Check row alignment before checking the full frame length.
            let rowBytes = texture.estimatedBytes / texture.height
            let stride = try MavBufferDescriptor(length: rowBytes, alignment: 256).alignedLength
            let (length, overflow) = stride.multipliedReportingOverflow(by: texture.height)
            guard !overflow else {
                throw MavError.recipe(.invalidParameters, "Snapshot readback buffer length overflow.", port: port)
            }
            let id = "~readback/" + image.resourceID
            let bufferID = id + "/staging"
            guard resources[bufferID] == nil else {
                throw MavError.recipe(.invalidOperation, "Readback buffer '\(bufferID)' conflicts with an existing resource name.", port: port)
            }
            let spec = try MavBufferDescriptor(length: length, alignment: 256, storageMode: .shared)
            let buffer = try MavOperationValue(resourceID: bufferID, descriptor: .buffer(spec))
            resources[bufferID] = buffer.descriptor
            let copy = MavPassKind.blitCopy(source: image.resourceID, destination: bufferID,
                                            layout: .textureToBuffer(bytesPerRow: stride))
            passes.append(try MavPassDescriptor(id: id, kind: copy, resources: resources))
            return Readback(textureID: image.resourceID, buffer: buffer, width: texture.width,
                            height: texture.height, bytesPerRow: stride)
        }

        /// Reuse conversions by input, effective coordinates and target content. Keep parameter values outside the cached plan.
        private mutating func convert(
            _ source: String, chroma: String? = nil, target: MavTextureDescriptor,
            transform: Transform, step: Step? = nil
        ) throws -> MavOperationValue {
            let key = ConversionKey(source: source, chroma: chroma, transform: transform,
                                    target: target, stepID: step?.id)
            if let value = conversions[key] { return value }

            let id = "~io\(conversions.count)"
            let output = id + "/output"
            guard resources[output] == nil else {
                throw MavError.recipe(.invalidOperation, "Automatic conversion resource '\(output)' conflicts with an input name.")
            }
            let value = try MavOperationValue(resourceID: output, descriptor: .texture(target))
            resources[output] = value.descriptor
            let kernel: String
            var bindings: [MavResourceBinding] = [
                .texture(source, index: 0, access: .read),
                .texture(output, index: 1, access: .write),
                .parameter(slot: 0, index: 0, length: 16, alignment: 16)
            ]
            switch transform {
            case .decode:
                kernel = "mav_decode"
                bindings.append(.texture(chroma ?? source, index: 2, access: .read))
            case .geometry:
                kernel = "mav_geometry"
                bindings.append(.parameter(slot: 1, index: 1, length: 8, alignment: 8))
            case .encode:
                kernel = "mav_encode"
            }
            let dispatch = MavDispatchDescriptor.image2D(width: target.width, height: target.height)
            let pass = try MavPassDescriptor(id: id + "/" + kernel, stepID: step?.id, nodeIndex: step?.nodeIndex,
                                             kind: .compute(kernel: kernel, dispatch: dispatch),
                                             bindings: bindings, resources: resources)
            passes.append(pass)
            transforms[pass.id] = transform
            conversions[key] = value
            if let step { operationCounts[step.id, default: 0] += 1 }
            return value
        }

        /// Scope resource names by step. When a second processing specification appears, isolate outputs, temporaries and history
        /// while preserving input resource IDs and the original step ID for parameter lookup.
        mutating func append(
            _ expansion: MavOperationDescriptor.Expansion, variant: Int, grid: Grid
        ) throws -> [String: MavOperationValue] {
            let prefix = variant == 0 ? "" : "~v\(variant):"
            operationCounts[expansion.stepID, default: 0] += 1
            let upstream = Set(expansion.inputs.values.map(\.resourceID))
            func renamed(_ id: String) -> String { upstream.contains(id) ? id : prefix + id }

            for (id, descriptor) in expansion.resources where !upstream.contains(id) {
                let key = renamed(id)
                guard resources[key] == nil else {
                    throw MavError.recipe(.invalidOperation, "Duplicate declaration of logical resource '\(key)'.")
                }
                resources[key] = descriptor
            }
            for (name, requirement) in expansion.history.sorted(by: { $0.key < $1.key }) {
                history.append(.init(stepID: grid.historyPrefix + expansion.stepID, name: name,
                                     previousID: renamed(expansion.previousID(name)),
                                     currentID: renamed(expansion.currentID(name)), requirement: requirement))
            }
            if variant == 0 {
                passes.append(contentsOf: expansion.passes)
                return expansion.outputs
            }
            for pass in expansion.passes {
                passes.append(try pass.specialized(prefix: prefix, resources: resources, rename: renamed))
            }
            return try expansion.outputs.mapValues {
                try MavOperationValue(resourceID: renamed($0.resourceID), descriptor: $0.descriptor, type: $0.type)
            }
        }
    }
}

private extension MavPassDescriptor {
    /// Color attachments and blits may reference local resource names directly, as can shader bindings.
    func specialized(
        prefix: String, resources: [String: MavResourceDescriptor], rename: (String) -> String
    ) throws -> Self {
        let action: MavPassKind
        switch kind {
        case .compute:
            action = kind
        case .render(let vertex, let fragment, let target):
            action = .render(vertex: vertex, fragment: fragment, target: rename(target))
        case .blitCopy(let source, let destination, let layout):
            action = .blitCopy(source: rename(source), destination: rename(destination), layout: layout)
        case .blitFill(let buffer, let offset, let length, let value):
            action = .blitFill(buffer: rename(buffer), offset: offset, length: length, value: value)
        }
        let mapped: [MavResourceBinding] = bindings.map { binding in
            switch binding {
            case .texture(let id, let index, let access, let stage):
                return .texture(rename(id), index: index, access: access, stage: stage)
            case .buffer(let id, let index, let access, let offset, let stage):
                return .buffer(rename(id), index: index, access: access, offset: offset, stage: stage)
            case .parameter:
                return binding
            }
        }
        return try Self(id: prefix + id, stepID: stepID, nodeIndex: nodeIndex,
                        kind: action, bindings: mapped, resources: resources)
    }
}

// MARK: - Operation descriptors

private extension MavRecipeCompiler {
    /// Skip resolution for disabled operations. Validate enabled operations before deciding which resources and history they need.
    func route(for step: Step) throws -> Route {
        do {
            if let port = try forwardingPort(for: step.kind) {
                return .forward(port)
            }
            let supplied = try resolveOperation?(step)
            if case .crop(let rect) = step.kind, supplied == nil {
                return .operation(.crop(rect))
            }
            let operation = try supplied ?? imageOperation(for: step)
            guard operation.stepID == step.id, operation.nodeIndex == step.nodeIndex else {
                throw MavError.recipe(.invalidOperation, "The operation descriptor does not match the current recipe instance.")
            }
            guard operation.version == step.version else {
                throw MavError.recipe(.unsupportedOperationVersion, "The operation descriptor version does not match the recipe.")
            }
            // A bypass may skip irrelevant data bindings. Still report invalid recipe port names to the caller.
            if let extra = step.inputs.keys.filter({ operation.inputs[$0] == nil }).min() {
                throw MavError.recipe(.invalidPort, "The operation does not declare this input.", port: extra)
            }
            return .operation(.descriptor(operation))
        } catch let MavError.recipe(code, message, index, id, port) {
            throw MavError.recipe(code, message, nodeIndex: index ?? step.nodeIndex, stepID: id ?? step.id, port: port)
        } catch let error as MavError {
            throw error
        } catch {
            throw MavError.recipe(.invalidOperation, error.localizedDescription, nodeIndex: step.nodeIndex, stepID: step.id)
        }
    }

    /// Determine bypasses without runtime code. A composite forwarding its background discards foreground and mask dependencies.
    func forwardingPort(for kind: Step.Kind) throws -> String? {
        do {
            switch kind {
            case .bypass, .subrecipeOutput:
                return "input"
            case .filter(.gaussianBlur(let radius)):
                try MavGaussianBlurPass.validate(radius)
                return radius == 0 ? "input" : nil
            case .filter(.blend(_, let opacity)):
                return opacity == 0 ? "background" : nil
            case .filter(.composite(let uniform)):
                // Structural validation and normalization already check rectangles and opacity for explicit composites and layers.
                return uniform.opacity == 0 ? "background" : nil
            case .filter(.blc(let uniform)):
                try uniform.validate()
                return uniform.isBypassed ? "input" : nil
            case .filter(.dcp(let uniform)):
                try uniform.validate()
                return uniform.isBypassed ? "input" : nil
            case .filter(.lut(_, let intensity)):
                guard (0...1).contains(intensity) else {
                    throw MavError.render("LUT intensity must be in 0...1.")
                }
                return intensity == 0 ? "input" : nil
            default:
                return nil
            }
        } catch {
            throw MavError.recipe(.invalidParameters, error.localizedDescription)
        }
    }

    /// Single-dispatch operations on working images. Number parameter slots per step and record only layouts in the plan.
    /// Use resolveOperation for full descriptors of multi-stage and custom operations, which can require additional resources.
    func imageOperation(for step: Step) throws -> MavOperationDescriptor {
        func parameter<T>(_ type: T.Type, at index: Int = 0) -> MavResourceBinding {
            .parameter(slot: index, index: index, length: MemoryLayout<T>.stride, alignment: MemoryLayout<T>.alignment)
        }

        let kernel: String
        let parameters: [MavResourceBinding]
        var ports: [String: MavOperationDescriptor.Input] = ["input": .init(.image)]
        switch step.kind {
        case .filter(.exposure):
            kernel = "mav_exposure"
            parameters = [parameter(Float.self)]
        case .filter(.llie):
            kernel = "mav_llie"
            parameters = [parameter(MavLLIEUniform.self)]
        case .filter(.hlc):
            kernel = "mav_hlc"
            parameters = [parameter(MavHLCUniform.self)]
        case .filter(.composite):
            kernel = "mav_composite"
            ports = ["background": .init(.image), "foreground": .init(.image), "mask": .init(.mask, isOptional: true)]
            parameters = [parameter(SIMD4<Float>.self), parameter(SIMD2<Float>.self, at: 1)]
        case .filter(.blc): return try MavBLCPass.operation(step)
        case .filter(.dcp): return try MavDCPPass.operation(step)
        case .filter(.gaussianBlur): return try MavGaussianBlurPass.operation(step)
        case .filter(.blend): return try MavBlendPass.operation(step)
        case .filter(.lut):
            kernel = "mav_lut"
            parameters = [parameter(SIMD4<Float>.self), parameter(SIMD4<Float>.self, at: 1)]
        case .filter(.custom(let id, _)):
            throw MavError.recipe(.invalidOperation, "No descriptor found for custom operation '\(id)'.")
        case .crop, .filter(.subrecipe), .subrecipeOutput, .bypass:
            throw MavError.recipe(.invalidOperation, "The compiler handles crops, subrecipe calls, and pass-through steps separately.")
        }

        let mainPort = ports["background"] == nil ? "input" : "background"
        return try MavOperationDescriptor(
            typeID: kernel, version: step.version, stepID: step.id, nodeIndex: step.nodeIndex,
            inputs: ports,
            outputs: ["output": .init(.image, bypassInput: mainPort)],
            parameters: step.kind,
            validate: { kind in
                switch kind {
                case .filter(.exposure(let ev)):
                    guard ev.isFinite, exp2(ev).isFinite else {
                        throw MavError.recipe(.invalidParameters, "Exposure gain exceeds the floating-point range.")
                    }
                case .filter(.llie(let uniform)): try uniform.validate()
                case .filter(.hlc(let uniform)): try uniform.validate()
                default: break
                }
            },
            isBypassed: { kind in
                // Match the kernel's full-frame identity conditions. Leave per-pixel decisions such as luminance thresholds to the shader.
                switch kind {
                case .filter(.exposure(let ev)):
                    return ev == 0
                case .filter(.llie(let uniform)):
                    return uniform.intensity == 0 || uniform.gamma == 1 || uniform.maxGain == 1
                case .filter(.hlc(let uniform)):
                    return uniform.intensity == 0 || uniform.threshold == 1 || uniform.compression == 0
                default:
                    return false
                }
            },
            inferLayout: { _, inputs in
                let base = try Self.workingImage(inputs[mainPort], port: mainPort)
                if let foreground = inputs["foreground"] {
                    _ = try Self.workingImage(foreground, port: "foreground")
                }
                let image = try MavTextureDescriptor(width: base.width, height: base.height)
                return .init(outputs: ["output": .texture(image)])
            },
            makePasses: { _, expansion in
                guard case .texture(let target) = expansion.outputs["output"]?.descriptor else {
                    throw MavError.recipe(.outputNotFound, "Missing working canvas.", port: "output")
                }
                var bindings: [MavResourceBinding] = [
                    .texture(try expansion.inputID(mainPort), index: 0, access: .read),
                    .texture(try expansion.outputID(), index: 1, access: .write)
                ]
                if let foreground = expansion.inputs["foreground"] {
                    // Follow the existing compositor convention. Bind texture(3) even without a mask and disable mask sampling via parameters.
                    let mask = expansion.inputs["mask"] ?? foreground
                    bindings.append(.texture(foreground.resourceID, index: 2, access: .read))
                    bindings.append(.texture(mask.resourceID, index: 3, access: .read))
                }
                let dispatch = MavDispatchDescriptor.image2D(width: target.width, height: target.height)
                try expansion.addPass(kernel, kind: .compute(kernel: kernel, dispatch: dispatch),
                                      bindings: bindings + parameters)
            }
        )
    }

    static func workingImage(_ descriptor: MavResourceDescriptor?, port: String) throws -> MavTextureDescriptor {
        guard case .texture(let image) = descriptor, image.pixelFormat == .rgba16Float,
              case .image(.linear, let alpha) = image.content, alpha != .straight else {
            throw MavError.recipe(.typeMismatch, "A linear RGBA16Float working image with premultiplied or opaque alpha is required.", port: port)
        }
        return image
    }
}

// MARK: - Logical plan snapshots

extension MavRecipeCompiler.Compilation {
    /// Generates plain text on demand. Preserves execution order and sorts dictionaries, resource sets and ports by name.
    /// Counts logical bytes. Planning and execution report peak storage after reuse and actual device costs.
    var snapshot: String {
        let counts = operationCounts.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        var lines = [
            "passes=\(plan.passes.count) readbacks=\(readbackCount) " +
                "workingBytes=\(plan.estimatedWorkingBytes) historyBytes=\(plan.estimatedHistoryBytes)",
            "operations [\(counts)]",
            plan.executionOrder
        ]
        // Print each specification once and keep every logical resource ID to trace branches and last reads.
        let groups = Dictionary(grouping: plan.resources, by: \.value)
        lines += groups.map { descriptor, entries in
            let ids = entries.map(\.key).sorted().joined(separator: ", ")
            return "resource \(descriptor.snapshotLabel) [\(ids)]"
        }.sorted()
        for pass in plan.passes {
            guard let transform = transforms[pass.id] else { continue }
            switch transform {
            case .geometry(let geometry):
                let rect = geometry.crop
                let crop = "\(rect.origin.x),\(rect.origin.y),\(rect.width),\(rect.height)"
                lines.append("geometry \(pass.id) orientation=\(geometry.orientation.rawValue) " +
                             "crop=[\(crop)] mirrored=\(geometry.mirrored)")
            case .decode(let p), .encode(let p):
                lines.append("color \(pass.id) [\(p.x),\(p.y),\(p.z),\(p.w)]")
            }
        }
        lines += readbacks.map { output, copy in
            "readback \(output.label) \(copy.width)x\(copy.height) bytesPerRow=\(copy.bytesPerRow) " +
                "\(copy.textureID) → \(copy.buffer.resourceID)"
        }.sorted()
        return lines.joined(separator: "\n")
    }
}

private extension MavResourceDescriptor {
    var snapshotLabel: String {
        switch self {
        case .texture(let texture):
            let format: String
            switch texture.pixelFormat {
            case .r8Unorm: format = "R8"
            case .rg8Unorm: format = "RG8"
            case .bgra8Unorm: format = "BGRA8"
            case .rgba8Unorm: format = "RGBA8"
            case .r16Float: format = "R16F"
            case .rg16Float: format = "RG16F"
            case .rgba16Float: format = "RGBA16F"
            case .r32Float: format = "R32F"
            case .rgba32Float: format = "RGBA32F"
            default: format = "format(\(texture.pixelFormat.rawValue))"
            }
            let content: String
            if case .image(let transfer, let alpha) = texture.content {
                content = "\(transfer) \(alpha)"
            } else {
                content = String(describing: texture.content)
            }
            let storage = texture.storageMode == .shared ? "shared" : "private"
            return "\(texture.width)x\(texture.height) \(format) \(content) \(storage) usage=\(texture.usage.rawValue)"
        case .buffer(let buffer):
            let storage = buffer.storageMode == .shared ? "shared" : "private"
            return "buffer \(storage) length=\(buffer.length) alignment=\(buffer.alignment)"
        }
    }
}

// MARK: - Human-readable execution order

extension MavRenderPlan {
    /// Lists each pass's origin, accesses and deliveries in order. Cross-frame accesses have no pass index.
    var executionOrder: String {
        var lines = inputs.map { "input \($0.key.label) → \($0.value)" }.sorted()
        for (index, pass) in passes.enumerated() {
            let action: String
            switch pass.kind {
            case .compute(let kernel, _): action = kernel
            case .render(let vertex, let fragment, _): action = "\(vertex) + \(fragment)"
            case .blitCopy: action = "blitCopy"
            case .blitFill: action = "blitFill"
            }
            let reads = pass.reads.sorted().joined(separator: ", ")
            let writes = pass.writes.sorted().joined(separator: ", ")
            lines.append("[\(index)] \(pass.stepID ?? pass.id) · \(action)  [\(reads)] → [\(writes)]")
        }
        for history in historyRequirements {
            let interval = history.requirement.maximumInterval.map { ", maxInterval=\($0)s" } ?? ""
            let label = "history \(history.stepID) · \(history.name) [\(history.requirement.policy)\(interval)]"
            lines.append("\(label) read \(history.previousID) / write \(history.currentID)")
        }
        lines += outputs.map { "output \($0.key.label) ← \($0.value.resourceID)" }.sorted()
        return lines.joined(separator: "\n")
    }
}

private extension MavRenderPlan.Input {
    var label: String {
        switch self {
        case .source(let plane): return "source[\(plane)]"
        case .named(let name, let plane): return "named(\(name))[\(plane)]"
        case .resource(let name): return "resource(\(name))"
        }
    }
}

private extension MavRenderPlan.Output {
    var label: String {
        switch self {
        case .primary: return "primary"
        case .named(let name): return "named(\(name))"
        }
    }
}

// MARK: - Example plan snapshots

/*
The following examples come from Compilation.snapshot. Sizes are in pixels. Working bytes include deliveries before slot reuse.

1. Linear chain
Apply +0.5 EV, default LLIE and default HLC to a 1080p working image.
passes=3 readbacks=0 workingBytes=49766400 historyBytes=0
operations [gain=1 high=1 low=1]
input source[0] → src
[0] gain · mav_exposure  [src] → [4:gain/output/output]
[1] low · mav_llie  [4:gain/output/output] → [3:low/output/output]
[2] high · mav_hlc  [3:low/output/output] → [4:high/output/output]
output primary ← 4:high/output/output
resource 1920x1080 RGBA16F linear premultiplied private usage=3 [3:low/output/output, 4:gain/output/output, 4:high/output/output, src]

2. Diamond branch
Send the LLIE result to both HLC and +0.5 EV. Composite the exposure branch over HLC at 0.3 opacity.
passes=4 readbacks=0 workingBytes=66355200 historyBytes=0
operations [base=1 gain=1 high=1 mix=1]
input source[0] → src
[0] base · mav_llie  [src] → [4:base/output/output]
[1] high · mav_hlc  [4:base/output/output] → [4:high/output/output]
[2] gain · mav_exposure  [4:base/output/output] → [4:gain/output/output]
[3] mix · mav_composite  [4:gain/output/output, 4:high/output/output] → [3:mix/output/output]
output primary ← 3:mix/output/output
resource 1920x1080 RGBA16F linear premultiplied private usage=3 [3:mix/output/output, 4:base/output/output, 4:gain/output/output, 4:high/output/output, src]

3. Rear photo only in a dual-camera recipe
The rear camera supplies 4K, video-range BT.709 NV12 with left-sited chroma. The photo output selects rear HLC and needs no front frame.
passes=5 readbacks=1 workingBytes=265420800 historyBytes=0
operations [low=1 rear=1]
input source[0] → Y
input source[1] → UV
[0] ~io0/mav_decode · mav_decode  [UV, Y] → [~io0/output]
[1] low · mav_llie  [~io0/output] → [3:low/output/output]
[2] rear · mav_hlc  [3:low/output/output] → [4:rear/output/output]
[3] ~io1/mav_encode · mav_encode  [4:rear/output/output] → [~io1/output]
[4] ~readback/~io1/output · blitCopy  [~io1/output] → [~readback/~io1/output/staging]
output named(photo) ← ~readback/~io1/output/staging
resource 1920x1080 RG8 chromaPlane private usage=1 [UV]
resource 3840x2160 BGRA8 sRGB premultiplied private usage=3 [~io1/output]
resource 3840x2160 R8 lumaPlane private usage=1 [Y]
resource 3840x2160 RGBA16F linear premultiplied private usage=3 [3:low/output/output, 4:rear/output/output, ~io0/output]
resource buffer shared length=33177600 alignment=256 [~readback/~io1/output/staging]
color ~io0/mav_decode [2,2,1,7]
color ~io1/mav_encode [0,0,0,0]
readback named(photo) 3840x2160 bytesPerRow=15360 ~io1/output → ~readback/~io1/output/staging

4. Dual-camera preview and recording
Use the same recipe. Apply +0.5 EV to the 720p front image, then composite it over the rear canvas. Process the preview at native resolution
and scale it to 1080p. Deliver 4K BGRA8 for recording. Keep both outputs on the GPU.
passes=7 readbacks=0 workingBytes=322560000 historyBytes=0
operations [front=1 low=1 pip=1 rear=1]
input named(front)[0] → aux
input source[0] → Y
input source[1] → UV
[0] ~io0/mav_decode · mav_decode  [UV, Y] → [~io0/output]
[1] low · mav_llie  [~io0/output] → [3:low/output/output]
[2] rear · mav_hlc  [3:low/output/output] → [4:rear/output/output]
[3] front · mav_exposure  [aux] → [5:front/output/output]
[4] pip · mav_composite  [4:rear/output/output, 5:front/output/output] → [3:pip/output/output]
[5] ~io1/mav_geometry · mav_geometry  [3:pip/output/output] → [~io1/output]
[6] ~io2/mav_encode · mav_encode  [3:pip/output/output] → [~io2/output]
output named(preview) ← ~io1/output
output named(record) ← ~io2/output
resource 1280x720 RGBA16F linear premultiplied private usage=3 [5:front/output/output, aux]
resource 1920x1080 RG8 chromaPlane private usage=1 [UV]
resource 1920x1080 RGBA16F linear premultiplied private usage=3 [~io1/output]
resource 3840x2160 BGRA8 sRGB premultiplied private usage=3 [~io2/output]
resource 3840x2160 R8 lumaPlane private usage=1 [Y]
resource 3840x2160 RGBA16F linear premultiplied private usage=3 [3:low/output/output, 3:pip/output/output, 4:rear/output/output, ~io0/output]
color ~io0/mav_decode [2,2,1,7]
geometry ~io1/mav_geometry orientation=1 crop=[0.0,0.0,1.0,1.0] mirrored=false
color ~io2/mav_encode [0,0,0,0]

Adding a photo request to this frame preserves the first seven passes and all instance expansion counts. Only changed lines follow.
passes=9 readbacks=1 workingBytes=388915200 historyBytes=0
[7] ~io3/mav_encode · mav_encode  [4:rear/output/output] → [~io3/output]
[8] ~readback/~io3/output · blitCopy  [~io3/output] → [~readback/~io3/output/staging]
output named(photo) ← ~readback/~io3/output/staging
resource 3840x2160 BGRA8 sRGB premultiplied private usage=3 [~io2/output, ~io3/output]
resource buffer shared length=33177600 alignment=256 [~readback/~io3/output/staging]
color ~io3/mav_encode [0,0,0,0]
readback named(photo) 3840x2160 bytesPerRow=15360 ~io3/output → ~readback/~io3/output/staging
*/
