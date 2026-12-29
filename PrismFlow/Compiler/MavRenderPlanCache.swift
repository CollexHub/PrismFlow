import Foundation

/// Each renderer owns a cache isolated by device, default library and fixed registry.
/// Stores logical descriptors and slots only. Input objects, external pipelines, LUTs and frame parameter closures stay outside the cache.
final class MavRenderPlanCache: @unchecked Sendable {
    typealias Compiler = MavRecipeCompiler
    struct Key: Equatable {
        let recipe: MavRenderRecipe
        let sources: [Compiler.Input: Compiler.Source]
        let targets: [Compiler.Output: Compiler.Target]
        let reuse: Bool

        init(recipe: MavRenderRecipe, sources: [Compiler.Input: Compiler.Source],
             targets: [Compiler.Output: Compiler.Target], reuse: Bool) {
            self.recipe = Self.layout(recipe)
            self.sources = sources
            self.targets = targets
            self.reuse = reuse
        }

        // Selection already validated parameters. Keep bypass and layout fields. Conservatively key external operations by all parameters.
        private static func layout(_ recipe: MavRenderRecipe) -> MavRenderRecipe {
            var copy = recipe
            for i in copy.effects.indices {
                let kind = copy.effects[i].kind
                switch kind {
                case .exposure(let value): copy.effects[i].kind = .exposure(value == 0 ? 0 : 1)
                case .llie(let p): copy.effects[i].kind = .llie(.init(intensity: p.intensity == 0 || p.gamma == 1 || p.maxGain == 1 ? 0 : 1))
                case .hlc(let p): copy.effects[i].kind = .hlc(.init(intensity: p.intensity == 0 || p.threshold == 1 || p.compression == 0 ? 0 : 1))
                case .blc(let p): copy.effects[i].kind = .blc(.init(intensity: p.isBypassed ? 0 : 1))
                case .dcp(let p): copy.effects[i].kind = .dcp(.init(strength: p.isBypassed ? 0 : 1))
                case .lut(let id, let value): copy.effects[i].kind = .lut(id, value == 0 ? 0 : 1)
                case .blend(let mode, let opacity): copy.effects[i].kind = .blend(mode: mode, opacity: opacity == 0 ? 0 : 1)
                case .composite(let p): copy.effects[i].kind = .composite(.init(opacity: p.opacity == 0 ? 0 : 1))
                case .subrecipe(let id, let body, let output):
                    copy.effects[i].kind = .subrecipe(definitionID: id, body: layout(body), output: output)
                case .custom, .gaussianBlur: break
                }
            }
            return copy
        }
    }

    private let lock = NSLock()
    private let capacity: Int
    private var entries: [(Key, Compiler.Compilation)] = []
    private var generation: UInt64 = 0

    init(capacity: Int = 16) { self.capacity = max(1, capacity) }

    func resolve(_ key: Key, build: () throws -> Compiler.Compilation) throws -> (Compiler.Compilation, Bool) {
        let (epoch, cached, reason) = lock.withLock { () -> (UInt64, Compiler.Compilation?, String) in
            if let i = entries.firstIndex(where: { $0.0 == key }) {
                let hit = entries.remove(at: i)
                entries.append(hit)
                return (generation, hit.1, "")
            }
            guard let prior = entries.last?.0 else { return (generation, nil, "cold start") }
            if prior.sources != key.sources { return (generation, nil, "input specifications changed") }
            if prior.targets != key.targets { return (generation, nil, "output specifications changed") }
            return (generation, nil, prior.reuse == key.reuse ? "operation layout or branches changed" : "reuse policy changed")
        }
        if let cached {
            MavLog.debug(Self.self, "Render plan cache hit.")
            return (cached, true)
        }
        let result = try build()
        lock.withLock {
            guard epoch == generation else { return }
            entries.removeAll { $0.0 == key }
            if entries.count >= capacity { entries.removeFirst() }
            entries.append((key, result))
        }
        MavLog.debug(Self.self, "Recompiled the render plan (\(reason)). Working resources use \(result.plan.estimatedWorkingBytes) bytes.")
        return (result, false)
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
            generation &+= 1
        }
    }
}
