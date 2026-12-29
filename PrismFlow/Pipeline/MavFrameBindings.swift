import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal

extension MavOutputRequest {
    var target: MavRecipeCompiler.Target {
        let encoding: MavRecipeCompiler.Target.Encoding
        switch format {
        case .image: encoding = .cgImage
        case .texture, .videoFrame: encoding = .encoded(format: .bgra8Unorm, transfer: .sRGB, alpha: .premultiplied)
        case .analysis: encoding = .working
        }
        return .init(size: size, crop: crop, sampling: processAtSourceSize ? .sourcePixels : .outputPixels,
                     mirrored: mirrored, encoding: encoding)
    }
}

/// Constructed once before enqueueing and read-only on the encoding queue. The plan cache never retains it.
final class MavFrameBindings: @unchecked Sendable {
    typealias Compiler = MavRecipeCompiler
    let registry: MavFilterRegistry
    var legacy: [String: MavFilterRegistry.MavPreparedStep] = [:]
    var operations: [String: MavFilterRegistry.PreparedOperation] = [:]
    var luts: [String: MavRenderResourceStore.MavLUT] = [:]
    var textures: [String: MTLTexture] = [:]
    var uploads: [String: (CGImage, Int, Int)] = [:]
    var retained: [Any] = []
    var steps: [String: Compiler.Step] = [:]

    init(registry: MavFilterRegistry) { self.registry = registry }

    func resolve(_ step: Compiler.Step) throws -> MavOperationDescriptor? {
        guard case .filter(.custom(let id, let data)) = step.kind else { return nil }
        if let prepared = try registry.operation(step, id: id, data: data) {
            operations[step.id] = prepared
            return prepared.descriptor
        }
        legacy[step.id] = try registry.prepare(id: id, parameterData: data, nodeIndex: step.nodeIndex)
        return try .image(step, kernel: id, layout: { .init(outputs: ["output": .texture($0)]) },
                          passes: { e, image in
            try e.compute("external", dispatch: .image2D(width: image.width, height: image.height), [
                .texture(try e.inputID(), index: 0, access: .read),
                .texture(try e.outputID(), index: 1, access: .write)
            ])
        })
    }

    func input(_ frame: MavImageFrame, id: String, pipeline: MavRenderPipeline,
               uploadSize: (Int, Int)?) throws -> Compiler.Source {
        retained.append(frame)
        let texture: MTLTexture
        let color: MavFrameColor
        let orientation = frame.orientation
        switch frame.storage {
        case .image(let image):
            let (w, h) = uploadSize ?? (image.width, image.height)
            uploads[id] = (image, w, h)
            let descriptor = try MavTextureDescriptor(width: w, height: h, pixelFormat: .bgra8Unorm,
                usage: .shaderRead, content: .image(transfer: .sRGB, alpha: .premultiplied))
            return .value(try .init(resourceID: id, descriptor: .texture(descriptor)), orientation: orientation)
        case .texture(let source, let description):
            guard source.device === pipeline.context.device else { throw MavError.inputTextureDeviceMismatch }
            guard source.textureType == .type2D, !source.isFramebufferOnly, source.storageMode != .memoryless,
                  source.usage == .unknown || source.usage.contains(.shaderRead), !description.videoRange else {
                throw MavError.unsupportedInput("Unsupported input texture type, usage, or extent.")
            }
            texture = source
            color = description
        case .pixelBuffer(let buffer, let fallback):
            let mapping = try pipeline.video.mapInputTextures(from: buffer, fallbackColor: fallback)
            retained.append(mapping.refs)
            texture = mapping.planes[0]
            color = mapping.color
            if mapping.planes.count == 2 {
                let chroma = mapping.planes[1]
                let y = try MavTextureDescriptor(width: texture.width, height: texture.height, pixelFormat: .r8Unorm,
                                                 usage: .shaderRead, content: .lumaPlane)
                let uv = try MavTextureDescriptor(width: chroma.width, height: chroma.height, pixelFormat: .rg8Unorm,
                                                  usage: .shaderRead, content: .chromaPlane)
                textures[id] = texture
                textures[id + "/chroma"] = chroma
                return .nv12(luma: .init(resourceID: id, texture: y), chroma: .init(resourceID: id + "/chroma", texture: uv),
                             color: color, orientation: orientation)
            }
        }
        let spec = try MavTextureDescriptor(width: texture.width, height: texture.height, pixelFormat: texture.pixelFormat,
            usage: .shaderRead, content: .image(transfer: color.transfer, alpha: color.alpha))
        textures[id] = texture
        return .value(try .init(resourceID: id, descriptor: .texture(spec)), orientation: orientation)
    }

    func outer(_ texture: MTLTexture, name: String, type: MavRecipeValueType?) throws -> Compiler.Source {
        let id = "~outer/" + name
        let mask = type == .mask || (type == nil && texture.pixelFormat == .r8Unorm)
        guard texture.textureType == .type2D, mask || type == .luminance || texture.pixelFormat == .rgba16Float else {
            throw MavError.invalidRenderResource(id: name, reason: "A layer requires a 2D RGBA16Float working texture.")
        }
        let content: MavTextureDescriptor.Content = mask ? .mask :
            (type == .luminance ? .luminance : .image(transfer: .linear, alpha: .premultiplied))
        let desc = try MavTextureDescriptor(width: texture.width, height: texture.height,
                                            pixelFormat: texture.pixelFormat, usage: .shaderRead, content: content)
        textures[id] = texture
        return .value(try .init(resourceID: id, descriptor: .texture(desc)))
    }
}

struct MavFrameSubmission: @unchecked Sendable {
    let id: UInt64
    let primary: MavImageFrame
    let bindings: MavFrameBindings
    let compilation: MavRecipeCompiler.Compilation
    let requests: [String: MavOutputRequest]
    let history: MavHistoryStore.Ticket?
    let crop: CGRect
    let info: MavRenderPlanInfo
    let started: TimeInterval
}

extension MavRenderPipeline {
    /// Delivery IDs are independent of recipe ports so one result can feed several targets.
    func selected(_ recipe: MavRenderRecipe, outputs: [String: MavOutputRequest]) throws -> MavRenderRecipe {
        try recipe.validateReferences()
        var copy = recipe
        copy.outputs.removeAll()
        for (id, request) in outputs {
            guard MavRenderRecipe.isValidName(id) else { throw MavError.recipe(.invalidName, "Invalid output name.", port: id) }
            copy.outputs[id] = try recipe.selectedOutput(id: request.outputID)
        }
        return copy
    }

    func prepareFrame(
        id: UInt64, primary: MavImageFrame, named: [String: MavImageFrame], recipe: MavRenderRecipe,
        outputs: [String: MavOutputRequest], reuse: Bool, sessionHistory: MavHistoryStore? = nil,
        resources snapshot: MavRenderResourceStore.MavSnapshot? = nil
    ) throws -> MavFrameSubmission {
        let started = ProcessInfo.processInfo.systemUptime
        let selected = try selected(recipe, outputs: outputs)
        let targets = Dictionary(uniqueKeysWithValues: outputs.map { (MavRenderPlan.Output.named($0.key), $0.value.target) })
        let resources = snapshot ?? store.inventory()
        let limit = pool.dimensionLimit
        let bindings = MavFrameBindings(registry: registry)
        let compiler = MavRecipeCompiler { try bindings.resolve($0) }
        var required: Set<String> = []
        var uploadSize: (Int, Int)?
        var ticket = sessionHistory?.ticket(time: primary.timestamp)
        if sessionHistory == nil, !outputs.values.allSatisfy({ $0.format == .image }) {
            switch primary.storage {
            case .image: break
            default: ticket = primary.blcHistory?.plannedHistory.ticket(time: primary.timestamp)
            }
        }

        func compile() throws -> (MavRecipeCompiler.Compilation, Bool) {
            let prepared = try compiler.prepare(recipe: selected, targets: targets) { key, type in
                switch key {
                case .source:
                    return try bindings.input(primary, id: "~source", pipeline: self, uploadSize: uploadSize)
                case .named(let name, _):
                    guard let frame = named[name] else { return nil }
                    required.insert(name)
                    return try bindings.input(frame, id: "~input/\(name.utf8.count):\(name)", pipeline: self, uploadSize: nil)
                case .resource(let name):
                    guard let texture = resources.outerTextures[name] else {
                        throw MavError.renderResourceNotFound(kind: "OuterTexture", id: name)
                    }
                    return try bindings.outer(texture, name: name, type: type)
                }
            }
            for step in prepared.steps {
                bindings.steps[step.id] = step
                if case .filter(.lut(let id, _)) = step.kind {
                    guard let lut = resources.luts[id] else { throw MavError.renderResourceNotFound(kind: "LUT", id: id) }
                    bindings.luts[step.id] = lut
                }
            }
            let key = MavRenderPlanCache.Key(recipe: selected, sources: prepared.sources, targets: targets, reuse: reuse)
            return try planCache.resolve(key) {
                try MavResourcePlanner().plan(prepared.expand(), reuseEnabled: reuse)
            }
        }

        var (compiled, hit) = try compile()
        func estimate(_ plan: MavRenderPlan) throws -> (input: Int, extra: Int, total: Int) {
            var input = 0
            for (key, id) in plan.inputs {
                if case .resource = key { continue }
                guard let spec = plan.resources[id] else { continue }
                let (sum, overflow) = input.addingReportingOverflow(spec.estimatedBytes)
                guard !overflow else { throw MavError.render("Input memory estimate overflow.") }
                input = sum
            }
            // When one encoded texture supplies both a native texture and video, make a separate copy for video.
            var video: Set<String> = []
            var exported: Set<String> = []
            var overhead: [Int] = []
            for (name, request) in outputs {
                guard let value = plan.outputs[.named(name)] else { continue }
                switch request.format {
                case .videoFrame: video.insert(value.resourceID)
                case .texture, .analysis: exported.insert(value.resourceID)
                case .image: break
                }
            }
            for id in video {
                guard case .texture(let texture) = plan.resources[id] else { continue }
                if exported.contains(id) || texture.usage.contains(.renderTarget) {
                    overhead.append(texture.estimatedBytes)
                }
            }
            for item in plan.historyRequirements {
                guard case .texture(let texture) = item.requirement.descriptor else { continue }
                let stride = try MavBufferDescriptor(length: texture.estimatedBytes / texture.height, alignment: 256)
                let (length, overflow) = stride.alignedLength.multipliedReportingOverflow(by: texture.height)
                guard !overflow else { throw MavError.render("History texture initialization memory estimate overflow.") }
                overhead.append(length)
            }
            var total = input
            for amount in [plan.estimatedWorkingBytes, plan.estimatedHistoryBytes] + overhead {
                let (next, overflow) = total.addingReportingOverflow(amount)
                guard !overflow else { throw MavError.render("Working resource memory estimate overflow.") }
                total = next
            }
            return (input, total - input - plan.estimatedWorkingBytes - plan.estimatedHistoryBytes, total)
        }
        var usage = try estimate(compiled.plan)
        // Downsample only an eligible primary CGImage. Preserve the full field of view and apply EXIF orientation and crop in the geometry pass.
        if case .image(let image) = primary.storage, bindings.uploads["~source"] != nil,
           usage.total > budget || max(image.width, image.height) > limit {
            var w = 1
            var h = 1
            for request in outputs.values {
                guard case .pixel(let width, let height) = request.size, !request.processAtSourceSize else {
                    w = image.width
                    h = image.height
                    break
                }
                let a = ceil(CGFloat(width) / recipe.crop.width / request.crop.width)
                let b = ceil(CGFloat(height) / recipe.crop.height / request.crop.height)
                let swap = (5...8).contains(primary.orientation.rawValue)
                w = max(w, Int(min(CGFloat(image.width), swap ? b : a)))
                h = max(h, Int(min(CGFloat(image.height), swap ? a : b)))
            }
            if w < image.width || h < image.height {
                uploadSize = (w, h)
                bindings.retained.removeAll()
                (compiled, hit) = try compile()
                usage = try estimate(compiled.plan)
            }
        }
        for resource in compiled.plan.resources.values {
            if case .texture(let desc) = resource, max(desc.width, desc.height) > limit {
                throw MavError.invalidTextureSize(width: desc.width, height: desc.height, limit: limit)
            }
        }
        let plan = compiled.plan
        guard usage.total <= budget else {
            throw MavError.render("Estimated \(usage.total) bytes per frame exceeds the \(budget) byte budget (inputs \(usage.input), slots \(plan.estimatedWorkingBytes), history \(plan.estimatedHistoryBytes), temporary copies \(usage.extra)).")
        }
        let info = MavRenderPlanInfo(compilation: compiled, inputNames: required,
                                     textureSlots: plan.slots?.textures.count ?? 0, bufferSlots: plan.slots?.buffers.count ?? 0,
                                     passCount: plan.passes.count, readbackCount: compiled.readbackCount,
                                     workingBytes: plan.estimatedWorkingBytes, inputBytes: usage.input,
                                     historyBytes: plan.estimatedHistoryBytes, auxiliaryBytes: usage.extra,
                                     estimatedBytes: usage.total, cacheHit: hit)
        return .init(id: id, primary: primary, bindings: bindings, compilation: compiled, requests: outputs,
                     history: ticket, crop: recipe.crop, info: info, started: started)
    }
}

extension MavRenderPipeline {
    /// Wait only for the video inputs selected by the compiler. Size-dependent passes expand later.
    func requiredInputs(_ recipe: MavRenderRecipe, _ outputs: [String: MavOutputRequest]) throws -> Set<String> {
        try recipe.validateReferences()
        guard !outputs.isEmpty else { return [] }
        let inventory = store.inventory()
        let selected = try selected(recipe, outputs: outputs)
        let bindings = MavFrameBindings(registry: registry)
        let compiler = MavRecipeCompiler { try bindings.resolve($0) }
        let targets = Dictionary(uniqueKeysWithValues: outputs.map { (MavRenderPlan.Output.named($0.key), $0.value.target) })
        let image = try MavTextureDescriptor(width: 1, height: 1)
        var names = Set<String>()
        let preparation = try compiler.prepare(recipe: selected, targets: targets) { key, type in
            switch key {
            case .resource(let name):
                guard let texture = inventory.outerTextures[name] else {
                    throw MavError.renderResourceNotFound(kind: "OuterTexture", id: name)
                }
                return try bindings.outer(texture, name: name, type: type)
            case .named(let name, _): names.insert(name)
            case .source: break
            }
            return .value(try .init(resourceID: "probe", descriptor: .texture(image)))
        }
        for step in preparation.steps {
            if case .filter(.lut(let id, _)) = step.kind, inventory.luts[id] == nil {
                throw MavError.renderResourceNotFound(kind: "LUT", id: id)
            }
        }
        return names
    }
}
