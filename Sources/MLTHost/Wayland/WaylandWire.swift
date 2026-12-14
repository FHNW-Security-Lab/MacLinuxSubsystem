import Foundation

/// Tunnel frame types shared with guest/cmd/mlt-guestd/wayland_bridge.go on VSOCK port 5002.
public enum WLTunnelFrame: UInt8 {
    case wire = 1
    case shmPoolCreate = 2
    case shmPoolResize = 3
    case shmPoolDestroy = 4
    case shmDataUpdate = 5
    case clipboardPush = 6
    case clipboardSelection = 7
    case keymap = 8
    case clipboardRequest = 9
}

/// Little-endian Wayland wire protocol decoder.
public struct WLReader {
    public let data: Data
    public private(set) var offset: Int

    public init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    public var remaining: Int { data.count - offset }

    public mutating func readUInt32() -> UInt32? {
        guard offset + 4 <= data.count else { return nil }
        let val = data.subdata(in: offset..<(offset + 4)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self)
        }
        offset += 4
        return UInt32(littleEndian: val)
    }

    public mutating func readInt32() -> Int32? {
        guard let u = readUInt32() else { return nil }
        return Int32(bitPattern: u)
    }

    public mutating func readFixed() -> Double? {
        guard let raw = readInt32() else { return nil }
        return Double(raw) / 256.0
    }

    public mutating func readString() -> String? {
        guard let len = readUInt32() else { return nil }
        if len == 0 { return "" }
        let byteLen = Int(len)
        let padded = (byteLen + 3) & ~3
        guard offset + padded <= data.count else { return nil }
        let slice = data.subdata(in: offset..<(offset + max(0, byteLen - 1)))
        offset += padded
        return String(data: slice, encoding: .utf8) ?? ""
    }

    public mutating func readArray() -> Data? {
        guard let len = readUInt32() else { return nil }
        let byteLen = Int(len)
        let padded = (byteLen + 3) & ~3
        guard offset + padded <= data.count else { return nil }
        let slice = data.subdata(in: offset..<(offset + byteLen))
        offset += padded
        return slice
    }
}

/// Little-endian Wayland wire protocol encoder.
public struct WLMessageBuilder {
    private var body = Data()
    private let objectID: UInt32
    private let opcode: UInt16

    public init(objectID: UInt32, opcode: UInt16) {
        self.objectID = objectID
        self.opcode = opcode
    }

    public mutating func putUInt32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { body.append(contentsOf: $0) }
    }

    public mutating func putInt32(_ v: Int32) {
        putUInt32(UInt32(bitPattern: v))
    }

    public mutating func putFixed(_ v: Double) {
        let scaled = Int32(max(Double(Int32.min), min(Double(Int32.max), (v * 256.0).rounded())))
        putInt32(scaled)
    }

    public mutating func putString(_ s: String) {
        var bytes = Array(s.utf8)
        bytes.append(0)
        putUInt32(UInt32(bytes.count))
        body.append(contentsOf: bytes)
        let rem = bytes.count % 4
        if rem != 0 {
            body.append(contentsOf: [UInt8](repeating: 0, count: 4 - rem))
        }
    }

    public mutating func putArray(_ bytes: Data) {
        putUInt32(UInt32(bytes.count))
        body.append(bytes)
        let rem = bytes.count % 4
        if rem != 0 {
            body.append(contentsOf: [UInt8](repeating: 0, count: 4 - rem))
        }
    }

    public mutating func putUInt32Array(_ values: [UInt32]) {
        var arr = Data(capacity: values.count * 4)
        for v in values {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { arr.append(contentsOf: $0) }
        }
        putArray(arr)
    }

    public func build() -> Data {
        let totalSize = 8 + body.count
        var out = Data(capacity: totalSize)
        var oidLE = objectID.littleEndian
        var sizeOpLE = ((UInt32(totalSize) << 16) | UInt32(opcode)).littleEndian
        withUnsafeBytes(of: &oidLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &sizeOpLE) { out.append(contentsOf: $0) }
        out.append(body)
        return out
    }
}
