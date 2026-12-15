import Foundation
import AppKit
import CoreGraphics

public protocol WaylandWindowDelegate: AnyObject {
    func windowDidResize(surfaceID: UInt32, width: Int32, height: Int32)
    func windowDidRequestClose(surfaceID: UInt32)
    func windowDidChangeFocus(surfaceID: UInt32, focused: Bool)
    func windowPointerEnter(surfaceID: UInt32, x: Double, y: Double)
    func windowPointerLeave(surfaceID: UInt32)
    func windowPointerMotion(surfaceID: UInt32, x: Double, y: Double)
    func windowPointerButton(surfaceID: UInt32, button: UInt32, pressed: Bool)
    func windowPointerScroll(surfaceID: UInt32, dx: Double, dy: Double)
    func windowKeyEvent(surfaceID: UInt32, macKeyCode: UInt16, pressed: Bool, flags: NSEvent.ModifierFlags)
    func windowModifiersChanged(surfaceID: UInt32, flags: NSEvent.ModifierFlags)
}

public struct SubsurfaceRenderItem {
    public let image: CGImage
    public let x: CGFloat
    public let y: CGFloat
    public let width: CGFloat
    public let height: CGFloat
}

/// Retina-aware native AppKit NSView that renders a Wayland surface + its subsurfaces via CoreGraphics/CALayer.
/// Event-driven: zero GPU/CPU work unless a new frame is committed by the Linux app!
public final class WaylandSurfaceView: NSView {
    public let surfaceID: UInt32
    public weak var eventDelegate: WaylandWindowDelegate?

    private var mainImage: CGImage?
    private var logicalSize: NSSize = .zero
    private var subsurfaces: [SubsurfaceRenderItem] = []
    private var trackingArea: NSTrackingArea?
    private var lastModifierFlags: NSEvent.ModifierFlags = []
    public private(set) var lastMouseDownEvent: NSEvent?

    public init(surfaceID: UInt32, frame: NSRect) {
        self.surfaceID = surfaceID
        super.init(frame: frame)
        self.wantsLayer = true
        self.layer?.contentsGravity = .topLeft
        self.layer?.isOpaque = false
    }

    required init?(coder: NSCoder) { fatalError() }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }

    public func updateContent(mainImage: CGImage?, logicalSize: NSSize, subsurfaces: [SubsurfaceRenderItem]) {
        self.mainImage = mainImage
        self.logicalSize = logicalSize
        self.subsurfaces = subsurfaces
        self.needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)

        // Our view is flipped (origin top-left), whereas CGContext.draw(image) draws bottom-up.
        // Flip around each target rect so Wayland top-left pixel coordinates render right-side-up!
        if let img = mainImage {
            let drawW = logicalSize.width > 0 ? logicalSize.width : bounds.width
            let drawH = logicalSize.height > 0 ? logicalSize.height : bounds.height
            drawFlippedImage(ctx: ctx, image: img, rect: CGRect(x: 0, y: 0, width: drawW, height: drawH))
        }

        for sub in subsurfaces {
            drawFlippedImage(ctx: ctx, image: sub.image, rect: CGRect(x: sub.x, y: sub.y, width: sub.width, height: sub.height))
        }
    }

    private func drawFlippedImage(ctx: CGContext, image: CGImage, rect: CGRect) {
        ctx.saveGState()
        ctx.translateBy(x: rect.origin.x, y: rect.origin.y + rect.height)
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea {
            removeTrackingArea(ta)
        }
        let ta = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    private func localPoint(from event: NSEvent) -> NSPoint {
        let p = convert(event.locationInWindow, from: nil)
        return NSPoint(x: max(0, p.x), y: max(0, p.y))
    }

    // MARK: - Pointer Events

    public override func mouseEntered(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerEnter(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
    }

    public override func mouseExited(with event: NSEvent) {
        eventDelegate?.windowPointerLeave(surfaceID: surfaceID)
    }

    public override func mouseMoved(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
    }

    public override func mouseDragged(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
    }

    public override func rightMouseDragged(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
    }

    public override func otherMouseDragged(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
    }

    public override func mouseDown(with event: NSEvent) {
        lastMouseDownEvent = event
        window?.makeFirstResponder(self)
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x110, pressed: true) // BTN_LEFT
    }

    public override func mouseUp(with event: NSEvent) {
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x110, pressed: false)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x111, pressed: true) // BTN_RIGHT
    }

    public override func rightMouseUp(with event: NSEvent) {
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x111, pressed: false)
    }

    public override func otherMouseDown(with event: NSEvent) {
        let p = localPoint(from: event)
        eventDelegate?.windowPointerMotion(surfaceID: surfaceID, x: Double(p.x), y: Double(p.y))
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x112, pressed: true) // BTN_MIDDLE
    }

    public override func otherMouseUp(with event: NSEvent) {
        eventDelegate?.windowPointerButton(surfaceID: surfaceID, button: 0x112, pressed: false)
    }

    public override func scrollWheel(with event: NSEvent) {
        // Wayland axis value: positive = scroll down / right. Invert macOS scrollingDeltaY appropriately.
        let scale: Double = event.hasPreciseScrollingDeltas ? 1.0 : 12.0
        let dy = -Double(event.scrollingDeltaY) * scale
        let dx = -Double(event.scrollingDeltaX) * scale
        if dx != 0 || dy != 0 {
            eventDelegate?.windowPointerScroll(surfaceID: surfaceID, dx: dx, dy: dy)
        }
    }

    // MARK: - Keyboard Events

    public override func keyDown(with event: NSEvent) {
        // Let macOS Cmd+W close window gracefully
        if event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers?.lowercased() == "w" {
            eventDelegate?.windowDidRequestClose(surfaceID: surfaceID)
            return
        }
        eventDelegate?.windowKeyEvent(
            surfaceID: surfaceID,
            macKeyCode: event.keyCode,
            pressed: true,
            flags: event.modifierFlags
        )
    }

    public override func keyUp(with event: NSEvent) {
        eventDelegate?.windowKeyEvent(
            surfaceID: surfaceID,
            macKeyCode: event.keyCode,
            pressed: false,
            flags: event.modifierFlags
        )
    }

    public override func flagsChanged(with event: NSEvent) {
        let newFlags = event.modifierFlags
        if newFlags != lastModifierFlags {
            lastModifierFlags = newFlags
            eventDelegate?.windowModifiersChanged(surfaceID: surfaceID, flags: newFlags)
        }
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Pass Cmd+C/V/X/A/Z and Alt+... combinations directly into keyDown so Linux receives them cleanly
        if window?.firstResponder === self {
            keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Manages a single native macOS NSWindow (for `xdg_toplevel`) or NSPanel (for `xdg_popup`).
public final class WaylandNativeWindow: NSObject, NSWindowDelegate {
    public let surfaceID: UInt32
    public let isPopup: Bool
    public let window: NSWindow
    public let surfaceView: WaylandSurfaceView
    public weak var delegate: WaylandWindowDelegate?

    private var isProgrammaticResize = false
    private var isUserLiveResizing = false
    private var hasShown = false

    public init(surfaceID: UInt32, isPopup: Bool, initialSize: NSSize, parentWindow: NSWindow? = nil, popupOrigin: NSPoint? = nil) {
        self.surfaceID = surfaceID
        self.isPopup = isPopup
        let size = NSSize(width: max(64, initialSize.width), height: max(48, initialSize.height))

        if isPopup {
            let panel = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .popUpMenu
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            self.window = panel
        } else {
            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            win.title = "Linux App"
            win.isOpaque = false
            win.backgroundColor = .windowBackgroundColor
            win.isReleasedWhenClosed = false
            win.acceptsMouseMovedEvents = true
            win.center()
            self.window = win
        }

        self.surfaceView = WaylandSurfaceView(surfaceID: surfaceID, frame: NSRect(origin: .zero, size: size))
        super.init()

        self.window.contentView = self.surfaceView
        self.window.delegate = self

        if isPopup, let parent = parentWindow, let rel = popupOrigin {
            let parentContent = parent.contentLayoutRect
            let parentScreen = parent.convertToScreen(parentContent)
            // Flip Y from Wayland top-left relative to parent content top-left into macOS bottom-left screen coords
            let screenX = parentScreen.origin.x + rel.x
            let screenY = parentScreen.maxY - rel.y - size.height
            self.window.setFrameOrigin(NSPoint(x: screenX, y: screenY))
            parent.addChildWindow(self.window, ordered: .above)
        }
    }

    public func setDelegate(_ d: WaylandWindowDelegate?) {
        self.delegate = d
        self.surfaceView.eventDelegate = d
    }

    public func setTitle(_ title: String) {
        if !isPopup {
            window.title = title.isEmpty ? "Linux App" : title
        }
    }

    public func setBorderless(_ borderless: Bool) {
        guard !isPopup else { return }
        if borderless {
            window.styleMask = [.borderless, .resizable]
            window.backgroundColor = .clear
            window.isOpaque = false
        } else {
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.backgroundColor = .windowBackgroundColor
        }
    }

    public func setMinSize(_ size: NSSize) {
        window.contentMinSize = NSSize(width: max(64, size.width), height: max(48, size.height))
    }

    public func setMaxSize(_ size: NSSize) {
        if size.width > 0 && size.height > 0 {
            window.contentMaxSize = size
        } else {
            window.contentMaxSize = NSSize(width: 10000, height: 10000)
        }
    }

    public func beginInteractiveMove() {
        guard !isPopup, let ev = surfaceView.lastMouseDownEvent else { return }
        window.performDrag(with: ev)
    }

    public func present(image: CGImage?, logicalSize: NSSize, subsurfaces: [SubsurfaceRenderItem]) {
        if logicalSize.width > 0 && logicalSize.height > 0 {
            let cur = window.contentLayoutRect.size
            if abs(cur.width - logicalSize.width) > 1 || abs(cur.height - logicalSize.height) > 1 {
                if !hasShown || isPopup || !isUserLiveResizing {
                    isProgrammaticResize = true
                    if !hasShown && !isPopup {
                        window.setContentSize(logicalSize)
                    } else {
                        // Anchor top-left corner for popups and dynamic client resizes (e.g. Scientific Mode)
                        let oldFrame = window.frame
                        let newFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: logicalSize)).size
                        let newFrame = NSRect(
                            x: oldFrame.origin.x,
                            y: oldFrame.maxY - newFrameSize.height,
                            width: newFrameSize.width,
                            height: newFrameSize.height
                        )
                        window.setFrame(newFrame, display: false)
                    }
                    isProgrammaticResize = false
                }
            }
        }
        surfaceView.updateContent(mainImage: image, logicalSize: logicalSize, subsurfaces: subsurfaces)

        if !hasShown && image != nil {
            hasShown = true
            if isPopup {
                window.orderFront(nil)
            } else {
                window.center()
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(surfaceView)
            }
        }
    }

    public func closeWindow() {
        window.delegate = nil
        surfaceView.eventDelegate = nil
        if let parent = window.parent {
            parent.removeChildWindow(window)
        }
        window.orderOut(nil)
        window.close()
    }

    // MARK: - NSWindowDelegate

    public func windowWillStartLiveResize(_ notification: Notification) {
        isUserLiveResizing = true
    }

    public func windowDidEndLiveResize(_ notification: Notification) {
        isUserLiveResizing = false
        guard !isPopup else { return }
        let sz = window.contentLayoutRect.size
        delegate?.windowDidResize(surfaceID: surfaceID, width: Int32(sz.width.rounded()), height: Int32(sz.height.rounded()))
    }

    public func windowDidResize(_ notification: Notification) {
        guard !isProgrammaticResize, !isPopup else { return }
        let sz = window.contentLayoutRect.size
        delegate?.windowDidResize(surfaceID: surfaceID, width: Int32(sz.width.rounded()), height: Int32(sz.height.rounded()))
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        delegate?.windowDidRequestClose(surfaceID: surfaceID)
        return false // Let Wayland client cleanly close/destroy its toplevel (or close after short timeout)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        guard !isPopup else { return }
        window.makeFirstResponder(surfaceView)
        delegate?.windowDidChangeFocus(surfaceID: surfaceID, focused: true)
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard !isPopup else { return }
        delegate?.windowDidChangeFocus(surfaceID: surfaceID, focused: false)
    }
}
