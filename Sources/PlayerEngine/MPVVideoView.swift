import AppKit
import CLibMPV
import Foundation
import OpenGL.GL3
import QuartzCore
import SwiftUI

/// SwiftUI view embedding `libmpv`'s OpenGL render context via a native macOS `CAOpenGLLayer`.
/// Phase 3 will layer a `CAMetalLayer` (`vo=gpu-next` + MoltenVK) host alongside this fallback.
public struct MPVVideoView: NSViewRepresentable {
    @ObservedObject public var engine: MPVEngine
    public var onDropExternalSubtitle: ((URL) -> Void)?

    public init(engine: MPVEngine, onDropExternalSubtitle: ((URL) -> Void)? = nil) {
        self.engine = engine
        self.onDropExternalSubtitle = onDropExternalSubtitle
    }

    public func makeNSView(context: Context) -> MPVVideoContainerView {
        let view = MPVVideoContainerView()
        view.onDropExternalSubtitle = onDropExternalSubtitle
        view.attach(engine: engine)
        return view
    }

    public func updateNSView(_ nsView: MPVVideoContainerView, context: Context) {
        nsView.onDropExternalSubtitle = onDropExternalSubtitle
        nsView.attach(engine: engine)
    }

    public static func dismantleNSView(_ nsView: MPVVideoContainerView, coordinator: ()) {
        nsView.detach()
    }
}

/// Layer-backed `NSView` hosting `MPVOpenGLLayer` and accepting external `.ass`/`.srt`/`.sup` drops.
public final class MPVVideoContainerView: NSView {
    public var onDropExternalSubtitle: ((URL) -> Void)?
    private let glLayer = MPVOpenGLLayer()
    private let viewID = UUID()
    private weak var attachedEngine: MPVEngine?
    private var attachedHandle: OpaquePointer?
    private var attachedGeneration: UInt64 = 0

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    private func configureView() {
        wantsLayer = true
        layer = glLayer
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL])
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        glLayer.contentsScale = window?.backingScaleFactor ?? 1.0
        glLayer.setNeedsDisplay()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        glLayer.contentsScale = window?.backingScaleFactor ?? 1.0
        glLayer.setNeedsDisplay()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    public override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard let engine = attachedEngine, engine.isDiscMenuActive || engine.mode == .menu else { return }
        let pt = convertToMPVPixels(event.locationInWindow)
        engine.handleMenuMouseMove(x: pt.x, y: pt.y)
    }

    public override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard let engine = attachedEngine, engine.isDiscMenuActive || engine.mode == .menu else { return }
        let pt = convertToMPVPixels(event.locationInWindow)
        engine.handleMenuMouseClick(x: pt.x, y: pt.y)
    }

    private func convertToMPVPixels(_ windowPoint: NSPoint) -> (x: Int, y: Int) {
        let local = convert(windowPoint, from: nil)
        let scale = window?.backingScaleFactor ?? glLayer.contentsScale
        let px = Int((local.x * scale).rounded())
        // AppKit origin is bottom-left; mpv coordinates are top-left.
        let py = Int(((bounds.height - local.y) * scale).rounded())
        return (max(0, px), max(0, py))
    }

    @MainActor
    public func attach(engine: MPVEngine) {
        guard let handle = engine.rawHandle else {
            if attachedHandle != nil {
                detach()
            }
            return
        }
        let generation = engine.handleGeneration
        // Fast path on @MainActor: avoid touching glLayer.renderLock during 60Hz SwiftUI updates.
        if attachedEngine === engine && attachedHandle == handle && attachedGeneration == generation {
            return
        }

        if let previousEngine = attachedEngine, previousEngine !== engine {
            previousEngine.unregisterRenderView(id: viewID)
        }

        attachedEngine = engine
        attachedHandle = handle
        attachedGeneration = generation

        let layer = glLayer
        engine.registerRenderView(id: viewID) { [weak layer] in
            layer?.detach()
        }
        glLayer.attach(mpvHandle: handle)
    }

    @MainActor
    public func detach() {
        glLayer.detach()
        attachedEngine?.unregisterRenderView(id: viewID)
        attachedEngine = nil
        attachedHandle = nil
        attachedGeneration = 0
    }

    // MARK: - Drag and Drop for External Subtitles

    private static let subtitleExtensions: Set<String> = ["ass", "ssa", "srt", "sup", "vtt", "sub"]

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractSubtitleURLs(from: sender).isEmpty ? [] : .copy
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = extractSubtitleURLs(from: sender)
        guard let first = urls.first else { return false }
        onDropExternalSubtitle?(first)
        return true
    }

    private func extractSubtitleURLs(from info: NSDraggingInfo) -> [URL] {
        guard let items = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] else {
            return []
        }
        return items.filter { Self.subtitleExtensions.contains($0.pathExtension.lowercased()) }
    }
}

/// Thread-safe, weak-referencing callback box so `mpv_render_context` wakeups on mpv's
/// background thread never dereference a deallocated `MPVOpenGLLayer` and coalesce rapid frames.
private final class RenderUpdateBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var layer: MPVOpenGLLayer?
    private var displayScheduled = false

    init(layer: MPVOpenGLLayer) {
        self.layer = layer
    }

    func invalidate() {
        lock.lock()
        layer = nil
        displayScheduled = false
        lock.unlock()
    }

    func requestDisplay() {
        lock.lock()
        guard layer != nil, !displayScheduled else {
            lock.unlock()
            return
        }
        displayScheduled = true
        lock.unlock()

        DispatchQueue.main.async { [self] in
            self.performDisplay()
        }
    }

    private func performDisplay() {
        lock.lock()
        displayScheduled = false
        let target = layer
        lock.unlock()
        target?.setNeedsDisplay()
    }
}

/// CoreAnimation OpenGL layer driving `mpv_render_context` (`vo=libmpv`).
/// Lock ordering invariant: ALWAYS acquire `CGLLockContext` BEFORE `renderLock`
/// (matching CoreAnimation's `draw(inCGLContext:)` entry order) to prevent AB-BA deadlocks
/// while guaranteeing `mpv_render_context_free` never races with `mpv_render_context_render`.
private final class MPVOpenGLLayer: CAOpenGLLayer {
    private var mpvHandle: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var renderContextFailed = false
    private var activeCGLContext: CGLContextObj?
    private var updateBoxPointer: UnsafeMutableRawPointer?
    private let renderLock = NSLock()

    override init() {
        super.init()
        isAsynchronous = false
        needsDisplayOnBoundsChange = true
        backgroundColor = NSColor.black.cgColor
    }

    override init(layer: Any) {
        super.init(layer: layer)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    deinit {
        detach()
    }

    /// Retains and swaps `activeCGLContext`. Must be called with `renderLock` held.
    private func setActiveCGLContextLocked(_ newCtx: CGLContextObj?) {
        if activeCGLContext == newCtx { return }
        if let oldCtx = activeCGLContext {
            CGLReleaseContext(oldCtx)
        }
        if let newCtx {
            _ = CGLRetainContext(newCtx)
        }
        activeCGLContext = newCtx
    }

    func attach(mpvHandle: OpaquePointer) {
        renderLock.lock()
        if self.mpvHandle == mpvHandle && !renderContextFailed {
            renderLock.unlock()
            return
        }
        let needsDetach = self.mpvHandle != nil || self.renderContext != nil
        renderLock.unlock()

        if needsDetach {
            detach()
        }

        renderLock.lock()
        self.mpvHandle = mpvHandle
        self.renderContextFailed = false
        renderLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay()
        }
    }

    func detach(releasingCGLContext explicitCGL: CGLContextObj? = nil) {
        renderLock.lock()
        let rawCGL = explicitCGL ?? activeCGLContext
        let retainedCGL: CGLContextObj?
        if let rawCGL {
            retainedCGL = CGLRetainContext(rawCGL)
        } else {
            retainedCGL = nil
        }
        renderLock.unlock()

        if let cglCtx = retainedCGL {
            CGLLockContext(cglCtx)
            CGLSetCurrentContext(cglCtx)
        }
        defer {
            if let cglCtx = retainedCGL {
                CGLSetCurrentContext(nil)
                CGLUnlockContext(cglCtx)
                CGLReleaseContext(cglCtx)
            }
        }

        renderLock.lock()
        let ctxToFree = renderContext
        let boxPtr = updateBoxPointer
        renderContext = nil
        renderContextFailed = false
        mpvHandle = nil
        updateBoxPointer = nil
        if let explicitCGL {
            if activeCGLContext == explicitCGL {
                setActiveCGLContextLocked(nil)
            }
        } else {
            setActiveCGLContextLocked(nil)
        }

        if let ctxToFree {
            mpv_render_context_set_update_callback(ctxToFree, nil, nil)
            mpv_render_context_free(ctxToFree)
        }
        renderLock.unlock()

        // Safe to release only after mpv_render_context_free has joined all callback invocations.
        if let boxPtr {
            let box = Unmanaged<RenderUpdateBox>.fromOpaque(boxPtr).takeRetainedValue()
            box.invalidate()
        }
    }

    override func copyCGLPixelFormat(forDisplayMask mask: UInt32) -> CGLPixelFormatObj {
        let hardwareAttrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFAAccelerated,
            kCGLPFADoubleBuffer,
            kCGLPFASupportsAutomaticGraphicsSwitching,
            CGLPixelFormatAttribute(0)
        ]
        var pix: CGLPixelFormatObj?
        var npix: GLint = 0
        if CGLChoosePixelFormat(hardwareAttrs, &pix, &npix) == kCGLNoError, let pix {
            return pix
        }

        let fallbackAttrs: [CGLPixelFormatAttribute] = [
            kCGLPFAOpenGLProfile, CGLPixelFormatAttribute(kCGLOGLPVersion_3_2_Core.rawValue),
            kCGLPFADoubleBuffer,
            CGLPixelFormatAttribute(0)
        ]
        CGLChoosePixelFormat(fallbackAttrs, &pix, &npix)
        return pix ?? super.copyCGLPixelFormat(forDisplayMask: mask)
    }

    override func copyCGLContext(forPixelFormat pf: CGLPixelFormatObj) -> CGLContextObj {
        let ctx = super.copyCGLContext(forPixelFormat: pf)
        renderLock.lock()
        setActiveCGLContextLocked(ctx)
        renderLock.unlock()
        return ctx
    }

    override func releaseCGLContext(_ ctx: CGLContextObj) {
        detach(releasingCGLContext: ctx)
        super.releaseCGLContext(ctx)
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLSetCurrentContext(ctx)

        // Hold renderLock across create + update + render + report_swap so detach() cannot
        // free renderContext concurrently. CoreAnimation already holds CGLLockContext(ctx).
        renderLock.lock()
        defer { renderLock.unlock() }

        setActiveCGLContextLocked(ctx)
        if renderContext == nil, !renderContextFailed, let handle = mpvHandle {
            renderContext = createRenderContextLocked(mpvHandle: handle)
            if renderContext == nil {
                renderContextFailed = true
            }
        }

        guard let rCtx = renderContext else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            CGLFlushDrawable(ctx)
            return
        }

        _ = mpv_render_context_update(rCtx)

        var fbo: GLint = 0
        glGetIntegerv(GLenum(GL_DRAW_FRAMEBUFFER_BINDING), &fbo)

        let scale = contentsScale
        let width = max(1, Int32((bounds.size.width * scale).rounded()))
        let height = max(1, Int32((bounds.size.height * scale).rounded()))

        var openglFBO = mpv_opengl_fbo(
            fbo: fbo,
            w: width,
            h: height,
            internal_format: 0
        )
        var flipY: CInt = 1

        withUnsafeMutablePointer(to: &openglFBO) { fboPtr in
            withUnsafeMutablePointer(to: &flipY) { flipPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_FBO, data: fboPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_FLIP_Y, data: flipPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                mpv_render_context_render(rCtx, &params)
            }
        }

        CGLFlushDrawable(ctx)
        mpv_render_context_report_swap(rCtx)
    }

    /// Must be called with `renderLock` and `CGLLockContext` held.
    /// Deliberately omits `MPV_RENDER_PARAM_ADVANCED_CONTROL` (defaults to `0`) so `vo_libmpv`
    /// never blocks waiting for MainActor-dispatched `mpv_render_context_update()` calls
    /// (e.g. when a window is minimized/occluded or during concurrent libmpv operations).
    private func createRenderContextLocked(mpvHandle: OpaquePointer) -> OpaquePointer? {
        var apiType = Array(MPV_RENDER_API_TYPE_OPENGL.utf8CString)
        var glInitParams = mpv_opengl_init_params(
            get_proc_address: mpvGetOpenGLProcAddress,
            get_proc_address_ctx: nil
        )
        var createdContext: OpaquePointer?

        let status: CInt = apiType.withUnsafeMutableBufferPointer { apiBuf in
            withUnsafeMutablePointer(to: &glInitParams) { initPtr in
                var params: [mpv_render_param] = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiBuf.baseAddress),
                    mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: initPtr),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                ]
                return mpv_render_context_create(&createdContext, mpvHandle, &params)
            }
        }

        guard status >= 0, let ctx = createdContext else {
            return nil
        }

        let box = RenderUpdateBox(layer: self)
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        updateBoxPointer = boxPtr
        mpv_render_context_set_update_callback(ctx, mpvRenderUpdateCallback, boxPtr)
        return ctx
    }
}

private func mpvGetOpenGLProcAddress(_ ctx: UnsafeMutableRawPointer?, _ name: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer? {
    guard let name else { return nil }
    guard let bundle = CFBundleGetBundleWithIdentifier("com.apple.opengl" as CFString) else {
        return nil
    }
    let symbolName = String(cString: name) as CFString
    return CFBundleGetFunctionPointerForName(bundle, symbolName)
}

private func mpvRenderUpdateCallback(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let box = Unmanaged<RenderUpdateBox>.fromOpaque(context).takeUnretainedValue()
    box.requestDisplay()
}
