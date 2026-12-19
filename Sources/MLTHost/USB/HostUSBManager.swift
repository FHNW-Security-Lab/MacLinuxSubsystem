import Foundation
import Darwin
import IOKit
import IOKit.usb
import Virtualization
import CUSBBridge
import MLTShared

/// Enumerates external macOS USB devices via IOKit (zero polling, hot-plug driven) and forwards
/// user-selected devices into the Linux VM over Virtio-VSOCK Port 5005 using the native Linux
/// kernel `vhci-hcd` USB/IP protocol (no restricted entitlements, no extra guest packages needed).
public final class HostUSBManager: @unchecked Sendable {
    public var onDevicesChanged: (([MLTUSBDeviceInfo]) -> Void)?

    private final class ActiveUSBSession {
        let locationID: UInt32
        let devID: UInt32
        let speed: Int
        var attachedPort: Int?
        var cHandle: OpaquePointer?
        let writeLock = NSLock()
        let inflightLock = NSLock()
        var inflight: [UInt32: (ep: UInt8, isIn: Int32)] = [:]
        var vsockConnection: VZVirtioSocketConnection?
        var endpointQueues: [Int: DispatchQueue] = [:]
        var closed = false

        init(locationID: UInt32, devID: UInt32, speed: Int, cHandle: OpaquePointer) {
            self.locationID = locationID
            self.devID = devID
            self.speed = speed
            self.cHandle = cHandle
        }

        func queueFor(ep: UInt8, isIn: Int32) -> DispatchQueue {
            let key = (Int(ep) << 1) | (isIn != 0 ? 1 : 0)
            return inflightLock.withLock {
                if let q = endpointQueues[key] { return q }
                let q = DispatchQueue(label: "dev.maclinuxsubsystem.usb.\(devID).ep\(ep).\(isIn)")
                endpointQueues[key] = q
                return q
            }
        }

        func closeAndRelease() {
            let handle: OpaquePointer? = inflightLock.withLock {
                if closed { return nil }
                closed = true
                let h = cHandle
                cHandle = nil
                return h
            }
            vsockConnection?.close()
            vsockConnection = nil
            if let handle {
                // Abort any blocked Interrupt/Bulk reads before closing
                for ep: UInt8 in 1..<16 {
                    mlt_usb_abort_endpoint(handle, ep, 0)
                    mlt_usb_abort_endpoint(handle, ep, 1)
                }
                mlt_usb_close(handle)
            }
        }
    }

    private let lock = NSLock()
    private var devicesByLocation: [UInt32: MLTUSBDeviceInfo] = [:]
    private var sessionsByLocation: [UInt32: ActiveUSBSession] = [:]
    private var sessionsByDevID: [UInt32: ActiveUSBSession] = [:]
    private var nextDevNum: UInt32 = 1

    private var notifyPort: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0

    private let ioQueue = DispatchQueue(label: "dev.maclinuxsubsystem.usb-vsock", attributes: .concurrent)

    public init() {
        _ = refreshDevices(notify: false)
    }

    deinit {
        stopMonitoring()
        detachAllLocalSessions()
    }

    public func currentDevices() -> [MLTUSBDeviceInfo] {
        lock.withLock {
            devicesByLocation.values.sorted {
                if $0.isAttached != $1.isAttached { return $0.isAttached && !$1.isAttached }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }
    }

    public func attachedCount() -> Int {
        lock.withLock { sessionsByLocation.count }
    }

    // MARK: - Event-Driven Hot-Plug Monitoring (Zero Polling)

    public func startMonitoring() {
        guard notifyPort == nil else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        let runLoopSrc = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSrc, .commonModes)
        self.notifyPort = port

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { refcon, iter in
            // Drain iterator so IOKit rearms notification
            var obj = IOIteratorNext(iter)
            while obj != 0 {
                IOObjectRelease(obj)
                obj = IOIteratorNext(iter)
            }
            guard let refcon else { return }
            let mgr = Unmanaged<HostUSBManager>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                _ = mgr.refreshDevices(notify: true)
            }
        }

        if let matchAdd = IOServiceMatching("IOUSBHostDevice") {
            let kr = IOServiceAddMatchingNotification(port, kIOMatchedNotification, matchAdd, callback, selfPtr, &addedIter)
            if kr == KERN_SUCCESS {
                var obj = IOIteratorNext(addedIter)
                while obj != 0 { IOObjectRelease(obj); obj = IOIteratorNext(addedIter) }
            }
        }
        if let matchRem = IOServiceMatching("IOUSBHostDevice") {
            let kr = IOServiceAddMatchingNotification(port, kIOTerminatedNotification, matchRem, callback, selfPtr, &removedIter)
            if kr == KERN_SUCCESS {
                var obj = IOIteratorNext(removedIter)
                while obj != 0 { IOObjectRelease(obj); obj = IOIteratorNext(removedIter) }
            }
        }
        _ = refreshDevices(notify: false)
    }

    public func stopMonitoring() {
        if addedIter != 0 { IOObjectRelease(addedIter); addedIter = 0 }
        if removedIter != 0 { IOObjectRelease(removedIter); removedIter = 0 }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
    }

    @discardableResult
    public func refreshDevices(notify: Bool) -> [MLTUSBDeviceInfo] {
        var found: [UInt32: MLTUSBDeviceInfo] = [:]
        guard let match = IOServiceMatching("IOUSBHostDevice") ?? IOServiceMatching(kIOUSBDeviceClassName) else {
            return currentDevices()
        }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else {
            return currentDevices()
        }
        defer { IOObjectRelease(iter) }

        var svc = IOIteratorNext(iter)
        while svc != 0 {
            defer {
                IOObjectRelease(svc)
                svc = IOIteratorNext(iter)
            }
            if let info = Self.readDeviceInfo(service: svc) {
                found[info.locationID] = info
            }
        }

        var unpluggedSessions: [ActiveUSBSession] = []
        let list: [MLTUSBDeviceInfo] = lock.withLock {
            // Reconcile attached sessions & detect physical unplugs
            for (loc, sess) in sessionsByLocation {
                if var info = found[loc] {
                    info.isAttached = true
                    info.attachedPort = sess.attachedPort
                    found[loc] = info
                } else {
                    unpluggedSessions.append(sess)
                    sessionsByLocation.removeValue(forKey: loc)
                    sessionsByDevID.removeValue(forKey: sess.devID)
                }
            }
            devicesByLocation = found
            return devicesByLocation.values.sorted {
                if $0.isAttached != $1.isAttached { return $0.isAttached && !$1.isAttached }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }

        for sess in unpluggedSessions {
            MLTLogger.shared.log("Shared USB device 0x\(String(sess.locationID, radix: 16)) unplugged; cleaning up")
            sess.closeAndRelease()
        }

        if notify {
            DispatchQueue.main.async { [weak self] in
                self?.onDevicesChanged?(list)
            }
        }
        return list
    }

    private static func readDeviceInfo(service: io_service_t) -> MLTUSBDeviceInfo? {
        guard let loc = readUInt32Prop(service, "locationID"), loc != 0 else { return nil }
        guard let vid = readUInt16Prop(service, "idVendor"),
              let pid = readUInt16Prop(service, "idProduct"),
              vid != 0 else { return nil }

        let devClass = UInt8(readUInt32Prop(service, "bDeviceClass") ?? 0)
        // Skip USB Hubs (class 9)
        if devClass == 9 { return nil }
        // Skip Apple internal built-in hardware (trackpad, built-in keyboard, T2, internal camera/bridge)
        if let builtIn = readBoolProp(service, "Built-In"), builtIn { return nil }
        if let nonRem = readStringProp(service, "non-removable"), nonRem.lowercased() == "yes" { return nil }

        let vendorName = readStringProp(service, "USB Vendor Name")
            ?? readStringProp(service, "kUSBVendorString")
            ?? ""
        let productName = readStringProp(service, "USB Product Name")
            ?? readStringProp(service, "kUSBProductString")
            ?? ""
        let serial = readStringProp(service, "USB Serial Number")
            ?? readStringProp(service, "kUSBSerialNumberString")

        // Read IOKit "Device Speed" (0=Low, 1=Full, 2=High, 3=Super, 4=Super+)
        // Note: Apple's newer "USBSpeed" uses a different enum (1=Full, 2=Low, 3=High, 4=Super, 5=Super+)!
        var linuxSpeed: Int = 3
        if let devSpeed = readUInt32Prop(service, "Device Speed") {
            switch devSpeed {
            case 0: linuxSpeed = 1 // USB_SPEED_LOW
            case 1: linuxSpeed = 2 // USB_SPEED_FULL
            case 2: linuxSpeed = 3 // USB_SPEED_HIGH
            case 3: linuxSpeed = 5 // USB_SPEED_SUPER
            case 4, 5: linuxSpeed = 6 // USB_SPEED_SUPER_PLUS
            default: linuxSpeed = 3
            }
        } else if let usbSpeed = readUInt32Prop(service, "USBSpeed") {
            switch usbSpeed {
            case 1: linuxSpeed = 2 // Full
            case 2: linuxSpeed = 1 // Low
            case 3: linuxSpeed = 3 // High
            case 4: linuxSpeed = 5 // Super
            case 5: linuxSpeed = 6 // Super+
            default: linuxSpeed = 3
            }
        }
        // Sanity check against USB spec: USB 3.x SuperSpeed MUST have bcdUSB >= 0x0300 and bMaxPacketSize0 == 9 (2^9 = 512)
        if linuxSpeed >= 5 {
            let bcdUSB = readUInt32Prop(service, "bcdUSB") ?? 0
            let maxPkt0 = readUInt32Prop(service, "bMaxPacketSize0") ?? 0
            if (bcdUSB > 0 && bcdUSB < 0x0300) || (maxPkt0 > 0 && maxPkt0 != 9) {
                linuxSpeed = 3
            }
        }

        return MLTUSBDeviceInfo(
            locationID: loc,
            vendorID: vid,
            productID: pid,
            vendorName: vendorName,
            productName: productName,
            serialNumber: serial,
            deviceClass: devClass,
            speed: linuxSpeed
        )
    }

    private static func readUInt32Prop(_ svc: io_service_t, _ key: String) -> UInt32? {
        guard let ref = IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let num = ref as? NSNumber { return num.uint32Value }
        return nil
    }

    private static func readUInt16Prop(_ svc: io_service_t, _ key: String) -> UInt16? {
        guard let v = readUInt32Prop(svc, key) else { return nil }
        return UInt16(truncatingIfNeeded: v)
    }

    private static func readBoolProp(_ svc: io_service_t, _ key: String) -> Bool? {
        guard let ref = IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        if let num = ref as? NSNumber { return num.boolValue }
        return nil
    }

    private static func readStringProp(_ svc: io_service_t, _ key: String) -> String? {
        guard let ref = IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return ref as? String
    }

    // MARK: - Attach / Detach Coordination (Called by AppDelegate / VMManager)

    /// Opens the macOS USB device exclusively and registers a pending USB/IP session,
    /// returning `(devID, speed, displayName)` for the caller to send `usb_attach` to the guest.
    public func prepareAttach(locationID: UInt32) throws -> (devID: UInt32, speed: Int, displayName: String) {
        _ = refreshDevices(notify: false)

        let info: MLTUSBDeviceInfo = try lock.withLock {
            if sessionsByLocation[locationID] != nil {
                throw NSError(domain: "mlt.usb", code: 1, userInfo: [NSLocalizedDescriptionKey: "USB device is already shared into Linux."])
            }
            guard let dev = devicesByLocation[locationID] else {
                throw NSError(domain: "mlt.usb", code: 2, userInfo: [NSLocalizedDescriptionKey: "USB device not found. Refresh the device list and try again."])
            }
            return dev
        }

        var cHandle: OpaquePointer?
        var errBuf = [CChar](repeating: 0, count: 512)
        let rc = mlt_usb_open(locationID, &cHandle, &errBuf, errBuf.count)
        guard rc == 0, let handle = cHandle else {
            let msg = String(cString: errBuf)
            lock.withLock {
                devicesByLocation[locationID]?.lastError = msg
            }
            throw NSError(domain: "mlt.usb", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "Failed to open USB device (0x\(String(rc, radix: 16)))" : msg])
        }

        let devID: UInt32 = lock.withLock {
            let num = nextDevNum
            nextDevNum = (nextDevNum % 120) + 1
            let id = (UInt32(1) << 16) | num
            let session = ActiveUSBSession(locationID: locationID, devID: id, speed: info.speed, cHandle: handle)
            sessionsByLocation[locationID] = session
            sessionsByDevID[id] = session
            devicesByLocation[locationID]?.isAttached = true
            devicesByLocation[locationID]?.lastError = nil
            return id
        }

        MLTLogger.shared.log("Opened macOS USB device \(info.displayName) (\(info.vidPidString), loc=0x\(String(locationID, radix: 16))) as devid=0x\(String(devID, radix: 16))")
        return (devID, info.speed, info.displayName)
    }

    public func markAttachSucceeded(locationID: UInt32, port: Int) {
        let list: [MLTUSBDeviceInfo] = lock.withLock {
            sessionsByLocation[locationID]?.attachedPort = port
            devicesByLocation[locationID]?.isAttached = true
            devicesByLocation[locationID]?.attachedPort = port
            devicesByLocation[locationID]?.lastError = nil
            return devicesByLocation.values.sorted {
                if $0.isAttached != $1.isAttached { return $0.isAttached && !$1.isAttached }
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.onDevicesChanged?(list)
        }
    }

    public func cancelOrDetachLocal(locationID: UInt32) -> (port: Int?, displayName: String) {
        let (session, name): (ActiveUSBSession?, String) = lock.withLock {
            let s = sessionsByLocation.removeValue(forKey: locationID)
            if let s {
                sessionsByDevID.removeValue(forKey: s.devID)
            }
            let n = devicesByLocation[locationID]?.displayName ?? "USB Device"
            devicesByLocation[locationID]?.isAttached = false
            devicesByLocation[locationID]?.attachedPort = nil
            return (s, n)
        }
        let port = session?.attachedPort
        session?.closeAndRelease()
        let list = currentDevices()
        DispatchQueue.main.async { [weak self] in
            self?.onDevicesChanged?(list)
        }
        return (port, name)
    }

    public func detachAllLocalSessions() {
        let all: [ActiveUSBSession] = lock.withLock {
            let s = Array(sessionsByLocation.values)
            sessionsByLocation.removeAll()
            sessionsByDevID.removeAll()
            for loc in devicesByLocation.keys {
                devicesByLocation[loc]?.isAttached = false
                devicesByLocation[loc]?.attachedPort = nil
            }
            return s
        }
        for s in all {
            s.closeAndRelease()
        }
        let list = currentDevices()
        DispatchQueue.main.async { [weak self] in
            self?.onDevicesChanged?(list)
        }
    }

    // MARK: - VSOCK Port 5005: Linux vhci-hcd USB/IP Wire Server

    public func handleUSBVSOCKConnection(_ connection: VZVirtioSocketConnection) {
        ioQueue.async { [weak self] in
            guard let self else {
                connection.close()
                return
            }
            let fd = connection.fileDescriptor
            var nosig: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

            // Read 4-byte big-endian devID preamble from guest usb_vhci.go
            guard let idBytes = Self.readExact(fd: fd, count: 4) else {
                connection.close()
                return
            }
            let devID = Self.readU32BE(idBytes, 0)
            guard let session: ActiveUSBSession = self.lock.withLock({ self.sessionsByDevID[devID] }) else {
                MLTLogger.shared.log("USB/IP VSOCK connection for unknown devid 0x\(String(devID, radix: 16))", level: "WARN")
                connection.close()
                return
            }
            session.vsockConnection = connection

            defer {
                _ = self.cancelOrDetachLocal(locationID: session.locationID)
            }

            // USB/IP URB loop (48-byte big-endian usbip_header)
            while true {
                guard let hdr = Self.readExact(fd: fd, count: 48) else { break }
                let command = Self.readU32BE(hdr, 0)
                let seqnum = Self.readU32BE(hdr, 4)
                let direction = Self.readU32BE(hdr, 12) // 0=OUT, 1=IN
                let ep = UInt8(Self.readU32BE(hdr, 16) & 0x0F)

                if command == 0x0000_0001 {
                    // USBIP_CMD_SUBMIT
                    let xferLen = Int(Self.readI32BE(hdr, 24))
                    let setup = Data(hdr[40..<48])
                    let outPayload: Data
                    if direction == 0 && xferLen > 0 {
                        guard let data = Self.readExact(fd: fd, count: xferLen) else { break }
                        outPayload = data
                    } else {
                        outPayload = Data()
                    }
                    let isIn: Int32 = (direction != 0) ? 1 : 0
                    let q = session.queueFor(ep: ep, isIn: isIn)
                    session.inflightLock.withLock {
                        session.inflight[seqnum] = (ep, isIn)
                    }
                    q.async { [weak self] in
                        self?.executeURB(
                            session: session,
                            fd: fd,
                            seqnum: seqnum,
                            ep: ep,
                            isIn: isIn,
                            xferLen: max(0, xferLen),
                            setup: setup,
                            outPayload: outPayload
                        )
                    }
                } else if command == 0x0000_0002 {
                    // USBIP_CMD_UNLINK
                    let unlinkSeq = Self.readU32BE(hdr, 20)
                    let target = session.inflightLock.withLock { session.inflight[unlinkSeq] }
                    var unlinkStatus: Int32 = 0
                    if let target, let handle = session.cHandle {
                        if target.ep > 0 {
                            mlt_usb_abort_endpoint(handle, target.ep, target.isIn)
                        }
                        unlinkStatus = -104 // -ECONNRESET
                    }
                    var reply = Data(count: 48)
                    Self.putU32BE(&reply, 0, 0x0000_0004) // USBIP_RET_UNLINK
                    Self.putU32BE(&reply, 4, seqnum)
                    Self.putI32BE(&reply, 20, unlinkStatus)
                    session.writeLock.withLock {
                        _ = Self.writeAll(fd: fd, data: reply)
                    }
                } else {
                    break
                }
            }
        }
    }

    private func executeURB(
        session: ActiveUSBSession,
        fd: Int32,
        seqnum: UInt32,
        ep: UInt8,
        isIn: Int32,
        xferLen: Int,
        setup: Data,
        outPayload: Data
    ) {
        defer {
            session.inflightLock.withLock {
                _ = session.inflight.removeValue(forKey: seqnum)
            }
        }
        guard let handle = session.inflightLock.withLock({ session.closed ? nil : session.cHandle }) else {
            return
        }

        var actualLen: UInt32 = 0
        var linuxErr: Int32 = 0
        var ioBuf = [UInt8](repeating: 0, count: max(1, xferLen))
        if isIn == 0 && !outPayload.isEmpty {
            outPayload.copyBytes(to: &ioBuf, count: min(outPayload.count, ioBuf.count))
        }

        let rc: Int32
        if ep == 0 {
            let setupArr = Array(setup)
            rc = setupArr.withUnsafeBufferPointer { sPtr in
                ioBuf.withUnsafeMutableBufferPointer { bPtr in
                    mlt_usb_control(handle, sPtr.baseAddress, bPtr.baseAddress, UInt32(xferLen), &actualLen, &linuxErr)
                }
            }
        } else {
            rc = ioBuf.withUnsafeMutableBufferPointer { bPtr in
                mlt_usb_transfer(handle, ep, isIn, bPtr.baseAddress, UInt32(xferLen), &actualLen, &linuxErr)
            }
        }

        let status: Int32 = (rc == 0) ? 0 : (linuxErr != 0 ? linuxErr : -71)
        let sendLen = (status == 0 && isIn != 0) ? min(Int(actualLen), xferLen) : 0

        var reply = Data(count: 48 + sendLen)
        Self.putU32BE(&reply, 0, 0x0000_0003) // USBIP_RET_SUBMIT
        Self.putU32BE(&reply, 4, seqnum)
        Self.putI32BE(&reply, 20, status)
        Self.putI32BE(&reply, 24, Int32(actualLen))
        if sendLen > 0 {
            reply.replaceSubrange(48..<(48 + sendLen), with: ioBuf[0..<sendLen])
        }

        session.writeLock.withLock {
            _ = Self.writeAll(fd: fd, data: reply)
        }
    }

    // MARK: - Binary Helpers

    private static func readU32BE(_ data: Data, _ off: Int) -> UInt32 {
        (UInt32(data[off]) << 24)
            | (UInt32(data[off + 1]) << 16)
            | (UInt32(data[off + 2]) << 8)
            | UInt32(data[off + 3])
    }

    private static func readI32BE(_ data: Data, _ off: Int) -> Int32 {
        Int32(bitPattern: readU32BE(data, off))
    }

    private static func putU32BE(_ data: inout Data, _ off: Int, _ val: UInt32) {
        data[off] = UInt8((val >> 24) & 0xFF)
        data[off + 1] = UInt8((val >> 16) & 0xFF)
        data[off + 2] = UInt8((val >> 8) & 0xFF)
        data[off + 3] = UInt8(val & 0xFF)
    }

    private static func putI32BE(_ data: inout Data, _ off: Int, _ val: Int32) {
        putU32BE(&data, off, UInt32(bitPattern: val))
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!.advanced(by: off), count - off)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            off += n
        }
        return Data(buf)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        var off = 0
        let total = data.count
        while off < total {
            let w = data.withUnsafeBytes { raw -> Int in
                Darwin.write(fd, raw.baseAddress!.advanced(by: off), total - off)
            }
            if w < 0 {
                if errno == EINTR { continue }
                return false
            }
            if w == 0 { return false }
            off += w
        }
        return true
    }
}
