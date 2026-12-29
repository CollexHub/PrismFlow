//
//  MavResourcePlanner.swift
//  PrismFlow
//
//  Created by Zhong Yu on 2026/12/24.
//

import Metal

/// Tracks accesses within one frame by logical ID. Indices start at zero and match `MavRenderPlan.passes`.
/// Lifetimes follow GPU order. CPU encoding alone cannot release a resource to its pool.
///
/// Example
///     let table = MavResourcePlanner().analyze(compilation)
///     print(table)
///     let lifetime = table[resourceID]
///     let planned = try MavResourcePlanner().plan(compilation)
struct MavResourcePlanner: Sendable {

    /// Owners that retain the resource after its final GPU read. Several deliveries can share one resource.
    enum Holder: Hashable, Sendable {
        case input(MavRenderPlan.Input)
        case output(MavRenderPlan.Output)
        /// The output retains the copied buffer. The copy pass reads the source texture without delivering it alongside the buffer.
        case readback(output: MavRenderPlan.Output, sourceID: String, passIndex: Int)
        case historySnapshot(stepID: String, name: String)
        case historyUpdate(stepID: String, name: String)
    }

    struct Lifetime: Hashable, Sendable {
        let resourceID: String
        let descriptor: MavResourceDescriptor
        /// Use the plan's working set, excluding external inputs, both history generations and unallocated temporary declarations.
        let isWorking: Bool

        /// Record in execution order. Coalesce repeated reads in a pass and count read-write access in both columns.
        fileprivate(set) var readPasses: [Int] = []
        fileprivate(set) var writePasses: [Int] = []
        fileprivate(set) var holders: Set<Holder> = []

        /// External inputs and previous snapshots have no writes this frame. Directly delivered results may have no GPU reads.
        var firstWrite: Int? { writePasses.first }
        var lastWrite: Int? { writePasses.last }
        var lastRead: Int? { readPasses.last }

        /// Final GPU access. An unread result still occupies its last writing pass.
        var lastAccess: Int? {
            guard let lastRead else { return lastWrite }
            guard let lastWrite else { return lastRead }
            return max(lastRead, lastWrite)
        }

        /// Compares within-frame intervals only. The next write must follow the previous result's final access in a later pass.
        /// Output, readback and history owners prevent overwriting the resource within this frame.
        func canReuse(before passIndex: Int) -> Bool {
            guard isWorking, holders.isEmpty, let lastAccess else { return false }
            return lastAccess < passIndex
        }
    }

    struct LifetimeTable: Equatable, Sendable {
        let passCount: Int
        let byResourceID: [String: Lifetime]

        subscript(resourceID: String) -> Lifetime? { byResourceID[resourceID] }

        /// List external resources first because they have no initial write. Sort results of one pass by ID.
        var ordered: [Lifetime] {
            byResourceID.values.sorted { lhs, rhs in
                let left = lhs.firstWrite ?? -1
                let right = rhs.firstWrite ?? -1
                return left == right ? lhs.resourceID < rhs.resourceID : left < right
            }
        }

        /// Keep delivered results in the working set for allocation. Their owners prevent later overwrites.
        var workingLifetimes: [Lifetime] { ordered.filter(\.isWorking) }
    }

    /// For a logical plan alone, identify readbacks by the compiler's dedicated copy passes.
    func analyze(_ plan: MavRenderPlan) -> LifetimeTable {
        analyze(plan, readbacks: nil)
    }

    /// Explicit capture bindings distinguish CGImage readbacks from ordinary buffers returned by custom operations.
    func analyze(_ compilation: MavRecipeCompiler.Compilation) -> LifetimeTable {
        analyze(compilation.plan, readbacks: compilation.readbacks)
    }
}

// MARK: - Access order and ownership

private extension MavResourcePlanner {
    func analyze(
        _ plan: MavRenderPlan,
        readbacks: [MavRenderPlan.Output: MavRecipeCompiler.Readback]?
    ) -> LifetimeTable {
        // MavRenderPlan already checked declarations, write-before-read ordering, and read-only constraints. Keep unused declarations for diagnostics.
        var records: [String: Lifetime] = [:]
        records.reserveCapacity(plan.resources.count)
        for (id, descriptor) in plan.resources {
            records[id] = Lifetime(resourceID: id, descriptor: descriptor,
                                   isWorking: plan.workingResourceIDs.contains(id))
        }

        // Use the descriptor's combined access sets for compute, color attachments, blit copies, and fills.
        for (index, pass) in plan.passes.enumerated() {
            for id in pass.reads { records[id]?.readPasses.append(index) }
            for id in pass.writes { records[id]?.writePasses.append(index) }
        }

        for (input, id) in plan.inputs {
            records[id]?.holders.insert(.input(input))
        }
        for item in plan.historyRequirements {
            records[item.previousID]?.holders.insert(.historySnapshot(stepID: item.stepID, name: item.name))
            records[item.currentID]?.holders.insert(.historyUpdate(stepID: item.stepID, name: item.name))
        }
        for (output, value) in plan.outputs {
            let id = value.resourceID
            let holder = outputHolder(output, value: value, lastWrite: records[id]?.lastWrite,
                                      plan: plan, readbacks: readbacks)
            records[id]?.holders.insert(holder)
        }
        return LifetimeTable(passCount: plan.passes.count, byResourceID: records)
    }

    func outputHolder(
        _ output: MavRenderPlan.Output,
        value: MavOperationValue,
        lastWrite: Int?,
        plan: MavRenderPlan,
        readbacks: [MavRenderPlan.Output: MavRecipeCompiler.Readback]?
    ) -> Holder {
        guard let index = lastWrite,
              case .buffer(let buffer) = value.descriptor, buffer.storageMode == .shared,
              case .blitCopy(let source, let destination, .textureToBuffer) = plan.passes[index].kind,
              destination == value.resourceID else {
            return .output(output)
        }
        if let readbacks {
            guard let copy = readbacks[output], copy.buffer == value, copy.textureID == source else {
                return .output(output)
            }
        } else if plan.passes[index].stepID != nil {
            // External operations can produce buffers through blits. Infer no delivery policy without a snapshot binding.
            return .output(output)
        }
        return .readback(output: output, sourceID: source, passIndex: index)
    }
}

// MARK: - Physical slot planning

extension MavResourcePlanner {
    /// Assign slots to working resources for this frame. Replanning ignores the previous mapping.
    /// With reuse disabled, give each resource a separate slot and keep execution order and checks identical.
    func plan(_ logicalPlan: MavRenderPlan, reuseEnabled: Bool = true) throws -> MavRenderPlan {
        try allocate(logicalPlan, lifetimes: analyze(logicalPlan), reuseEnabled: reuseEnabled)
    }

    /// Pass compiled transformations, capture layouts and statistics along to frame binding.
    func plan(
        _ compilation: MavRecipeCompiler.Compilation, reuseEnabled: Bool = true
    ) throws -> MavRecipeCompiler.Compilation {
        let planned = try allocate(compilation.plan, lifetimes: analyze(compilation), reuseEnabled: reuseEnabled)
        return MavRecipeCompiler.Compilation(plan: planned, transforms: compilation.transforms,
                                             readbacks: compilation.readbacks, operationCounts: compilation.operationCounts)
    }

    /// Both plans use the same executor. Estimate all slots held for one frame, excluding external inputs and history.
    struct ReuseComparison: Sendable {
        let withoutReuse: MavRenderPlan
        let withReuse: MavRenderPlan

        var savedWorkingBytes: Int {
            withoutReuse.estimatedWorkingBytes - withReuse.estimatedWorkingBytes
        }
    }

    func compareReuse(in logicalPlan: MavRenderPlan) throws -> ReuseComparison {
        let lifetimes = analyze(logicalPlan)
        return try ReuseComparison(
            withoutReuse: allocate(logicalPlan, lifetimes: lifetimes, reuseEnabled: false),
            withReuse: allocate(logicalPlan, lifetimes: lifetimes, reuseEnabled: true)
        )
    }
}

private extension MavResourcePlanner {
    /// Scan inclusive intervals in first-write order. A slot read for the last time in this pass becomes writable only
    /// in the next pass. Explicit read-write access keeps one resource ID and one mapping throughout.
    func allocate(
        _ logicalPlan: MavRenderPlan, lifetimes: LifetimeTable, reuseEnabled: Bool
    ) throws -> MavRenderPlan {
        var allocator = SlotAllocator()
        var mapping: [String: MavRenderPlan.Slot] = [:]
        mapping.reserveCapacity(logicalPlan.workingResourceIDs.count)
        var releases: [Int: [MavRenderPlan.Slot]] = [:]
        var cursor = 0

        for entry in lifetimes.workingLifetimes {
            guard let start = entry.firstWrite, let end = entry.lastAccess else {
                throw MavError.recipe(.missingInput, "Missing write position for working resource '\(entry.resourceID)'.")
            }
            while cursor < start {
                if let slots = releases.removeValue(forKey: cursor) {
                    for slot in slots { allocator.release(slot) }
                }
                cursor += 1
            }

            let slot = try allocator.reserve(entry.descriptor)
            mapping[entry.resourceID] = slot
            // An output can claim a free slot and must keep it intact. A readback source texture only needs to survive the copy.
            if reuseEnabled, entry.canReuse(before: lifetimes.passCount) {
                releases[end, default: []].append(slot)
            }
        }
        let layout = MavRenderPlan.SlotLayout(textures: allocator.textures, buffers: allocator.buffers, mapping: mapping)
        // Recheck slot compatibility, same-pass aliases, slot contents at every read, and all outputs. Empty passthroughs have a valid empty layout.
        return try MavRenderPlan(plan: logicalPlan, slots: layout)
    }

    /// Dimensions, format and storage mode must match. Combine usage flags before creating the physical texture.
    struct TextureKey: Hashable {
        let width: Int
        let height: Int
        let pixelFormat: MTLPixelFormat
        let storageMode: MTLStorageMode

        init(_ texture: MavTextureDescriptor) {
            width = texture.width
            height = texture.height
            pixelFormat = texture.pixelFormat
            storageMode = texture.storageMode
        }
    }

    /// Each planning run tracks its own free slots. Only descriptors and indices change. The planner manages no Metal objects.
    struct SlotAllocator {
        private(set) var textures: [MavTextureDescriptor] = []
        private(set) var buffers: [MavBufferDescriptor] = []
        private var freeTextures: [TextureKey: [Int]] = [:]
        private var freeBuffers: Set<Int> = []

        mutating func release(_ slot: MavRenderPlan.Slot) {
            switch slot {
            case .texture(let index):
                freeTextures[TextureKey(textures[index]), default: []].append(index)
            case .buffer(let index):
                freeBuffers.insert(index)
            }
        }

        mutating func reserve(_ descriptor: MavResourceDescriptor) throws -> MavRenderPlan.Slot {
            switch descriptor {
            case .texture(let texture): return .texture(try reserveTexture(texture))
            case .buffer(let buffer): return .buffer(try reserveBuffer(buffer))
            }
        }

        private mutating func reserveTexture(_ required: MavTextureDescriptor) throws -> Int {
            guard let index = freeTextures[TextureKey(required)]?.popLast() else {
                textures.append(required)
                return textures.count - 1
            }
            let existing = textures[index]
            let usage = existing.usage.union(required.usage)
            // A physical slot can hold different pixel types over time. Each logical resource still defines color, alpha, and other semantics.
            let content: MavTextureDescriptor.Content = existing.content == required.content ? existing.content : .data
            if usage != existing.usage || content != existing.content {
                textures[index] = try MavTextureDescriptor(
                    width: required.width, height: required.height, pixelFormat: required.pixelFormat,
                    usage: usage, storageMode: required.storageMode, content: content
                )
            }
            return index
        }

        /// Reuse entire buffers without changing shader offsets. Prefer the free slot requiring the least growth.
        /// For equal growth, save larger slots for later requests and break remaining ties by index.
        private mutating func reserveBuffer(_ required: MavBufferDescriptor) throws -> Int {
            var best: (growth: Int, capacity: Int, index: Int)?
            var selected = required
            for index in freeBuffers {
                let existing = buffers[index]
                guard existing.storageMode == required.storageMode else { continue }
                let merged = try MavBufferDescriptor(
                    length: max(existing.length, required.length),
                    alignment: max(existing.alignment, required.alignment),
                    storageMode: required.storageMode
                )
                let rank = (merged.alignedLength - existing.alignedLength, merged.alignedLength, index)
                if let best, best <= rank { continue }
                best = rank
                selected = merged
            }
            guard let best else {
                buffers.append(required)
                return buffers.count - 1
            }
            freeBuffers.remove(best.index)
            buffers[best.index] = selected
            return best.index
        }
    }
}

// MARK: - Resource lifetimes

extension MavResourcePlanner.LifetimeTable: CustomStringConvertible {
    /// Read alongside `plan.executionOrder`. Empty columns indicate no access. Retention uses no pass index.
    var description: String {
        func index(_ value: Int?) -> String { value.map(String.init) ?? "-" }
        var lines = ["resource | scope | firstWrite | lastRead | lastWrite | lastAccess | readers | holders"]
        for entry in ordered {
            let scope = entry.isWorking ? "working" : (entry.holders.isEmpty ? "unused" : "external")
            let readers = entry.readPasses.map(String.init).joined(separator: ",")
            let holders = entry.holders.map(\.label).sorted().joined(separator: ", ")
            lines.append([
                entry.resourceID, scope, index(entry.firstWrite), index(entry.lastRead),
                index(entry.lastWrite), index(entry.lastAccess),
                readers.isEmpty ? "-" : readers, holders.isEmpty ? "-" : holders
            ].joined(separator: " | "))
        }
        return lines.joined(separator: "\n")
    }
}

private extension MavResourcePlanner.Holder {
    var label: String {
        func outputName(_ output: MavRenderPlan.Output) -> String {
            switch output {
            case .primary: return "primary"
            case .named(let name): return "named(\(name))"
            }
        }
        switch self {
        case .input(.source(let plane)): return "source[\(plane)]"
        case .input(.named(let name, let plane)): return "input(\(name))[\(plane)]"
        case .input(.resource(let name)): return "resource(\(name))"
        case .output(let output): return "output \(outputName(output))"
        case .readback(let output, let source, let index):
            return "readback \(outputName(output)) ← \(source) [\(index)]"
        case .historySnapshot(let step, let name): return "history.previous(\(step), \(name))"
        case .historyUpdate(let step, let name): return "history.current(\(step), \(name))"
        }
    }
}
