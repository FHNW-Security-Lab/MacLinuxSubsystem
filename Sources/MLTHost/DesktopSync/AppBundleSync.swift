import Foundation
import AppKit
import ImageIO
import UniformTypeIdentifiers
import MLTShared

/// Generates native macOS `.app` launcher bundles in `~/Applications/Linux Apps/` ONLY for
/// Linux GUI `.desktop` apps explicitly allowlisted by the user (`config.linkedApps`, empty by default).
public final class AppBundleSync: @unchecked Sendable {
    private let lock = NSLock()
    private var discoveredApps: [MLTDesktopApp] = []
    private var linkedKeys: Set<String> = []

    public init(initialLinkedKeys: Set<String> = []) {
        self.linkedKeys = initialLinkedKeys
    }

    public func currentApps() -> [MLTDesktopApp] {
        lock.withLock { discoveredApps }
    }

    public func currentLinkedKeys() -> Set<String> {
        lock.withLock { linkedKeys }
    }

    public func sync(apps: [MLTDesktopApp], linkedKeys: Set<String>) {
        lock.withLock {
            self.discoveredApps = apps
            self.linkedKeys = linkedKeys
        }
        DispatchQueue.global(qos: .utility).async {
            self.writeBundles(apps: apps, linkedKeys: linkedKeys)
        }
    }

    public func applyLinkedKeys(_ linkedKeys: Set<String>) {
        let apps = lock.withLock { () -> [MLTDesktopApp] in
            self.linkedKeys = linkedKeys
            return self.discoveredApps
        }
        DispatchQueue.global(qos: .utility).async {
            self.writeBundles(apps: apps, linkedKeys: linkedKeys)
        }
    }

    public func syncTerminalLauncherApps(arm64Enabled: Bool, x86Enabled: Bool) {
        DispatchQueue.global(qos: .utility).async {
            self.writeTerminalLauncherApps(arm64Enabled: arm64Enabled, x86Enabled: x86Enabled)
        }
    }

    private func writeTerminalLauncherApps(arm64Enabled: Bool, x86Enabled: Bool) {
        let mltBin = ITermIntegration.resolvedMLTPath()
        let fm = FileManager.default

        // Clean up legacy managed launcher bundles from earlier naming (`Linux arm64/x86_64 Terminal.app`)
        for legacyURL in MLTPaths.legacyTerminalApps {
            let marker = legacyURL.appendingPathComponent("Contents/Resources/mlt-managed.json")
            if fm.fileExists(atPath: marker.path) {
                try? fm.removeItem(at: legacyURL)
                MLTLogger.shared.log("Removed legacy launcher \(legacyURL.lastPathComponent)")
            }
        }

        let entries: [(URL, String, MLTArch, Bool)] = [
            (MLTPaths.arm64TerminalApp, "LTerm(Arm)", .arm64, arm64Enabled),
            (MLTPaths.x86TerminalApp, "LTerm(x86_64)", .x86_64, x86Enabled)
        ]

        for (bundleURL, displayName, arch, enabled) in entries {
            if enabled {
                do {
                    try createTerminalLauncherBundle(at: bundleURL, displayName: displayName, arch: arch, mltBin: mltBin)
                } catch {
                    MLTLogger.shared.log("Failed to create \(displayName).app: \(error)", level: "WARN")
                }
            } else {
                let marker = bundleURL.appendingPathComponent("Contents/Resources/mlt-managed.json")
                if fm.fileExists(atPath: marker.path) {
                    try? fm.removeItem(at: bundleURL)
                    MLTLogger.shared.log("Removed \(displayName).app")
                }
            }
        }
    }

    private func createTerminalLauncherBundle(at bundleURL: URL, displayName: String, arch: MLTArch, mltBin: String) throws {
        let fm = FileManager.default
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resDir = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)

        let icnsURL = resDir.appendingPathComponent("AppIcon.icns")
        if let icon = renderDefaultLinuxIcon(isX86: arch == .x86_64),
           let dest = CGImageDestinationCreateWithURL(icnsURL as CFURL, UTType.icns.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, icon, nil)
            CGImageDestinationFinalize(dest)
        }

        let plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": "launcher",
            "CFBundleIdentifier": "dev.maclinuxterminal.terminal.\(arch.rawValue)",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSUIElement": true,
            "NSHighResolutionCapable": true
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)

        let metaData = try JSONEncoder().encode(["type": "terminal", "arch": arch.rawValue])
        try metaData.write(to: resDir.appendingPathComponent("mlt-managed.json"), options: .atomic)

        let escapedBin = mltBin.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        exec '\(escapedBin)' open-terminal --arch '\(arch.rawValue)' >/dev/null 2>&1 &
        """
        let launcherURL = macOSDir.appendingPathComponent("launcher")
        try script.write(to: launcherURL, atomically: true, encoding: .utf8)
        chmod(launcherURL.path, 0o755)
    }

    private func writeBundles(apps: [MLTDesktopApp], linkedKeys: Set<String>) {
        let fm = FileManager.default
        let dir = MLTPaths.linuxAppsDir
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            MLTLogger.shared.log("Failed to create \(dir.path): \(error)", level: "ERROR")
            return
        }

        let mltBin = ITermIntegration.resolvedMLTPath()
        var desiredBundleNames = Set<String>()

        for app in apps {
            let key = MLTConfig.appLinkKey(arch: app.arch, id: app.id)
            guard linkedKeys.contains(key) else { continue }

            let safeBase = sanitizeFilename(app.name)
            let displayName: String
            if app.arch == .x86_64 {
                displayName = "\(safeBase) (x86_64)"
            } else {
                displayName = safeBase
            }
            let bundleName = "\(displayName).app"
            desiredBundleNames.insert(bundleName)

            let bundleURL = dir.appendingPathComponent(bundleName, isDirectory: true)
            do {
                try createAppBundle(at: bundleURL, displayName: displayName, app: app, mltBin: mltBin)
            } catch {
                MLTLogger.shared.log("Failed to create app bundle \(bundleName): \(error)", level: "WARN")
            }
        }

        // Prune previously managed `.app` bundles that are not in the user's explicit allowlist
        if let existing = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for item in existing where item.pathExtension == "app" {
                let name = item.lastPathComponent
                guard !desiredBundleNames.contains(name) else { continue }
                let marker = item.appendingPathComponent("Contents/Resources/mlt-managed.json")
                if fm.fileExists(atPath: marker.path) {
                    try? fm.removeItem(at: item)
                    MLTLogger.shared.log("Removed unlinked Linux app launcher: \(name)")
                }
            }
        }
    }

    private func createAppBundle(at bundleURL: URL, displayName: String, app: MLTDesktopApp, mltBin: String) throws {
        let fm = FileManager.default
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDir = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resDir = contents.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)

        // Generate .icns icon from Linux PNG/SVG (or clean fallback Linux icon)
        let icnsURL = resDir.appendingPathComponent("AppIcon.icns")
        let hasIcon = writeICNS(for: app, to: icnsURL)

        let bundleID = "dev.maclinuxterminal.app.\(app.arch.rawValue).\(sanitizeBundleID(app.id))"
        var plist: [String: Any] = [
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": "launcher",
            "CFBundleIdentifier": bundleID,
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSUIElement": true,
            "NSHighResolutionCapable": true
        ]
        if hasIcon {
            plist["CFBundleIconFile"] = "AppIcon"
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)

        // Write managed metadata marker
        let metaData = try JSONEncoder().encode(["id": app.id, "arch": app.arch.rawValue])
        try metaData.write(to: resDir.appendingPathComponent("mlt-managed.json"), options: .atomic)

        // Write launcher executable invoking `mlt launch --arch <arch> --id <id>`
        let escapedBin = mltBin.replacingOccurrences(of: "'", with: "'\\''")
        let escapedID = app.id.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        exec '\(escapedBin)' launch --arch '\(app.arch.rawValue)' --id '\(escapedID)' >/dev/null 2>&1 &
        """
        let launcherURL = macOSDir.appendingPathComponent("launcher")
        try script.write(to: launcherURL, atomically: true, encoding: .utf8)
        chmod(launcherURL.path, 0o755)
    }

    private func writeICNS(for app: MLTDesktopApp, to destURL: URL) -> Bool {
        var cgImage: CGImage?
        if let b64 = app.iconBase64, let raw = Data(base64Encoded: b64) {
            if let nsImg = NSImage(data: raw) {
                var rect = NSRect(x: 0, y: 0, width: 256, height: 256)
                cgImage = nsImg.cgImage(forProposedRect: &rect, context: nil, hints: nil)
            }
        }
        if cgImage == nil {
            cgImage = renderDefaultLinuxIcon(isX86: app.arch == .x86_64)
        }
        guard let img = cgImage else { return false }

        guard let dest = CGImageDestinationCreateWithURL(destURL as CFURL, UTType.icns.identifier as CFString, 1, nil) else {
            return false
        }
        // Resize cleanly to 256x256 ARGB for crisp macOS Finder/Spotlight icon
        if let resized = resizeCGImage(img, size: 256) {
            CGImageDestinationAddImage(dest, resized, nil)
            return CGImageDestinationFinalize(dest)
        }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest)
    }

    private func resizeCGImage(_ img: CGImage, size: Int) -> CGImage? {
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()
    }

    private func renderDefaultLinuxIcon(isX86: Bool) -> CGImage? {
        let size = 256
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        let bgColor = isX86
            ? CGColor(red: 0.17, green: 0.36, blue: 0.62, alpha: 1.0)
            : CGColor(red: 0.16, green: 0.45, blue: 0.33, alpha: 1.0)
        let rect = CGRect(x: 16, y: 16, width: size - 32, height: size - 32)
        let path = CGPath(roundedRect: rect, cornerWidth: 48, cornerHeight: 48, transform: nil)
        ctx.addPath(path)
        ctx.setFillColor(bgColor)
        ctx.fillPath()

        if let sym = NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: nil) {
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            let tinted = sym.withSymbolConfiguration(.init(pointSize: 110, weight: .semibold))
            tinted?.draw(in: NSRect(x: 64, y: 64, width: 128, height: 128))
            NSGraphicsContext.restoreGraphicsState()
        }
        return ctx.makeImage()
    }

    private func sanitizeFilename(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Linux App" : cleaned
    }

    private func sanitizeBundleID(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-"))
        let cleaned = id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        return String(cleaned)
    }
}
