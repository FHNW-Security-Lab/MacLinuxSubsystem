import Foundation

public final class MLTLogger: @unchecked Sendable {
    public static let shared = MLTLogger()
    private let queue = DispatchQueue(label: "dev.maclinuxterminal.logger")
    private var fileHandle: FileHandle?
    private let formatter: ISO8601DateFormatter

    private init() {
        formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try? MLTPaths.ensureDirectories()
        let logURL = MLTPaths.hostLogFile
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        fileHandle = try? FileHandle(forWritingTo: logURL)
        fileHandle?.seekToEndOfFile()
    }

    public func log(_ message: String, level: String = "INFO", alsoPrintStderr: Bool = false) {
        let ts = formatter.string(from: Date())
        let line = "[\(ts)] [\(level)] \(message)\n"
        queue.async {
            if let data = line.data(using: .utf8) {
                self.fileHandle?.write(data)
                if alsoPrintStderr {
                    FileHandle.standardError.write(data)
                }
            }
        }
    }
}
