import Foundation
import Darwin

public enum MLTFramingError: Error, LocalizedError {
    case eof
    case shortWrite
    case frameTooLarge(UInt32)
    case posix(Int32, String)

    public var errorDescription: String? {
        switch self {
        case .eof: return "Unexpected EOF on stream"
        case .shortWrite: return "Short write on stream"
        case .frameTooLarge(let n): return "Frame too large: \(n) bytes"
        case .posix(let code, let op): return "\(op) failed: \(String(cString: strerror(code))) (\(code))"
        }
    }
}

/// Low-level reliable POSIX FD I/O for length-prefixed frames: [Type: 1B][Length: 4B BE][Payload]
/// and JSON line/length frames: [Length: 4B BE][UTF-8 JSON]
public enum MLTFraming {
    public static let maxFrameSize: UInt32 = 64 * 1024 * 1024 // 64 MB (for large Retina SHM frames)

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        if count == 0 { return Data() }
        var data = Data(count: count)
        var offset = 0
        try data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    throw MLTFramingError.eof
                } else {
                    if errno == EINTR { continue }
                    throw MLTFramingError.posix(errno, "read")
                }
            }
        }
        return data
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        if data.isEmpty { return }
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            let total = data.count
            while offset < total {
                let n = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 {
                    if errno == EINTR { continue }
                    throw MLTFramingError.posix(errno, "write")
                } else {
                    throw MLTFramingError.shortWrite
                }
            }
        }
    }

    public static func writeTypedFrame(fd: Int32, type: UInt8, payload: Data) throws {
        var header = Data(capacity: 5 + payload.count)
        header.append(type)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { header.append(contentsOf: $0) }
        header.append(payload)
        try writeAll(fd: fd, data: header)
    }

    public static func readTypedFrame(fd: Int32) throws -> (UInt8, Data) {
        let header = try readExact(fd: fd, count: 5)
        let type = header[0]
        let lenBE = header.subdata(in: 1..<5).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let len = UInt32(bigEndian: lenBE)
        if len > maxFrameSize {
            throw MLTFramingError.frameTooLarge(len)
        }
        let payload = try readExact(fd: fd, count: Int(len))
        return (type, payload)
    }

    public static func writeJSON<T: Encodable>(fd: Int32, value: T) throws {
        let payload = try JSONEncoder().encode(value)
        var packet = Data(capacity: 4 + payload.count)
        var lenBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lenBE) { packet.append(contentsOf: $0) }
        packet.append(payload)
        try writeAll(fd: fd, data: packet)
    }

    public static func readJSON<T: Decodable>(fd: Int32, as type: T.Type) throws -> T {
        let header = try readExact(fd: fd, count: 4)
        let lenBE = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let len = UInt32(bigEndian: lenBE)
        if len > maxFrameSize {
            throw MLTFramingError.frameTooLarge(len)
        }
        let payload = try readExact(fd: fd, count: Int(len))
        return try JSONDecoder().decode(T.self, from: payload)
    }

    /// Connect to a local Unix domain socket.
    public static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 {
            throw MLTFramingError.posix(errno, "socket")
        }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            Darwin.close(fd)
            throw MLTFramingError.posix(ENAMETOOLONG, "connectUnixSocket")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            for (i, b) in utf8.enumerated() {
                ptr[i] = b
            }
            ptr[utf8.count] = 0
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res != 0 {
            let err = errno
            Darwin.close(fd)
            throw MLTFramingError.posix(err, "connect(\(path))")
        }
        return fd
    }

    /// Create and listen on a local Unix domain socket (chmod 0600 for current user only).
    public static func listenUnixSocket(path: String) throws -> Int32 {
        unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 {
            throw MLTFramingError.posix(errno, "socket")
        }
        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            Darwin.close(fd)
            throw MLTFramingError.posix(ENAMETOOLONG, "listenUnixSocket")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { ptr in
            for (i, b) in utf8.enumerated() {
                ptr[i] = b
            }
            ptr[utf8.count] = 0
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if bindRes != 0 {
            let err = errno
            Darwin.close(fd)
            throw MLTFramingError.posix(err, "bind(\(path))")
        }
        chmod(path, 0o600)
        if Darwin.listen(fd, 64) != 0 {
            let err = errno
            Darwin.close(fd)
            throw MLTFramingError.posix(err, "listen(\(path))")
        }
        return fd
    }
}
