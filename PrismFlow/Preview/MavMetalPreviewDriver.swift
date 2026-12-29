import MetalKit

@MainActor
public final class MavMetalPreviewDriver: NSObject, MTKViewDelegate {
    private struct MavRequest {
        let frame: MavImageFrame
        let recipe: MavRenderRecipe?
    }

    private final class MavMailbox: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: MavRequest?
        private var closed = false
        private var suspended = false

        func suspend(_ value: Bool) {
            lock.withLock {
                latest = nil
                suspended = value
            }
        }

        func put(_ request: MavRequest) {
            lock.withLock { if !closed && !suspended { latest = request } }
        }

        func take() -> MavRequest? {
            lock.withLock {
                defer { latest = nil }
                return latest
            }
        }

        func retryIfLatest(_ request: MavRequest) {
            lock.withLock {
                if !closed && !suspended && latest == nil { latest = request }
            }
        }

        func close() {
            lock.withLock {
                closed = true
                latest = nil
            }
        }
    }

    private let mailbox = MavMailbox()
    private let renderer: MavRenderer
    private weak var view: MTKView?
    weak var preview: MavPreviewView?
    private var inFlight = 0
    public var mirrored = false
    public var onError: ((any Error) -> Void)?

    public init(view: MTKView, renderer: MavRenderer) {
        self.view = view
        self.renderer = renderer
        super.init()
        view.device = renderer.device
        #if os(macOS)
        view.wantsLayer = true
        #endif
        view.colorPixelFormat = .bgra8Unorm
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.sampleCount = 1
        view.framebufferOnly = true
        view.enableSetNeedsDisplay = false
        view.delegate = self
        view.isPaused = false
        MavLog.info(Self.self, "Started MTKView preview.")
    }

    /// Call from the camera thread. Each new frame replaces the pending frame.
    public nonisolated func submit(_ frame: MavImageFrame, recipe: MavRenderRecipe) {
        enqueue(frame, recipe: recipe)
    }

    nonisolated func enqueue(_ frame: MavImageFrame, recipe: MavRenderRecipe? = nil) {
        mailbox.put(MavRequest(frame: frame, recipe: recipe))
    }

    private var sessionToken: UUID?
    private var finishedTexture: MTLTexture?
    var isSessionBound: Bool { sessionToken != nil }

    func attach(_ token: UUID) throws {
        guard view != nil, sessionToken == nil else { throw MavError.render("Preview has stopped or is already bound to a session.") }
        sessionToken = token
        mailbox.suspend(true)
    }

    func display(_ texture: MTLTexture, token: UUID) {
        guard token == sessionToken else { return }
        finishedTexture = texture
    }

    func detach(_ token: UUID) {
        if token == sessionToken { unbindSession() }
    }

    func unbindSession() {
        guard isSessionBound else { return }
        sessionToken = nil
        finishedTexture = nil
        mailbox.suspend(false)
    }

    private func displayLatest(in view: MTKView, token: UUID) {
        guard let texture = finishedTexture, view.window != nil, !view.isHidden,
              preview?.isHidden != true, let drawable = view.currentDrawable else { return }
        finishedTexture = nil
        inFlight += 1
        renderer.display(texture, drawable: drawable, mirrored: mirrored) { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.inFlight -= 1
                guard token == self.sessionToken, let error else { return }
                if let preview = self.preview { preview.delegate?.preview(preview, didFail: error) }
                self.onError?(error)
            }
        }
    }

    public func draw(in view: MTKView) {
        guard self.view === view, inFlight < 2 else { return }
        if let token = sessionToken { return displayLatest(in: view, token: token) }
        let preview = self.preview
        let delegate = preview?.delegate
        let request: MavRequest
        if let pending = mailbox.take() {
            request = pending
        } else if let preview, let frame = delegate?.nextFrame(in: preview) {
            request = MavRequest(frame: frame, recipe: nil)
        } else {
            return
        }
        // The host may stop the preview or change the delegate while supplying a frame.
        guard !isSessionBound, self.view === view, delegate === preview?.delegate else { return }
        guard let drawable = view.currentDrawable else {
            mailbox.retryIfLatest(request)
            return
        }

        let outputsFrame = delegate != nil && preview?.isFrameOutputEnabled == true
        let outputGeneration = preview?.frameOutputGeneration
        inFlight += 1
        let finish: @MainActor @Sendable (Result<MavRenderedVideoFrame?, Error>) -> Void = {
            [weak self, weak preview, weak delegate] result in
            guard let self else { return }
            self.inFlight -= 1
            guard self.view != nil, !self.isSessionBound else { return }
            switch result {
            case .success(let frame):
                if let frame, let preview, delegate === preview.delegate,
                   outputGeneration == preview.frameOutputGeneration {
                    delegate?.preview(preview, didOutput: frame)
                }
            case .failure(let error):
                if let preview, delegate === preview.delegate {
                    delegate?.preview(preview, didFail: error)
                }
                self.onError?(error)
            }
        }
        renderer.present(
            request.frame, recipe: request.recipe ?? preview?.recipe ?? .init(),
            drawable: drawable, mirrored: mirrored, outputsFrame: outputsFrame
        ) { result in
            Task { @MainActor in finish(result) }
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func stop() {
        unbindSession()
        mailbox.close()
        if let view, view.delegate === self {
            view.isPaused = true
            view.delegate = nil
            MavLog.info(Self.self, "Stopped MTKView preview.")
        }
        self.view = nil
        preview = nil
        onError = nil
    }
}

private struct MavDisplayFrame: @unchecked Sendable {
    // Delivered textures are read-only. Retain them until the final presentation command buffer completes.
    let texture: MTLTexture
    let drawable: CAMetalDrawable
}

extension MavRenderer {
    /// Display the finished texture with one full-screen draw, skipping filter work and extra video buffers.
    func display(_ texture: MTLTexture, drawable: CAMetalDrawable, mirrored: Bool,
                 done: @escaping @Sendable (Error?) -> Void) {
        let frame = MavDisplayFrame(texture: texture, drawable: drawable)
        let scheduler = pipeline.scheduler
        scheduler.enqueue(cancellation: nil) { [pipeline] in
            do {
                let job = try MavRenderJob(pipeline.context)
                try job.present(frame.texture, drawable: frame.drawable, mirrored: mirrored)
                job.buffer.addCompletedHandler { [frame] buffer in
                    withExtendedLifetime(frame) {
                        scheduler.finishActive()
                        done(buffer.status == .completed ? nil : MavError.gpuExecutionFailed(underlying: buffer.error))
                    }
                }
                job.buffer.commit()
            } catch {
                scheduler.finishActive()
                done(error)
            }
        } onCancel: { done(CancellationError()) }
    }
}
