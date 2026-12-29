import CoreGraphics
import CoreMedia
import Foundation

public extension MavRenderer {
    func makeSession(recipe: MavRenderRecipe, primaryInput: String = "source",
                     synchronization: MavFrameSyncOptions = .init()) throws -> MavRenderSession {
        try MavRenderSession(renderer: self, recipe: recipe, primary: primaryInput, options: synchronization)
    }
}

public enum MavSubmissionStatus: Sendable {
    case accepted(frameID: UInt64, skippedOutputs: [String])
    case dropped(String)
    case rejected(String)
}

public enum MavSessionEvent: Sendable {
    case rendered(UInt64, matches: [String: MavFrameMatch], elapsedSeconds: TimeInterval)
    case failed(UInt64, Error)
    case dropped(UInt64, String)
    case cancelled(UInt64)
    case consumerFailed(String, UInt64, Error)
    case updateFailed(Error)
}

/// Submission returns admission status synchronously. A private serial queue protects state. Each output delivers to its async consumer in order.
public final class MavRenderSession: @unchecked Sendable {
    public enum State: Sendable { case idle, prepared, running, flushing, finishing, finished, failed, cancelled }
    private typealias Sample = MavFrameSynchronizer.Sample
    private typealias Lane = MavOutputDispatcher
    private typealias Snapshot = MavRenderResourceStore.MavSnapshot

    public let renderer: MavRenderer
    public let primaryInput: String
    private var pipeline: MavRenderPipeline { renderer.pipeline }
    private let queue = DispatchQueue(label: "PrismFlow.Session")
    private let events = DispatchQueue(label: "PrismFlow.Session.Events")
    private let frames = DispatchGroup()
    private var phase: State = .idle
    private var sync: MavFrameSynchronizer
    private let history = MavHistoryStore()
    private var recipe: MavRenderRecipe
    private var validRecipe: MavRenderRecipe
    private var revision: UInt64 = 0
    private var required: [Set<String>: Set<String>] = [:]
    private var lanes: [String: Lane] = [:]
    private var closing: [String: Lane] = [:]
    private var detach: [String: @Sendable () -> Void] = [:]
    private var handler: (@Sendable (MavSessionEvent) -> Void)?
    private var ending: Task<Void, Error>?

    private struct Capture {
        let token: UUID
        let id: String
        let request: MavOutputRequest
        let continuation: CheckedContinuation<CGImage, Error>
    }
    private var captureRequest: Capture?
    private var capturing: UInt64?

    private struct Frame {
        let id: UInt64
        let primary: Sample
        let group: [String: Sample]?
        let inputs: Set<String>
        let lanes: [String: Lane]
        let outputs: [String: MavOutputRequest]
        let recipe: MavRenderRecipe
        let revision: UInt64
        let resources: Snapshot
        let deadline: DispatchTime
        let cancellation = Progress(totalUnitCount: 1)
    }

    private struct Completion {
        let frame: Frame
        let matches: [String: MavFrameMatch]
        let crop: CGRect
        let result: Result<MavFrameResult, Error>
        var drop: String?
    }

    private var waiting: [Frame] = []
    private var order: [UInt64] = []
    private var completed: [UInt64: Completion] = [:]
    private var submitted: [UInt64: Progress] = [:]

    fileprivate init(renderer: MavRenderer, recipe: MavRenderRecipe, primary: String,
                     options: MavFrameSyncOptions) throws {
        guard MavRenderRecipe.isValidName(primary) else { throw MavError.recipe(.invalidName, "Invalid primary input name.") }
        try recipe.validateReferences()
        if case .fallback(let other) = options.missing { try other.validateReferences() }
        self.renderer = renderer
        self.primaryInput = primary
        self.recipe = recipe
        self.validRecipe = recipe
        self.sync = try .init(options)
    }

    deinit {
        captureRequest?.continuation.resume(throwing: CancellationError())
        for action in detach.values { action() }
    }

    /// Estimates each output separately, counting shared resources per consumer. Excludes frames retained after callbacks return.
    public var workload: (outstanding: Int, waiting: Int, historyBytes: Int,
                          outputs: [String: (count: Int, bytes: Int)]) {
        queue.sync {
            let consumers = lanes.merging(closing) { current, _ in current }
            return (order.count, waiting.count, history.estimatedBytes, consumers.mapValues(\.usage))
        }
    }

    public var state: State { queue.sync { phase } }

    /// Serial event delivery. Each accepted primary frame ends with exactly one rendered, failed, dropped or cancelled event.
    public var onEvent: (@Sendable (MavSessionEvent) -> Void)? {
        get { queue.sync { handler } }
        set { queue.sync { handler = newValue } }
    }

    private func emit(_ event: MavSessionEvent) {
        if let handler { events.async { handler(event) } }
    }

    private func editable() throws {
        guard phase == .idle || phase == .prepared || phase == .running else {
            throw MavError.render("The session cannot change bindings or recipes in its current state.")
        }
    }

    private func install(_ id: String, request: MavOutputRequest, policy: MavDeliveryPolicy,
                         useDeliveryName: Bool = true, detach action: (@Sendable () -> Void)? = nil,
                         close: @escaping @Sendable () async throws -> Void = {},
                         consume: @escaping Lane.Sink) throws {
        try queue.sync {
            try editable()
            guard lanes[id] == nil, closing[id] == nil, captureRequest?.id != id else {
                throw MavError.recipe(.duplicateOutput, "Output is already bound or draining.", port: id)
            }
            var request = request
            if useDeliveryName && request.outputID == nil && !recipe.outputs.isEmpty { request.outputID = id }
            _ = try pipeline.selected(recipe, outputs: [id: request])
            if phase != .idle { _ = try pipeline.requiredInputs(recipe, [id: request]) }
            lanes[id] = try Lane(request: request, policy: policy, sink: consume, close: close) { [weak self] frame, error in
                guard let self else { return }
                self.queue.async { self.emit(.consumerFailed(id, frame, error)) }
            }
            detach[id] = action
            required.removeAll()
        }
    }

    public func bindOutput(_ id: String, request: MavOutputRequest, policy: MavDeliveryPolicy,
                           consume: @escaping @Sendable (MavSessionDelivery) async throws -> Void) throws {
        try install(id, request: request, policy: policy, useDeliveryName: false, consume: consume)
    }

    public func bindVideo(_ id: String, to writer: any MavVideoFrameWriter, size: MavRenderSize = .source,
                          capacity: Int = 4, outputID: String? = nil) throws {
        let request = MavOutputRequest(.videoFrame, outputID: outputID, size: size, processAtSourceSize: true)
        try install(id, request: request, policy: .ordered(capacity: capacity), close: { try await writer.finish() }) { item in
            guard case .videoFrame(let frame) = item.value else { throw MavError.render("Expected a video frame.") }
            try await writer.append(frame)
        }
    }

    public func bindAnalysis(_ id: String, outputID: String? = nil,
                             consume: @escaping @Sendable (MavSessionDelivery) async throws -> Void) throws {
        try install(id, request: .init(.analysis, outputID: outputID), policy: .latest, consume: consume)
    }

    @MainActor
    public func bindPreview(_ id: String, to view: MavPreviewView, size: MavRenderSize = .source,
                            outputID: String? = nil) throws {
        guard view.renderer === renderer else { throw MavError.render("The session and preview must share a renderer.") }
        let token = UUID()
        try view.attach(token)
        do {
            let request = MavOutputRequest(.texture, outputID: outputID, size: size, processAtSourceSize: true)
            try install(id, request: request, policy: .latest, detach: { [weak view] in
                Task { @MainActor [weak view] in view?.detach(token) }
            }) { [weak view] item in
                guard case .texture(let texture) = item.value else { throw MavError.render("Expected a preview texture.") }
                await view?.display(texture, token: token)
            }
        } catch {
            view.detach(token)
            throw error
        }
    }

    public func prepare() async throws {
        try queue.sync {
            guard phase == .idle || phase == .prepared else { throw MavError.render("The session has already started or ended.") }
            let outputs = lanes.mapValues(\.request)
            let names = try pipeline.requiredInputs(recipe, outputs)
            required[Set(outputs.keys)] = names
            phase = .prepared
        }
    }

    public func start() throws {
        try queue.sync {
            guard phase == .prepared else { throw MavError.render("Prepare the session first.") }
            phase = .running
        }
    }

    /// Checks structure and resources immediately. A size check on the first frame can restore the last compilable recipe.
    public func update(recipe next: MavRenderRecipe) throws {
        try queue.sync {
            try editable()
            var outputs = lanes.mapValues(\.request)
            if let captureRequest { outputs[captureRequest.id] = captureRequest.request }
            let names = try pipeline.requiredInputs(next, outputs)
            var keep = next.requiredInputNames.union(validRecipe.requiredInputNames)
            for pending in waiting { keep.formUnion(pending.inputs) }
            if case .fallback(let other) = sync.options.missing { keep.formUnion(other.requiredInputNames) }
            sync.retain(keep)
            revision &+= 1
            recipe = next
            required = [Set(outputs.keys): names]
        }
    }

    /// Requests the next accepted primary frame. Each session supports one outstanding capture.
    public func capture(_ id: String, size: MavRenderSize = .source, outputID: String? = nil) async throws -> CGImage {
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.sync {
                    do {
                        try Task.checkCancellation()
                        guard phase == .running, captureRequest == nil, lanes[id] == nil, closing[id] == nil else {
                            throw MavError.render("The session is not running or the snapshot conflicts with an existing delivery.")
                        }
                        let port = outputID ?? (recipe.outputs.isEmpty ? nil : id)
                        let request = MavOutputRequest(.image, outputID: port, size: size, processAtSourceSize: true)
                        _ = try pipeline.requiredInputs(recipe, [id: request])
                        captureRequest = Capture(token: token, id: id, request: request, continuation: continuation)
                        required.removeAll()
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            self.queue.async {
                if self.captureRequest?.token == token { self.endCapture(.failure(CancellationError())) }
            }
        }
    }

    private func endCapture(_ result: Result<CGImage, Error>) {
        let pending = captureRequest
        captureRequest = nil
        capturing = nil
        pending?.continuation.resume(with: result)
    }

    @discardableResult
    public func submit(_ frame: MavImageFrame, to input: String, frameID: UInt64? = nil) -> MavSubmissionStatus {
        queue.sync {
            guard phase == .running else { return .rejected("The session is not running.") }
            guard MavRenderRecipe.isValidName(input) else { return .rejected("Invalid input name.") }
            let id = pipeline.scheduler.nextFrameID()
            let sample = Sample(id: frameID ?? id, frame: frame)
            if input == primaryInput { return accept(sample, id: id, group: nil) }
            var allowed = recipe.requiredInputNames
            if case .fallback(let alternate) = sync.options.missing { allowed.formUnion(alternate.requiredInputNames) }
            guard allowed.contains(input) || waiting.contains(where: { $0.inputs.contains(input) }) else {
                return .rejected("The recipe does not declare this input.")
            }
            guard sync.remember(sample, as: input) else { return .dropped("Auxiliary frame is duplicate, stale, or missing a valid timestamp.") }
            pump()
            return .accepted(frameID: sample.id, skippedOutputs: [])
        }
    }

    /// The host pairs offline inputs. A missing input fails immediately without waiting for auxiliary video.
    @discardableResult
    public func submitGroup(_ primary: MavImageFrame, namedInputs: [String: MavImageFrame],
                            frameID: UInt64? = nil) -> MavSubmissionStatus {
        queue.sync {
            guard phase == .running else { return .rejected("The session is not running.") }
            let id = pipeline.scheduler.nextFrameID()
            let sample = Sample(id: frameID ?? id, frame: primary)
            return accept(sample, id: id, group: namedInputs.mapValues { Sample(id: sample.id, frame: $0) })
        }
    }

    private func accept(_ primary: Sample, id: UInt64, group: [String: Sample]?) -> MavSubmissionStatus {
        guard order.count < sync.options.capacity else { return .rejected("Session queue is full.") }
        var selected: [String: Lane] = [:]
        var skipped = [String]()
        var accepted = false
        defer { if !accepted { selected.values.forEach { $0.discard() } } }
        for (name, lane) in lanes {
            if lane.reserve() { selected[name] = lane }
            else if case .ordered = lane.policy { return .rejected("Output queue '\(name)' is full.") }
            else { skipped.append(name) }
        }
        var outputs = selected.mapValues(\.request)
        let capture = capturing == nil ? captureRequest : nil
        if let capture { outputs[capture.id] = capture.request }
        guard !outputs.isEmpty else { return .dropped("No output can accept this frame.") }
        do {
            let key = Set(outputs.keys)
            let inputs = try required[key] ?? pipeline.requiredInputs(recipe, outputs)
            if required.count >= 16 { required.removeAll() }
            required[key] = inputs
            if let group, !inputs.subtracting([primaryInput]).isSubset(of: group.keys) {
                return .rejected("The offline frame group is missing an active input.")
            }
            guard sync.advance(primary) else { return .dropped("Duplicate primary frame or decreasing timestamp. Reset the stream after seeking.") }
            if capture != nil { capturing = id }
            let frame = Frame(id: id, primary: primary, group: group, inputs: inputs, lanes: selected,
                              outputs: outputs, recipe: recipe, revision: revision, resources: pipeline.store.inventory(),
                              deadline: .now() + sync.options.maximumWait)
            accepted = true
            frames.enter()
            waiting.append(frame)
            order.append(id)
            pump()
            if waiting.contains(where: { $0.id == id }) {
                queue.asyncAfter(deadline: frame.deadline) { self.pump() }
            }
            return .accepted(frameID: id, skippedOutputs: skipped.sorted())
        } catch {
            if capture != nil { endCapture(.failure(error)) }
            return .rejected(error.localizedDescription)
        }
    }

    private func pump() {
        while let frame = waiting.first {
            let expired = frame.deadline <= .now() || phase != .running
            let options = sync.options
            var latest = false
            if expired, case .useLatest = options.missing { latest = true }
            var matches = [primaryInput: frame.primary.match(.primary, to: frame.primary)]
            var named: [String: MavImageFrame] = [:]

            func collect(_ names: Set<String>) -> Bool {
                for name in names {
                    if name == primaryInput {
                        named[name] = frame.primary.frame
                    } else if let sample = frame.group?[name] {
                        named[name] = sample.frame
                        matches[name] = sample.match(.explicit, to: frame.primary)
                    } else if let (sample, match) = sync.find(name, for: frame.primary, allowLatest: latest) {
                        named[name] = sample.frame
                        matches[name] = match
                    } else { return false }
                }
                return true
            }

            var active = frame.recipe
            var fallback = false
            let ready = collect(frame.inputs)
            if !ready && !expired { return }
            waiting.removeFirst()
            do {
                if !ready {
                    if case .fallback(let alternate) = options.missing {
                        active = alternate
                        fallback = true
                        named.removeAll()
                        matches = [primaryInput: frame.primary.match(.primary, to: frame.primary)]
                        guard try collect(pipeline.requiredInputs(active, frame.outputs)) else {
                            throw MavError.render("The fallback recipe is missing an input.")
                        }
                    } else {
                        let reason = "Timed out waiting for an auxiliary frame."
                        if case .fail = options.missing { throw MavError.render(reason) }
                        complete(.init(frame: frame, matches: matches, crop: active.crop,
                                       result: .failure(MavError.render(reason)), drop: reason))
                        continue
                    }
                }
                let submission = try pipeline.prepareFrame(id: frame.id, primary: frame.primary.frame, named: named,
                                                            recipe: active, outputs: frame.outputs, reuse: true,
                                                            sessionHistory: history, resources: frame.resources)
                if !fallback && revision == frame.revision { validRecipe = active }
                submitted[frame.id] = frame.cancellation
                let trace = matches
                let crop = active.crop
                pipeline.submit(submission, cancellation: frame.cancellation) { [self] result in
                    queue.async { [self] in
                        submitted[frame.id] = nil
                        complete(.init(frame: frame, matches: trace, crop: crop, result: result))
                    }
                }
            } catch {
                if !fallback && frame.revision == revision && recipe != validRecipe {
                    recipe = validRecipe
                    revision &+= 1
                    required.removeAll()
                    emit(.updateFailed(error))
                }
                complete(.init(frame: frame, matches: matches, crop: active.crop, result: .failure(error)))
            }
        }
    }

    /// GPU execution and CPU readback may finish out of order. Delivery follows primary-frame admission order.
    private func complete(_ value: Completion) {
        completed[value.frame.id] = value
        while let id = order.first, let done = completed.removeValue(forKey: id) {
            order.removeFirst()
            defer { frames.leave() }
            let frame = done.frame
            let result: Result<MavFrameResult, Error> = frame.cancellation.isCancelled
                ? .failure(CancellationError()) : done.result
            if capturing == id, let captureRequest {
                endCapture(Result {
                    guard case .image(let image) = try result.get().output(captureRequest.id) else {
                        throw MavError.render("The snapshot request produced no image.")
                    }
                    return image
                })
            }
            switch result {
            case .failure(let error):
                frame.lanes.values.forEach { $0.discard() }
                if error is CancellationError { emit(.cancelled(id)) }
                else if let reason = done.drop { emit(.dropped(id, reason)) }
                else { emit(.failed(id, error)) }
            case .success(let result):
                for (name, lane) in frame.lanes {
                    do {
                        let request = lane.request
                        let a = done.crop
                        let b = request.crop
                        let transform = CGAffineTransform(
                            a: a.width * b.width * (request.mirrored ? -1 : 1), b: 0,
                            c: 0, d: a.height * b.height,
                            tx: a.minX + a.width * (request.mirrored ? b.maxX : b.minX),
                            ty: a.minY + a.height * b.minY
                        )
                        lane.deliver(.init(id: name, frameID: id, timestamp: result.timestamp, duration: result.duration,
                                           value: try result.output(name), matches: done.matches,
                                           sourceOrientation: frame.primary.frame.orientation, outputToSource: transform,
                                           plan: result.plan, elapsedSeconds: result.elapsedSeconds, timings: result.timings))
                    } catch {
                        lane.discard()
                        emit(.consumerFailed(name, id, error))
                    }
                }
                emit(.rendered(id, matches: done.matches, elapsedSeconds: result.elapsedSeconds))
                MavLog.debug(Self.self, "frame \(id) inputs \(done.matches) latency \(result.elapsedSeconds) timings \(result.timings)")
            }
        }
    }

    /// Suspends admission, applies timeout policies to waiting frames and resumes after all deliveries complete.
    public func flush() async throws {
        let targets = try queue.sync { () -> [Lane] in
            guard phase == .running else { throw MavError.render("Only a running session can be flushed.") }
            phase = .flushing
            pump()
            return Array(lanes.values) + Array(closing.values)
        }
        await drainFrames()
        for lane in targets { await lane.drain() }
        try queue.sync {
            guard phase == .flushing else { throw CancellationError() }
            phase = .running
        }
    }

    private func drainFrames() async {
        await withCheckedContinuation { continuation in
            frames.notify(queue: .global()) { continuation.resume() }
        }
    }

    public func finishOutput(_ id: String) async throws {
        let lane = try queue.sync { () -> Lane? in
            if let lane = closing[id] { return lane }
            guard let lane = lanes[id] else { return nil }
            try editable()
            lanes[id] = nil
            closing[id] = lane
            required.removeAll()
            return lane
        }
        guard let lane else { return }
        defer {
            queue.sync {
                if closing[id] === lane {
                    closing[id] = nil
                    detach.removeValue(forKey: id)?()
                }
            }
        }
        try await lane.finish()
    }

    public func finish() async throws {
        let task = try queue.sync { () -> Task<Void, Error> in
            if let ending { return ending }
            try editable()
            phase = .finishing
            if capturing == nil { endCapture(.failure(CancellationError())) }
            pump()
            let targets = Array(lanes.values) + Array(closing.values)
            let task = Task { [self] in
                await drainFrames()
                var failure: Error?
                for lane in targets {
                    do { try await lane.finish() }
                    catch { if failure == nil { failure = error } }
                }
                try queue.sync {
                    guard phase != .cancelled else { throw CancellationError() }
                    releaseBindings()
                    phase = failure == nil ? .finished : .failed
                    if let failure { throw failure }
                }
            }
            ending = task
            return task
        }
        try await task.value
    }

    /// Call before switching sources or seeking. Cancels waiting frames and in-flight results. Consumers retain frames already delivered.
    public func resetStream() {
        queue.sync {
            guard phase == .running else { return }
            invalidate()
        }
    }

    public func cancel() {
        queue.sync {
            guard phase != .cancelled && phase != .finished && phase != .failed else { return }
            phase = .cancelled
            invalidate()
            (Array(lanes.values) + Array(closing.values)).forEach { $0.cancel() }
            releaseBindings()
        }
    }

    private func invalidate() {
        history.reset()
        sync.reset()
        endCapture(.failure(CancellationError()))
        (Array(lanes.values) + Array(closing.values)).forEach { $0.discardWaiting() }
        for progress in submitted.values { pipeline.scheduler.cancel(progress) }
        for value in completed.values { value.frame.cancellation.cancel() }
        let pending = waiting
        waiting.removeAll()
        for frame in pending {
            frame.cancellation.cancel()
            complete(.init(frame: frame, matches: [:], crop: frame.recipe.crop, result: .failure(CancellationError())))
        }
    }

    private func releaseBindings() {
        lanes.removeAll()
        closing.removeAll()
        detach.values.forEach { $0() }
        detach.removeAll()
        history.reset()
        sync.reset()
    }
}
