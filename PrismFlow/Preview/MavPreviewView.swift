import MetalKit

#if os(macOS)
import AppKit
public typealias MavPreviewPlatformView = NSView
#else
import UIKit
public typealias MavPreviewPlatformView = UIView
#endif

@MainActor
public protocol MavPreviewViewDelegate: AnyObject {
    /// Called when preview has capacity and no pushed frame is waiting. Return nil to skip the draw.
    func nextFrame(in preview: MavPreviewView) -> MavImageFrame?

    /// Delivers a BGRA frame after GPU completion with its original timing. Mirroring and aspect fill affect only the view.
    func preview(_ preview: MavPreviewView, didOutput frame: MavRenderedVideoFrame)

    func preview(_ preview: MavPreviewView, didFail error: any Error)
}

public extension MavPreviewViewDelegate {
    func nextFrame(in preview: MavPreviewView) -> MavImageFrame? { nil }

    func preview(_ preview: MavPreviewView, didOutput frame: MavRenderedVideoFrame) {}

    func preview(_ preview: MavPreviewView, didFail error: any Error) {}
}

/// A live Metal preview that accepts delegate frames or submissions from the capture queue.
@MainActor
public final class MavPreviewView: MavPreviewPlatformView {
    public weak var delegate: (any MavPreviewViewDelegate)?
    public let renderer: MavRenderer

    /// Processed frames go to the delegate by default. Disable delivery for display-only use to avoid pixel buffer allocation.
    /// Disabling stops didOutput immediately. Re-enabling delivers only new draws. Frame requests and errors remain active.
    public var isFrameOutputEnabled = true {
        didSet {
            if oldValue && !isFrameOutputEnabled { frameOutputGeneration &+= 1 }
        }
    }

    private(set) var frameOutputGeneration: UInt64 = 0

    /// The recipe read at draw time for both input modes.
    public var recipe = MavRenderRecipe()

    public var mirrored: Bool {
        get { driver.mirrored }
        set { driver.mirrored = newValue }
    }

    private let driver: MavMetalPreviewDriver

    public convenience init(frame: CGRect = .zero, device: MTLDevice? = nil) throws {
        try self.init(frame: frame, renderer: MavRenderer(device: device))
    }

    public init(frame: CGRect = .zero, renderer: MavRenderer) {
        self.renderer = renderer
        let view = MTKView(frame: .zero, device: renderer.device)
        driver = MavMetalPreviewDriver(view: view, renderer: renderer)
        super.init(frame: frame)
        install(view)
    }

    public required init?(coder: NSCoder) {
        guard let renderer = try? MavRenderer() else { return nil }
        self.renderer = renderer
        let view = MTKView(frame: .zero, device: renderer.device)
        driver = MavMetalPreviewDriver(view: view, renderer: renderer)
        super.init(coder: coder)
        install(view)
    }

    private func install(_ view: MTKView) {
        driver.preview = self
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(equalTo: trailingAnchor),
            view.topAnchor.constraint(equalTo: topAnchor),
            view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    func attach(_ token: UUID) throws {
        try driver.attach(token)
        frameOutputGeneration &+= 1
    }

    func detach(_ token: UUID) { driver.detach(token) }

    func display(_ texture: MTLTexture, token: UUID) {
        driver.display(texture, token: token)
    }

    /// Ends session display and restores direct submission or delegate input.
    public func unbindSession() { driver.unbindSession() }

    public var isSessionBound: Bool { driver.isSessionBound }

    /// Call from any queue. Only the most recent submitted frame waits for drawing.
    public nonisolated func submit(_ frame: MavImageFrame) {
        driver.enqueue(frame)
    }

    /// Ends the preview and stops delegate callbacks. Create a new view to preview again.
    public func stop() {
        driver.stop()
        delegate = nil
    }
}
