import Foundation
import AppKit
import CoreGraphics
import Virtualization
import MLTShared

public protocol WaylandCompositorDelegate: AnyObject {
    func compositorDidChangeWindowCount(_ compositor: WaylandCompositor, count: Int)
}

/// Zero-X11 Native Rootless Wayland Compositor for macOS.
/// Accepts Wayland client streams over Virtio-VSOCK (port 5002), maps every `xdg_toplevel` to a native
/// macOS `NSWindow` (Retina HiDPI scale=2), maps `xdg_popup` to floating `NSPanel`, translates macOS
/// keyboard input with dynamic `AltGr WEur` / `de (us)` XKB keymap, and syncs macOS `NSPasteboard` clipboard.
public final class WaylandCompositor: @unchecked Sendable {
    public weak var delegate: WaylandCompositorDelegate?

    private let lock = NSLock()
    private var config: MLTConfig
    private var sessions: [ObjectIdentifier: WaylandClientSession] = [:]
    private var totalWindowCount: Int = 0

    public init(config: MLTConfig) {
        self.config = config
    }

    public func updateConfig(_ cfg: MLTConfig) {
        lock.withLock { self.config = cfg }
    }

    public func acceptVSOCKConnection(_ connection: VZVirtioSocketConnection) {
        let cfg = lock.withLock { self.config }
        let session = WaylandClientSession(
            connection: connection,
            keyboardLayout: cfg.keyboardLayout,
            onWindowDelta: { [weak self] delta in
                self?.adjustWindowCount(delta)
            },
            onDisconnect: { [weak self] sess in
                self?.removeSession(sess)
            }
        )
        lock.withLock {
            sessions[ObjectIdentifier(session)] = session
        }
        session.start()
    }

    private func removeSession(_ session: WaylandClientSession) {
        _ = lock.withLock {
            sessions.removeValue(forKey: ObjectIdentifier(session))
        }
    }

    private func adjustWindowCount(_ delta: Int) {
        let newCount: Int = lock.withLock {
            totalWindowCount = max(0, totalWindowCount + delta)
            return totalWindowCount
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.compositorDidChangeWindowCount(self, count: newCount)
        }
    }
}

// MARK: - Per-Client Wayland Protocol Session

private final class WaylandClientSession: WaylandWindowDelegate, @unchecked Sendable {
    // Global interface names advertised via wl_registry
    private enum GlobalName: UInt32 {
        case compositor = 1
        case shm = 2
        case subcompositor = 3
        case output = 4
        case seat = 5
        case dataDeviceManager = 6
        case xdgWmBase = 7
        case xdgDecorationManager = 8
    }

    private enum ObjectKind {
        case display
        case registry
        case compositor
        case shm
        case shmPool(UInt32)
        case buffer(UInt32)
        case surface(UInt32)
        case region
        case subcompositor
        case subsurface(UInt32)
        case output
        case seat
        case pointer
        case keyboard
        case dataDeviceManager
        case dataDevice
        case dataSource
        case dataOffer
        case xdgWmBase
        case xdgPositioner
        case xdgSurface(UInt32)      // bound wl_surface ID
        case xdgToplevel(UInt32)     // bound wl_surface ID
        case xdgPopup(UInt32)        // bound wl_surface ID
        case xdgDecorationManager
        case xdgToplevelDecoration(UInt32) // bound wl_surface ID
    }

    private final class ShmPoolState {
        var data: NSMutableData
        init(size: Int) {
            self.data = NSMutableData(length: max(0, size)) ?? NSMutableData()
        }
        func resize(to newSize: Int) {
            if newSize > data.length {
                data.length = newSize
            }
        }
    }

    private final class BufferState {
        let id: UInt32
        let poolID: UInt32
        let offset: Int
        let width: Int
        let height: Int
        let stride: Int
        let format: UInt32
        init(id: UInt32, poolID: UInt32, offset: Int, width: Int, height: Int, stride: Int, format: UInt32) {
            self.id = id
            self.poolID = poolID
            self.offset = offset
            self.width = width
            self.height = height
            self.stride = stride
            self.format = format
        }
    }

    private final class SubsurfaceState {
        let id: UInt32
        let surfaceID: UInt32
        let parentSurfaceID: UInt32
        var x: Int32 = 0
        var y: Int32 = 0
        init(id: UInt32, surfaceID: UInt32, parentSurfaceID: UInt32) {
            self.id = id
            self.surfaceID = surfaceID
            self.parentSurfaceID = parentSurfaceID
        }
    }

    private final class PositionerState {
        var width: Int32 = 200
        var height: Int32 = 200
        var anchorX: Int32 = 0
        var anchorY: Int32 = 0
        var anchorW: Int32 = 0
        var anchorH: Int32 = 0
        var anchor: UInt32 = 6   // bottom_left
        var gravity: UInt32 = 8  // bottom_right
        var offsetX: Int32 = 0
        var offsetY: Int32 = 0

        func resolvedOrigin() -> (Int32, Int32) {
            var ax = anchorX
            var ay = anchorY
            switch anchor {
            case 1: ax += anchorW / 2              // top
            case 2: ax += anchorW / 2; ay += anchorH // bottom
            case 3: ay += anchorH / 2              // left
            case 4: ax += anchorW; ay += anchorH / 2 // right
            case 5: break                          // top_left
            case 6: ay += anchorH                  // bottom_left
            case 7: ax += anchorW                  // top_right
            case 8: ax += anchorW; ay += anchorH   // bottom_right
            default: ax += anchorW / 2; ay += anchorH / 2 // none (center)
            }

            var rx = ax + offsetX
            var ry = ay + offsetY
            switch gravity {
            case 1: rx -= width / 2; ry -= height  // top
            case 2: rx -= width / 2                // bottom
            case 3: rx -= width; ry -= height / 2  // left
            case 4: ry -= height / 2               // right
            case 5: rx -= width; ry -= height      // top_left
            case 6: rx -= width                    // bottom_left
            case 7: ry -= height                   // top_right
            case 8: break                          // bottom_right
            default: rx -= width / 2; ry -= height / 2 // none
            }
            return (rx, ry)
        }
    }

    private final class SurfaceState {
        let id: UInt32
        var pendingBufferID: UInt32?
        var committedBufferID: UInt32?
        var bufferScale: Int32 = 1
        var pendingFrameCallbacks: [UInt32] = []
        var xdgSurfaceID: UInt32?
        var xdgToplevelID: UInt32?
        var xdgPopupID: UInt32?
        var popupParentSurfaceID: UInt32?
        var popupOrigin: NSPoint = .zero
        var initialConfigureSent: Bool = false
        var title: String = "Linux App"
        var appID: String = ""
        var nativeWindow: WaylandNativeWindow?
        var countedAsOpenWindow: Bool = false
        var lastImage: CGImage?
        var lastLogicalSize: NSSize = .zero
        var pendingWindowGeometry: CGRect?
        var committedWindowGeometry: CGRect?
        var childSubsurfaceIDs: [UInt32] = []
        var isServerSideDecorated: Bool = true
        init(id: UInt32) { self.id = id }

        /// Active xdg_surface window geometry in logical Wayland surface coordinates
        /// (strips invisible GTK/Qt CSD drop-shadow margins so content aligns flush with NSWindow!).
        var effectiveWindowGeometry: CGRect {
            guard lastLogicalSize.width > 0 && lastLogicalSize.height > 0 else {
                if let g = committedWindowGeometry, g.width > 0 && g.height > 0 {
                    return g
                }
                return .zero
            }
            if let g = committedWindowGeometry, g.width > 0 && g.height > 0 {
                let x = max(0, min(g.origin.x, lastLogicalSize.width - 1))
                let y = max(0, min(g.origin.y, lastLogicalSize.height - 1))
                let w = max(1, min(g.width, lastLogicalSize.width - x))
                let h = max(1, min(g.height, lastLogicalSize.height - y))
                return CGRect(x: x, y: y, width: w, height: h)
            }
            return CGRect(origin: .zero, size: lastLogicalSize)
        }
    }

    private let connection: VZVirtioSocketConnection
    private let keyboardLayout: MLTKeyboardLayout
    private let onWindowDelta: (Int) -> Void
    private let onDisconnect: (WaylandClientSession) -> Void

    private let writeLock = NSLock()
    private var serialCounter: UInt32 = 1
    // Wayland spec (WL_SERVER_ID_START): server-allocated new_id MUST start at 0xFF000000 with no gaps!
    private var nextServerObjectID: UInt32 = 0xFF00_0000
    private var closed = false

    // All protocol state mutated strictly on main queue (matches AppKit NSWindow thread safely!)
    private var objects: [UInt32: ObjectKind] = [1: .display]
    private var pools: [UInt32: ShmPoolState] = [:]
    private var buffers: [UInt32: BufferState] = [:]
    private var surfaces: [UInt32: SurfaceState] = [:]
    private var subsurfaces: [UInt32: SubsurfaceState] = [:]
    private var positioners: [UInt32: PositionerState] = [:]

    private var pointerIDs: [UInt32] = []
    private var keyboardIDs: [UInt32] = []
    private var outputIDs: [UInt32] = []
    private var dataDeviceIDs: [UInt32] = []
    private var dataSourceMimes: [UInt32: [String]] = [:]

    private var focusedSurfaceID: UInt32?
    private var lastSyncedPasteboardCount: Int = -1
    private var activeServerOfferID: UInt32?
    private var activeOfferClipboardData: Data = Data()
    private var wireAccum = Data()

    init(
        connection: VZVirtioSocketConnection,
        keyboardLayout: MLTKeyboardLayout,
        onWindowDelta: @escaping (Int) -> Void,
        onDisconnect: @escaping (WaylandClientSession) -> Void
    ) {
        self.connection = connection
        self.keyboardLayout = keyboardLayout
        self.onWindowDelta = onWindowDelta
        self.onDisconnect = onDisconnect
    }

    private func nextSerial() -> UInt32 {
        serialCounter &+= 1
        if serialCounter == 0 { serialCounter = 1 }
        return serialCounter
    }

    private func nextServerID() -> UInt32 {
        let id = nextServerObjectID
        nextServerObjectID &+= 1
        return id
    }

    func start() {
        let fd = connection.fileDescriptor
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            guard let self else { return }
            // Retain `self.connection` for the entire lifetime of the read loop!
            withExtendedLifetime(self.connection) {
                while true {
                    do {
                        let (ftypeRaw, payload) = try MLTFraming.readTypedFrame(fd: fd)
                        guard let ftype = WLTunnelFrame(rawValue: ftypeRaw) else { continue }
                        DispatchQueue.main.sync {
                            self.handleTunnelFrame(type: ftype, payload: payload)
                        }
                    } catch {
                        break
                    }
                }
                DispatchQueue.main.async {
                    self.teardown()
                }
            }
        }
    }

    private func teardown() {
        if closed { return }
        closed = true
        for (_, surf) in surfaces {
            if let win = surf.nativeWindow {
                win.closeWindow()
                surf.nativeWindow = nil
            }
            if surf.countedAsOpenWindow {
                surf.countedAsOpenWindow = false
                onWindowDelta(-1)
            }
        }
        surfaces.removeAll()
        pools.removeAll()
        buffers.removeAll()
        connection.close()
        onDisconnect(self)
    }

    private func sendTunnel(_ type: WLTunnelFrame, payload: Data) {
        if closed { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try? MLTFraming.writeTypedFrame(fd: connection.fileDescriptor, type: type.rawValue, payload: payload)
    }

    private func sendWire(_ msg: Data) {
        sendTunnel(.wire, payload: msg)
    }

    private func sendDeleteID(_ id: UInt32) {
        // Wayland protocol: wl_display.delete_id is ONLY sent for client-allocated IDs (< 0xFF000000).
        guard id < 0xFF00_0000 else { return }
        var b = WLMessageBuilder(objectID: 1, opcode: 1) // wl_display.delete_id
        b.putUInt32(id)
        sendWire(b.build())
    }

    // MARK: - Incoming Tunnel Frame Dispatch (runs on Main Thread)

    private func handleTunnelFrame(type: WLTunnelFrame, payload: Data) {
        switch type {
        case .shmPoolCreate:
            guard payload.count >= 8 else { return }
            let poolID = payload.subdata(in: 0..<4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            let size = payload.subdata(in: 4..<8).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            pools[poolID] = ShmPoolState(size: Int(size))

        case .shmPoolResize:
            guard payload.count >= 8 else { return }
            let poolID = payload.subdata(in: 0..<4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            let newSize = payload.subdata(in: 4..<8).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            pools[poolID]?.resize(to: Int(newSize))

        case .shmPoolDestroy:
            guard payload.count >= 4 else { return }
            let poolID = payload.subdata(in: 0..<4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            pools.removeValue(forKey: poolID)

        case .shmDataUpdate:
            guard payload.count >= 8 else { return }
            let poolID = payload.subdata(in: 0..<4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            let offset = Int(payload.subdata(in: 4..<8).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) })
            guard let pool = pools[poolID] else { return }
            let pixLen = payload.count - 8
            if offset >= 0 && offset + pixLen <= pool.data.length {
                payload.withUnsafeBytes { raw in
                    guard let src = raw.baseAddress?.advanced(by: 8) else { return }
                    memcpy(pool.data.mutableBytes.advanced(by: offset), src, pixLen)
                }
            }

        case .clipboardSelection:
            // Linux app copied text -> push to macOS NSPasteboard!
            if let str = String(data: payload, encoding: .utf8) {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(str, forType: .string)
                lastSyncedPasteboardCount = pb.changeCount
            }

        case .wire:
            wireAccum.append(payload)
            processWireMessages()

        default:
            break
        }
    }

    private func processWireMessages() {
        while wireAccum.count >= 8 {
            let objID = wireAccum.subdata(in: 0..<4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            let sizeOp = wireAccum.subdata(in: 4..<8).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
            let msgSize = Int(sizeOp >> 16)
            let opcode = UInt16(sizeOp & 0xFFFF)
            if msgSize < 8 {
                wireAccum.removeAll()
                return
            }
            if wireAccum.count < msgSize { break }
            let body = wireAccum.subdata(in: 8..<msgSize)
            wireAccum.removeSubrange(0..<msgSize)
            dispatchWaylandRequest(objID: objID, opcode: opcode, body: body)
        }
    }

    // MARK: - Wayland Request Dispatch

    private func dispatchWaylandRequest(objID: UInt32, opcode: UInt16, body: Data) {
        guard let kind = objects[objID] else { return }
        var r = WLReader(body)

        switch kind {
        case .display:
            switch opcode {
            case 0: // sync(callback)
                guard let cbID = r.readUInt32() else { return }
                var ev = WLMessageBuilder(objectID: cbID, opcode: 0) // wl_callback.done
                ev.putUInt32(nextSerial())
                sendWire(ev.build())
                sendDeleteID(cbID)

            case 1: // get_registry(registry)
                guard let regID = r.readUInt32() else { return }
                objects[regID] = .registry
                advertiseGlobals(registryID: regID)
            default: break
            }

        case .registry:
            if opcode == 0 { // bind(name, iface, version, new_id)
                guard let name = r.readUInt32(),
                      let iface = r.readString(),
                      let version = r.readUInt32(),
                      let newID = r.readUInt32() else { return }
                handleRegistryBind(name: name, iface: iface, version: version, newID: newID)
            }

        case .compositor:
            switch opcode {
            case 0: // create_surface
                guard let sid = r.readUInt32() else { return }
                objects[sid] = .surface(sid)
                surfaces[sid] = SurfaceState(id: sid)
            case 1: // create_region
                guard let rid = r.readUInt32() else { return }
                objects[rid] = .region
            default: break
            }

        case .region:
            if opcode == 0 { // destroy
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .shm:
            if opcode == 0 { // create_pool(id, size)  (fd already handled by guest bridge!)
                guard let poolID = r.readUInt32(), let size = r.readInt32() else { return }
                objects[poolID] = .shmPool(poolID)
                if pools[poolID] == nil {
                    pools[poolID] = ShmPoolState(size: Int(size))
                }
            }

        case .shmPool(let poolID):
            switch opcode {
            case 0: // create_buffer(id, offset, width, height, stride, format)
                guard let bufID = r.readUInt32(),
                      let offset = r.readInt32(),
                      let width = r.readInt32(),
                      let height = r.readInt32(),
                      let stride = r.readInt32(),
                      let format = r.readUInt32() else { return }
                objects[bufID] = .buffer(bufID)
                buffers[bufID] = BufferState(
                    id: bufID, poolID: poolID, offset: Int(offset),
                    width: Int(width), height: Int(height), stride: Int(stride), format: format
                )
            case 1: // destroy
                pools.removeValue(forKey: poolID)
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 2: // resize(newSize)
                if let sz = r.readInt32() {
                    pools[poolID]?.resize(to: Int(sz))
                }
            default: break
            }

        case .buffer(let bufID):
            if opcode == 0 { // destroy
                buffers.removeValue(forKey: bufID)
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .surface(let sid):
            guard let surf = surfaces[sid] else { return }
            switch opcode {
            case 0: // destroy
                destroySurface(sid)
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // attach(buffer, x, y)
                if let bufID = r.readUInt32() {
                    surf.pendingBufferID = (bufID == 0) ? nil : bufID
                }
            case 3: // frame(callback)
                if let cbID = r.readUInt32() {
                    surf.pendingFrameCallbacks.append(cbID)
                }
            case 8: // set_buffer_scale(scale)
                if let sc = r.readInt32(), sc > 0 {
                    surf.bufferScale = sc
                }
            case 6: // commit()
                handleSurfaceCommit(surf)
            default: break
            }

        case .subcompositor:
            switch opcode {
            case 0:
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // get_subsurface(id, surface, parent)
                guard let subID = r.readUInt32(),
                      let childSID = r.readUInt32(),
                      let parentSID = r.readUInt32() else { return }
                objects[subID] = .subsurface(subID)
                subsurfaces[subID] = SubsurfaceState(id: subID, surfaceID: childSID, parentSurfaceID: parentSID)
                surfaces[parentSID]?.childSubsurfaceIDs.append(subID)
            default: break
            }

        case .subsurface(let subID):
            switch opcode {
            case 0: // destroy
                if let sub = subsurfaces.removeValue(forKey: subID) {
                    surfaces[sub.parentSurfaceID]?.childSubsurfaceIDs.removeAll { $0 == subID }
                }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // set_position(x, y)
                if let x = r.readInt32(), let y = r.readInt32() {
                    subsurfaces[subID]?.x = x
                    subsurfaces[subID]?.y = y
                }
            default: break
            }

        case .output:
            if opcode == 0 {
                outputIDs.removeAll { $0 == objID }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .seat:
            switch opcode {
            case 0: // get_pointer
                guard let pid = r.readUInt32() else { return }
                objects[pid] = .pointer
                pointerIDs.append(pid)
            case 1: // get_keyboard
                guard let kid = r.readUInt32() else { return }
                objects[kid] = .keyboard
                keyboardIDs.append(kid)
                sendKeyboardInit(keyboardID: kid)
            case 3: // release
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            default: break
            }

        case .pointer:
            if opcode == 1 {
                pointerIDs.removeAll { $0 == objID }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .keyboard:
            if opcode == 0 {
                keyboardIDs.removeAll { $0 == objID }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .dataDeviceManager:
            switch opcode {
            case 0: // create_data_source
                guard let srcID = r.readUInt32() else { return }
                objects[srcID] = .dataSource
                dataSourceMimes[srcID] = []
            case 1: // get_data_device
                guard let devID = r.readUInt32() else { return }
                objects[devID] = .dataDevice
                dataDeviceIDs.append(devID)
            default: break
            }

        case .dataSource:
            switch opcode {
            case 0: // offer(mime)
                if let mime = r.readString() {
                    dataSourceMimes[objID, default: []].append(mime)
                }
            case 1: // destroy
                dataSourceMimes.removeValue(forKey: objID)
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            default: break
            }

        case .dataDevice:
            switch opcode {
            case 1: // set_selection(source, serial)
                guard let srcID = r.readUInt32() else { return }
                if srcID != 0 {
                    let mimes = dataSourceMimes[srcID] ?? []
                    let chosen = mimes.first(where: { $0 == "text/plain;charset=utf-8" })
                        ?? mimes.first(where: { $0 == "UTF8_STRING" })
                        ?? mimes.first(where: { $0 == "text/plain" })
                    if let mime = chosen {
                        requestClientClipboard(sourceID: srcID, mime: mime)
                    }
                }
            case 2: // release
                dataDeviceIDs.removeAll { $0 == objID }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            default: break
            }

        case .dataOffer:
            switch opcode {
            case 1: // receive(mime, fd) -> guest already saved client pipe FD! Push clipboard data back.
                var pl = Data(capacity: 4 + activeOfferClipboardData.count)
                var oidLE = objID.littleEndian
                withUnsafeBytes(of: &oidLE) { pl.append(contentsOf: $0) }
                pl.append(activeOfferClipboardData)
                sendTunnel(.clipboardPush, payload: pl)
            case 2: // destroy
                if activeServerOfferID == objID { activeServerOfferID = nil }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            default: break
            }

        case .xdgWmBase:
            switch opcode {
            case 0: // destroy
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // create_positioner
                guard let posID = r.readUInt32() else { return }
                objects[posID] = .xdgPositioner
                positioners[posID] = PositionerState()
            case 2: // get_xdg_surface(id, surface)
                guard let xdgSID = r.readUInt32(), let sid = r.readUInt32() else { return }
                objects[xdgSID] = .xdgSurface(sid)
                surfaces[sid]?.xdgSurfaceID = xdgSID
            default: break
            }

        case .xdgPositioner:
            guard let pos = positioners[objID] else { return }
            switch opcode {
            case 0: // destroy
                positioners.removeValue(forKey: objID)
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // set_size
                if let w = r.readInt32(), let h = r.readInt32() { pos.width = w; pos.height = h }
            case 2: // set_anchor_rect
                if let x = r.readInt32(), let y = r.readInt32(), let w = r.readInt32(), let h = r.readInt32() {
                    pos.anchorX = x; pos.anchorY = y; pos.anchorW = w; pos.anchorH = h
                }
            case 3: // set_anchor
                if let a = r.readUInt32() { pos.anchor = a }
            case 4: // set_gravity
                if let g = r.readUInt32() { pos.gravity = g }
            case 6: // set_offset
                if let x = r.readInt32(), let y = r.readInt32() { pos.offsetX = x; pos.offsetY = y }
            default: break
            }

        case .xdgSurface(let sid):
            switch opcode {
            case 0: // destroy
                surfaces[sid]?.xdgSurfaceID = nil
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // get_toplevel(id)
                guard let topID = r.readUInt32(), let surf = surfaces[sid] else { return }
                objects[topID] = .xdgToplevel(sid)
                surf.xdgToplevelID = topID
                ensureNativeWindow(for: surf, isPopup: false)
                // Send initial configure on next commit (or right away per xdg-shell spec!)
                sendToplevelConfigure(surf: surf, width: 0, height: 0, activated: true)
            case 2: // get_popup(id, parent_xdg_surface, positioner)
                guard let popID = r.readUInt32(),
                      let parentXdgID = r.readUInt32(),
                      let posID = r.readUInt32(),
                      let surf = surfaces[sid] else { return }
                objects[popID] = .xdgPopup(sid)
                surf.xdgPopupID = popID
                if case .xdgSurface(let parentSID) = objects[parentXdgID] {
                    surf.popupParentSurfaceID = parentSID
                }
                let pos = positioners[posID] ?? PositionerState()
                let (rx, ry) = pos.resolvedOrigin()
                surf.popupOrigin = NSPoint(x: CGFloat(rx), y: CGFloat(ry))
                ensureNativeWindow(for: surf, isPopup: true, size: NSSize(width: CGFloat(pos.width), height: CGFloat(pos.height)))
                // Send xdg_popup.configure + xdg_surface.configure
                var popCfg = WLMessageBuilder(objectID: popID, opcode: 0)
                popCfg.putInt32(rx)
                popCfg.putInt32(ry)
                popCfg.putInt32(pos.width)
                popCfg.putInt32(pos.height)
                sendWire(popCfg.build())
                if let xid = surf.xdgSurfaceID {
                    var sCfg = WLMessageBuilder(objectID: xid, opcode: 0)
                    sCfg.putUInt32(nextSerial())
                    sendWire(sCfg.build())
                }
                surf.initialConfigureSent = true
            case 3: // set_window_geometry(x, y, width, height)
                if let x = r.readInt32(), let y = r.readInt32(), let w = r.readInt32(), let h = r.readInt32() {
                    if w > 0 && h > 0 {
                        surfaces[sid]?.pendingWindowGeometry = CGRect(
                            x: CGFloat(x),
                            y: CGFloat(y),
                            width: CGFloat(w),
                            height: CGFloat(h)
                        )
                    }
                }
            default: break
            }

        case .xdgToplevel(let sid):
            guard let surf = surfaces[sid] else { return }
            switch opcode {
            case 0: // destroy
                destroySurfaceWindow(surf)
                surf.xdgToplevelID = nil
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 2: // set_title
                if let title = r.readString() {
                    surf.title = title
                    surf.nativeWindow?.setTitle(title)
                }
            case 3: // set_app_id
                if let appID = r.readString() {
                    surf.appID = appID
                }
            case 5: // move(seat, serial) -> allow native macOS drag of CSD headerbars
                surf.nativeWindow?.beginInteractiveMove()
            case 7: // set_max_size
                if let w = r.readInt32(), let h = r.readInt32() {
                    surf.nativeWindow?.setMaxSize(NSSize(width: CGFloat(w), height: CGFloat(h)))
                }
            case 8: // set_min_size
                if let w = r.readInt32(), let h = r.readInt32() {
                    surf.nativeWindow?.setMinSize(NSSize(width: CGFloat(w), height: CGFloat(h)))
                }
            case 9: // set_maximized
                if let win = surf.nativeWindow?.window, !win.isZoomed {
                    win.zoom(nil)
                }
            case 13: // set_minimized
                surf.nativeWindow?.window.miniaturize(nil)
            default: break
            }

        case .xdgPopup(let sid):
            if opcode == 0 { // destroy
                if let surf = surfaces[sid] {
                    destroySurfaceWindow(surf)
                    surf.xdgPopupID = nil
                }
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            }

        case .xdgDecorationManager:
            switch opcode {
            case 0:
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // get_toplevel_decoration(id, toplevel)
                guard let decID = r.readUInt32(), let topID = r.readUInt32() else { return }
                if case .xdgToplevel(let sid) = objects[topID] {
                    objects[decID] = .xdgToplevelDecoration(sid)
                    // Prefer native macOS Server-Side Decorations (mode = 2)
                    var ev = WLMessageBuilder(objectID: decID, opcode: 0)
                    ev.putUInt32(2)
                    sendWire(ev.build())
                }
            default: break
            }

        case .xdgToplevelDecoration(let sid):
            switch opcode {
            case 0:
                objects.removeValue(forKey: objID)
                sendDeleteID(objID)
            case 1: // set_mode(mode)
                let mode = r.readUInt32() ?? 2
                surfaces[sid]?.isServerSideDecorated = (mode != 1)
                surfaces[sid]?.nativeWindow?.setBorderless(mode == 1)
                var ev = WLMessageBuilder(objectID: objID, opcode: 0)
                ev.putUInt32(mode == 1 ? 1 : 2)
                sendWire(ev.build())
            case 2: // unset_mode -> server-side
                surfaces[sid]?.isServerSideDecorated = true
                surfaces[sid]?.nativeWindow?.setBorderless(false)
                var ev = WLMessageBuilder(objectID: objID, opcode: 0)
                ev.putUInt32(2)
                sendWire(ev.build())
            default: break
            }
        }
    }

    // MARK: - Globals & Binding

    private func advertiseGlobals(registryID: UInt32) {
        let list: [(GlobalName, String, UInt32)] = [
            (.compositor, "wl_compositor", 5),
            (.shm, "wl_shm", 1),
            (.subcompositor, "wl_subcompositor", 1),
            (.output, "wl_output", 4),
            (.seat, "wl_seat", 7),
            (.dataDeviceManager, "wl_data_device_manager", 3),
            (.xdgWmBase, "xdg_wm_base", 3),
            (.xdgDecorationManager, "zxdg_decoration_manager_v1", 1)
        ]
        for (g, iface, ver) in list {
            var b = WLMessageBuilder(objectID: registryID, opcode: 0) // wl_registry.global
            b.putUInt32(g.rawValue)
            b.putString(iface)
            b.putUInt32(ver)
            sendWire(b.build())
        }
    }

    private func handleRegistryBind(name: UInt32, iface: String, version: UInt32, newID: UInt32) {
        switch iface {
        case "wl_compositor":
            objects[newID] = .compositor
        case "wl_shm":
            objects[newID] = .shm
            // Advertise ARGB8888 (0) and XRGB8888 (1)
            for fmt: UInt32 in [0, 1] {
                var b = WLMessageBuilder(objectID: newID, opcode: 0)
                b.putUInt32(fmt)
                sendWire(b.build())
            }
        case "wl_subcompositor":
            objects[newID] = .subcompositor
        case "wl_output":
            objects[newID] = .output
            outputIDs.append(newID)
            sendOutputInfo(outputID: newID, version: version)
        case "wl_seat":
            objects[newID] = .seat
            var cap = WLMessageBuilder(objectID: newID, opcode: 0) // capabilities: pointer(1) | keyboard(2)
            cap.putUInt32(3)
            sendWire(cap.build())
            if version >= 2 {
                var nm = WLMessageBuilder(objectID: newID, opcode: 1) // name
                nm.putString("seat0")
                sendWire(nm.build())
            }
        case "wl_data_device_manager":
            objects[newID] = .dataDeviceManager
        case "xdg_wm_base":
            objects[newID] = .xdgWmBase
        case "zxdg_decoration_manager_v1":
            objects[newID] = .xdgDecorationManager
        default:
            break
        }
    }

    private func sendOutputInfo(outputID: UInt32, version: UInt32) {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let backingScale = Int32((screen?.backingScaleFactor ?? 2.0).rounded())
        let physW = Int32((screen?.frame.width ?? 1440) * CGFloat(backingScale))
        let physH = Int32((screen?.frame.height ?? 900) * CGFloat(backingScale))

        var geom = WLMessageBuilder(objectID: outputID, opcode: 0)
        geom.putInt32(0); geom.putInt32(0)
        geom.putInt32(340); geom.putInt32(220) // physical mm
        geom.putInt32(0) // subpixel unknown
        geom.putString("Apple")
        geom.putString("MacLinuxSubsystem Retina")
        geom.putInt32(0) // transform normal
        sendWire(geom.build())

        var mode = WLMessageBuilder(objectID: outputID, opcode: 1)
        mode.putUInt32(3) // CURRENT | PREFERRED
        mode.putInt32(physW)
        mode.putInt32(physH)
        mode.putInt32(60000) // 60 Hz
        sendWire(mode.build())

        if version >= 2 {
            var sc = WLMessageBuilder(objectID: outputID, opcode: 3)
            sc.putInt32(max(1, backingScale))
            sendWire(sc.build())
        }
        if version >= 4 {
            var nm = WLMessageBuilder(objectID: outputID, opcode: 4)
            nm.putString("macOS-0")
            sendWire(nm.build())
            var desc = WLMessageBuilder(objectID: outputID, opcode: 5)
            desc.putString("Apple Silicon Retina Display")
            sendWire(desc.build())
        }
        if version >= 2 {
            let done = WLMessageBuilder(objectID: outputID, opcode: 2)
            sendWire(done.build())
        }
    }

    private func sendKeyboardInit(keyboardID: UInt32) {
        // Send dynamic macOS XKB keymap (AltGr WEur / de-us) via guest memfd tunnel!
        let keymap = XKBKeymapGenerator.generateKeymap(layout: keyboardLayout)
        var pl = Data(capacity: 4 + keymap.count)
        var kidLE = keyboardID.littleEndian
        withUnsafeBytes(of: &kidLE) { pl.append(contentsOf: $0) }
        pl.append(keymap)
        sendTunnel(.keymap, payload: pl)

        // repeat_info(rate=30 keys/s, delay=400ms)
        var rep = WLMessageBuilder(objectID: keyboardID, opcode: 5)
        rep.putInt32(30)
        rep.putInt32(400)
        sendWire(rep.build())
    }

    // MARK: - Surface Commit, Buffer Blitting & Native NSWindow Management

    private func ensureNativeWindow(for surf: SurfaceState, isPopup: Bool, size: NSSize = NSSize(width: 640, height: 480)) {
        if surf.nativeWindow != nil { return }
        let parentWin = surf.popupParentSurfaceID.flatMap { surfaces[$0]?.nativeWindow?.window }
        let win = WaylandNativeWindow(
            surfaceID: surf.id,
            isPopup: isPopup,
            initialSize: size,
            parentWindow: parentWin,
            popupOrigin: surf.popupOrigin
        )
        win.setDelegate(self)
        win.setTitle(surf.title)
        surf.nativeWindow = win
        if !isPopup && !surf.countedAsOpenWindow {
            surf.countedAsOpenWindow = true
            onWindowDelta(1)
        }
        // Tell surface which output it is on so Retina scale=2 activates immediately!
        for oid in outputIDs {
            var enter = WLMessageBuilder(objectID: surf.id, opcode: 0) // wl_surface.enter
            enter.putUInt32(oid)
            sendWire(enter.build())
        }
    }

    private func destroySurfaceWindow(_ surf: SurfaceState) {
        if let win = surf.nativeWindow {
            win.closeWindow()
            surf.nativeWindow = nil
        }
        if surf.countedAsOpenWindow {
            surf.countedAsOpenWindow = false
            onWindowDelta(-1)
        }
    }

    private func destroySurface(_ sid: UInt32) {
        if let surf = surfaces.removeValue(forKey: sid) {
            destroySurfaceWindow(surf)
        }
    }

    private func sendToplevelConfigure(surf: SurfaceState, width: Int32, height: Int32, activated: Bool) {
        guard let topID = surf.xdgToplevelID, let xdgSID = surf.xdgSurfaceID else { return }
        var topCfg = WLMessageBuilder(objectID: topID, opcode: 0)
        topCfg.putInt32(width)
        topCfg.putInt32(height)
        topCfg.putUInt32Array(activated ? [4] : []) // XDG_TOPLEVEL_STATE_ACTIVATED = 4
        sendWire(topCfg.build())

        var xdgCfg = WLMessageBuilder(objectID: xdgSID, opcode: 0)
        xdgCfg.putUInt32(nextSerial())
        sendWire(xdgCfg.build())
        surf.initialConfigureSent = true
    }

    private func handleSurfaceCommit(_ surf: SurfaceState) {
        // Send initial xdg configure if client committed before receiving it
        if surf.xdgToplevelID != nil && !surf.initialConfigureSent {
            sendToplevelConfigure(surf: surf, width: 0, height: 0, activated: true)
        }

        // Promote double-buffered xdg_surface window geometry on commit
        if let pendingGeom = surf.pendingWindowGeometry {
            surf.committedWindowGeometry = pendingGeom
            surf.pendingWindowGeometry = nil
        }

        if let bufID = surf.pendingBufferID {
            surf.committedBufferID = bufID
            surf.pendingBufferID = nil

            if let buf = buffers[bufID], let img = makeCGImage(from: buf) {
                let scale = CGFloat(max(1, surf.bufferScale))
                surf.lastImage = img
                surf.lastLogicalSize = NSSize(
                    width: CGFloat(buf.width) / scale,
                    height: CGFloat(buf.height) / scale
                )
            }
            // Immediately release buffer since CGImage made a backing copy
            let rel = WLMessageBuilder(objectID: bufID, opcode: 0) // wl_buffer.release
            sendWire(rel.build())
        }

        // Render this surface (cropped to xdg_surface window_geometry so CSD shadow borders are stripped cleanly!)
        if let win = surf.nativeWindow {
            presentSurface(surf, on: win)
        } else if let sub = subsurfaces.values.first(where: { $0.surfaceID == surf.id }),
                  let parent = surfaces[sub.parentSurfaceID],
                  let pWin = parent.nativeWindow {
            presentSurface(parent, on: pWin)
        }

        // Fire pending frame callbacks cleanly (~16ms pacing when client requests continuous animation)
        if !surf.pendingFrameCallbacks.isEmpty {
            let callbacks = surf.pendingFrameCallbacks
            surf.pendingFrameCallbacks.removeAll()
            let nowMs = UInt32(truncatingIfNeeded: UInt64(ProcessInfo.processInfo.systemUptime * 1000.0))
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
                guard let self, !self.closed else { return }
                for cb in callbacks {
                    var ev = WLMessageBuilder(objectID: cb, opcode: 0)
                    ev.putUInt32(nowMs)
                    self.sendWire(ev.build())
                    self.sendDeleteID(cb)
                }
            }
        }
    }

    private func presentSurface(_ surf: SurfaceState, on win: WaylandNativeWindow) {
        let geom = surf.effectiveWindowGeometry
        let displaySize = (geom.width > 0 && geom.height > 0) ? geom.size : surf.lastLogicalSize
        var displayImage = surf.lastImage

        if let rawImg = surf.lastImage,
           surf.lastLogicalSize.width > 0,
           surf.lastLogicalSize.height > 0,
           (geom.origin.x > 0 || geom.origin.y > 0 || abs(geom.width - surf.lastLogicalSize.width) > 0.5 || abs(geom.height - surf.lastLogicalSize.height) > 0.5) {
            let scaleX = CGFloat(rawImg.width) / surf.lastLogicalSize.width
            let scaleY = CGFloat(rawImg.height) / surf.lastLogicalSize.height
            let pxX = max(0, min(Int((geom.origin.x * scaleX).rounded()), rawImg.width - 1))
            let pxY = max(0, min(Int((geom.origin.y * scaleY).rounded()), rawImg.height - 1))
            let pxW = max(1, min(Int((geom.width * scaleX).rounded()), rawImg.width - pxX))
            let pxH = max(1, min(Int((geom.height * scaleY).rounded()), rawImg.height - pxY))
            if let cropped = rawImg.cropping(to: CGRect(x: pxX, y: pxY, width: pxW, height: pxH)) {
                displayImage = cropped
            }
        }

        let subs = collectSubsurfaces(for: surf, originOffset: geom.origin)
        win.present(image: displayImage, logicalSize: displaySize, subsurfaces: subs)
    }

    private func collectSubsurfaces(for parent: SurfaceState, originOffset: CGPoint = .zero) -> [SubsurfaceRenderItem] {
        var items: [SubsurfaceRenderItem] = []
        for subID in parent.childSubsurfaceIDs {
            guard let sub = subsurfaces[subID],
                  let child = surfaces[sub.surfaceID],
                  let img = child.lastImage else { continue }
            items.append(SubsurfaceRenderItem(
                image: img,
                x: CGFloat(sub.x) - originOffset.x,
                y: CGFloat(sub.y) - originOffset.y,
                width: child.lastLogicalSize.width,
                height: child.lastLogicalSize.height
            ))
        }
        return items
    }

    private func makeCGImage(from buf: BufferState) -> CGImage? {
        guard let pool = pools[buf.poolID],
              buf.width > 0, buf.height > 0, buf.stride > 0 else { return nil }
        let totalBytes = buf.height * buf.stride
        guard buf.offset >= 0 && buf.offset + totalBytes <= pool.data.length else { return nil }

        // Copy pixel slice so client can immediately reuse wl_shm buffer safely
        let slice = Data(bytes: pool.data.bytes.advanced(by: buf.offset), count: totalBytes)
        guard let provider = CGDataProvider(data: slice as CFData) else { return nil }

        // Wayland ARGB8888 (0) / XRGB8888 (1) on little-endian ARM64 = bytes B, G, R, A in memory
        // -> CoreGraphics byteOrder32Little + premultipliedFirst (ARGB) or noneSkipFirst (XRGB)!
        let alphaInfo: CGImageAlphaInfo = (buf.format == 0) ? .premultipliedFirst : .noneSkipFirst
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | alphaInfo.rawValue)

        return CGImage(
            width: buf.width,
            height: buf.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: buf.stride,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // MARK: - Clipboard Bridge (macOS NSPasteboard <-> Wayland wl_data_device)

    private func syncMacPasteboardToWaylandIfChanged() {
        guard !dataDeviceIDs.isEmpty else { return }
        let pb = NSPasteboard.general
        if pb.changeCount == lastSyncedPasteboardCount { return }
        guard let str = pb.string(forType: .string) else { return }
        lastSyncedPasteboardCount = pb.changeCount
        activeOfferClipboardData = Data(str.utf8)

        for devID in dataDeviceIDs {
            let offerID = nextServerID()
            objects[offerID] = .dataOffer
            activeServerOfferID = offerID

            var newOffer = WLMessageBuilder(objectID: devID, opcode: 0) // wl_data_device.data_offer
            newOffer.putUInt32(offerID)
            sendWire(newOffer.build())

            for mime in ["text/plain;charset=utf-8", "UTF8_STRING", "text/plain"] {
                var off = WLMessageBuilder(objectID: offerID, opcode: 0) // wl_data_offer.offer
                off.putString(mime)
                sendWire(off.build())
            }

            var sel = WLMessageBuilder(objectID: devID, opcode: 5) // wl_data_device.selection
            sel.putUInt32(offerID)
            sendWire(sel.build())
        }
    }

    private func requestClientClipboard(sourceID: UInt32, mime: String) {
        let mimeBytes = Data(mime.utf8)
        var pl = Data(capacity: 8 + mimeBytes.count)
        var sidLE = sourceID.littleEndian
        var lenLE = UInt32(mimeBytes.count).littleEndian
        withUnsafeBytes(of: &sidLE) { pl.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenLE) { pl.append(contentsOf: $0) }
        pl.append(mimeBytes)
        sendTunnel(.clipboardRequest, payload: pl)
    }

    // MARK: - WaylandWindowDelegate (AppKit -> Wayland Events)

    private func nowMs() -> UInt32 {
        UInt32(truncatingIfNeeded: UInt64(ProcessInfo.processInfo.systemUptime * 1000.0))
    }

    func windowDidResize(surfaceID: UInt32, width: Int32, height: Int32) {
        guard let surf = surfaces[surfaceID] else { return }
        sendToplevelConfigure(surf: surf, width: width, height: height, activated: (focusedSurfaceID == surfaceID))
    }

    func windowDidRequestClose(surfaceID: UInt32) {
        guard let surf = surfaces[surfaceID], let topID = surf.xdgToplevelID else { return }
        let ev = WLMessageBuilder(objectID: topID, opcode: 1) // xdg_toplevel.close
        sendWire(ev.build())
    }

    func windowDidChangeFocus(surfaceID: UInt32, focused: Bool) {
        guard let surf = surfaces[surfaceID] else { return }
        if focused {
            focusedSurfaceID = surfaceID
            let serial = nextSerial()
            for kid in keyboardIDs {
                var enter = WLMessageBuilder(objectID: kid, opcode: 1) // wl_keyboard.enter
                enter.putUInt32(serial)
                enter.putUInt32(surfaceID)
                enter.putArray(Data()) // empty pressed keys array
                sendWire(enter.build())
            }
            sendModifiers(flags: NSEvent.modifierFlags)
            // Push macOS clipboard updates into Wayland when window focuses!
            syncMacPasteboardToWaylandIfChanged()
            let geom = surf.effectiveWindowGeometry
            sendToplevelConfigure(
                surf: surf,
                width: Int32(geom.width.rounded()),
                height: Int32(geom.height.rounded()),
                activated: true
            )
        } else if focusedSurfaceID == surfaceID {
            focusedSurfaceID = nil
            let serial = nextSerial()
            for kid in keyboardIDs {
                var leave = WLMessageBuilder(objectID: kid, opcode: 2) // wl_keyboard.leave
                leave.putUInt32(serial)
                leave.putUInt32(surfaceID)
                sendWire(leave.build())
            }
            let geom = surf.effectiveWindowGeometry
            sendToplevelConfigure(
                surf: surf,
                width: Int32(geom.width.rounded()),
                height: Int32(geom.height.rounded()),
                activated: false
            )
        }
    }

    func windowPointerEnter(surfaceID: UInt32, x: Double, y: Double) {
        let off = surfaces[surfaceID]?.effectiveWindowGeometry.origin ?? .zero
        let wx = x + Double(off.x)
        let wy = y + Double(off.y)
        let serial = nextSerial()
        for pid in pointerIDs {
            var enter = WLMessageBuilder(objectID: pid, opcode: 0)
            enter.putUInt32(serial)
            enter.putUInt32(surfaceID)
            enter.putFixed(wx)
            enter.putFixed(wy)
            sendWire(enter.build())
            sendWire(WLMessageBuilder(objectID: pid, opcode: 5).build()) // frame
        }
    }

    func windowPointerLeave(surfaceID: UInt32) {
        let serial = nextSerial()
        for pid in pointerIDs {
            var leave = WLMessageBuilder(objectID: pid, opcode: 1)
            leave.putUInt32(serial)
            leave.putUInt32(surfaceID)
            sendWire(leave.build())
            sendWire(WLMessageBuilder(objectID: pid, opcode: 5).build())
        }
    }

    func windowPointerMotion(surfaceID: UInt32, x: Double, y: Double) {
        let off = surfaces[surfaceID]?.effectiveWindowGeometry.origin ?? .zero
        let wx = x + Double(off.x)
        let wy = y + Double(off.y)
        let t = nowMs()
        for pid in pointerIDs {
            var mot = WLMessageBuilder(objectID: pid, opcode: 2)
            mot.putUInt32(t)
            mot.putFixed(wx)
            mot.putFixed(wy)
            sendWire(mot.build())
            sendWire(WLMessageBuilder(objectID: pid, opcode: 5).build())
        }
    }

    func windowPointerButton(surfaceID: UInt32, button: UInt32, pressed: Bool) {
        let serial = nextSerial()
        let t = nowMs()
        for pid in pointerIDs {
            var btn = WLMessageBuilder(objectID: pid, opcode: 3)
            btn.putUInt32(serial)
            btn.putUInt32(t)
            btn.putUInt32(button)
            btn.putUInt32(pressed ? 1 : 0)
            sendWire(btn.build())
            sendWire(WLMessageBuilder(objectID: pid, opcode: 5).build())
        }
    }

    func windowPointerScroll(surfaceID: UInt32, dx: Double, dy: Double) {
        let t = nowMs()
        for pid in pointerIDs {
            if dy != 0 {
                var ax = WLMessageBuilder(objectID: pid, opcode: 4)
                ax.putUInt32(t)
                ax.putUInt32(0) // vertical
                ax.putFixed(dy)
                sendWire(ax.build())
            }
            if dx != 0 {
                var ax = WLMessageBuilder(objectID: pid, opcode: 4)
                ax.putUInt32(t)
                ax.putUInt32(1) // horizontal
                ax.putFixed(dx)
                sendWire(ax.build())
            }
            sendWire(WLMessageBuilder(objectID: pid, opcode: 5).build())
        }
    }

    func windowKeyEvent(surfaceID: UInt32, macKeyCode: UInt16, pressed: Bool, flags: NSEvent.ModifierFlags) {
        // Refresh macOS clipboard before Ctrl+V / Cmd+V paste!
        if pressed && macKeyCode == 0x09 /* V */ && (flags.contains(.control) || flags.contains(.command)) {
            syncMacPasteboardToWaylandIfChanged()
        }
        guard let evdev = XKBKeymapGenerator.macToEvdev[macKeyCode] else { return }

        // Ensure Wayland modifiers match exact event flags (including Option -> Mod5 for Alt+a -> ä!)
        sendModifiers(flags: flags)

        let serial = nextSerial()
        let t = nowMs()
        for kid in keyboardIDs {
            var ev = WLMessageBuilder(objectID: kid, opcode: 3) // wl_keyboard.key
            ev.putUInt32(serial)
            ev.putUInt32(t)
            ev.putUInt32(evdev)
            ev.putUInt32(pressed ? 1 : 0)
            sendWire(ev.build())
        }
    }

    func windowModifiersChanged(surfaceID: UInt32, flags: NSEvent.ModifierFlags) {
        sendModifiers(flags: flags)
    }

    private func sendModifiers(flags: NSEvent.ModifierFlags) {
        let (dep, locked) = XKBKeymapGenerator.xkbModifiers(from: flags)
        let serial = nextSerial()
        for kid in keyboardIDs {
            var ev = WLMessageBuilder(objectID: kid, opcode: 4) // wl_keyboard.modifiers
            ev.putUInt32(serial)
            ev.putUInt32(dep)
            ev.putUInt32(0) // latched
            ev.putUInt32(locked)
            ev.putUInt32(0) // group 0
            sendWire(ev.build())
        }
    }
}
