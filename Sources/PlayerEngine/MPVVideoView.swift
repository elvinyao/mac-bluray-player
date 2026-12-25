import AppKit
import CLibMPV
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
    private weak var attachedEngine: MPVEngine?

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
        if let scale = window?.backingScaleFactor {
            glLayer.contentsScale = scale
        }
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
        guard let engine = attachedEngine, engine.mode == .menu else { return }
        let pt = convertToMPVPixels(event.locationInWindow)
        engine.handleMenuMouseMove(x: pt.x, y: pt.y)
    }

    public override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        guard let engine = attachedEngine, engine.mode == .menu else { return }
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

    /// Commits Extended Dynamic Range headroom on a `CAMetalLayer` from the main thread
    /// (prevents Apple XDR headroom from sticking at ~1.2x when toggled off-main-thread).
    @MainActor
    public static func commitExtendedDynamicRange(on layer: CAMetalLayer, enabled: Bool) {
        layer.wantsExtendedDynamicRangeContent = enabled
    }

    @MainActor
    public func attach(engine: MPVEngine) {
        guard let handle = engine.rawHandle else { return }
        if attachedEngine !== engine || !glLayer.isAttached(to: handle) {
            attachedEngine = engine
            engine.onBeforeShutdown = { [weak glLayer] in
                glLayer?.detach()
            }
            glLayer.attach(mpvHandle: handle)
        }
    }

    public func detach() {
        glLayer.detach()
        attachedEngine = nil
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

/// CoreAnimation OpenGL layer driving `mpv_render_context` (`vo=libmpv`).
private final class MPVOpenGLLayer: CAOpenGLLayer {
    private var mpvHandle: OpaquePointer?
    private var renderContext: OpaquePointer?
    private var activeCGLContext: CGLContextObj?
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

    func isAttached(to handle: OpaquePointer) -> Bool {
        renderLock.lock()
        defer { renderLock.unlock() }
        return mpvHandle == handle
    }

    func attach(mpvHandle: OpaquePointer) {
        renderLock.lock()
        if self.mpvHandle == mpvHandle {
            renderLock.unlock()
            return
        }
        renderLock.unlock()

        detach()

        renderLock.lock()
        self.mpvHandle = mpvHandle
        renderLock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.setNeedsDisplay()
        }
    }

    func detach() {
        renderLock.lock()
        let ctxToFree = renderContext
        let cglCtx = activeCGLContext
        renderContext = nil
        mpvHandle = nil
        renderLock.unlock()

        if let ctxToFree {
            mpv_render_context_set_update_callback(ctxToFree, nil, nil)
            if let cglCtx {
                CGLLockContext(cglCtx)
                CGLSetCurrentContext(cglCtx)
                mpv_render_context_free(ctxToFree)
                CGLUnlockContext(cglCtx)
            } else {
                mpv_render_context_free(ctxToFree)
            }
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
        activeCGLContext = ctx
        renderLock.unlock()
        return ctx
    }

    override func releaseCGLContext(_ ctx: CGLContextObj) {
        detach()
        renderLock.lock()
        if activeCGLContext == ctx {
            activeCGLContext = nil
        }
        renderLock.unlock()
        super.releaseCGLContext(ctx)
    }

    override func draw(
        inCGLContext ctx: CGLContextObj,
        pixelFormat pf: CGLPixelFormatObj,
        forLayerTime t: CFTimeInterval,
        displayTime ts: UnsafePointer<CVTimeStamp>?
    ) {
        CGLSetCurrentContext(ctx)

        renderLock.lock()
        activeCGLContext = ctx
        let handle = mpvHandle
        var rCtx = renderContext
        renderLock.unlock()

        if rCtx == nil, let handle {
            rCtx = createRenderContext(mpvHandle: handle)
            renderLock.lock()
            renderContext = rCtx
            renderLock.unlock()
        }

        guard let rCtx else {
            glClearColor(0, 0, 0, 1)
            glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
            CGLFlushDrawable(ctx)
            return
        }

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

    private func createRenderContext(mpvHandle: OpaquePointer) -> OpaquePointer? {
        var apiType = Array(MPV_RENDER_API_TYPE_OPENGL.utf8CString)
        var glInitParams = mpv_opengl_init_params(
            get_proc_address: mpvGetOpenGLProcAddress,
            get_proc_address_ctx: nil
        )
        var advancedControl: CInt = 1
        var createdContext: OpaquePointer?

        let status: CInt = apiType.withUnsafeMutableBufferPointer { apiBuf in
            withUnsafeMutablePointer(to: &glInitParams) { initPtr in
                withUnsafeMutablePointer(to: &advancedControl) { advPtr in
                    var params: [mpv_render_param] = [
                        mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: apiBuf.baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_OPENGL_INIT_PARAMS, data: initPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_ADVANCED_CONTROL, data: advPtr),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil)
                    ]
                    return mpv_render_context_create(&createdContext, mpvHandle, &params)
                }
            }
        }

        guard status >= 0, let ctx = createdContext else {
            return nil
        }

        let layerPtr = Unmanaged.passUnretained(self).toOpaque()
        mpv_render_context_set_update_callback(ctx, mpvRenderUpdateCallback, layerPtr)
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
    let layer = Unmanaged<MPVOpenGLLayer>.fromOpaque(context).takeUnretainedValue()
    DispatchQueue.main.async {
        layer.setNeedsDisplay()
    }
}
