import Foundation

/// Manages a user-level macOS LaunchAgent (`~/Library/LaunchAgents/dev.maclinuxsubsystem.host.plist`)
/// so MacLinuxSubsystem can start silently in the menu bar (`--background`) on macOS login/boot
/// with zero VM auto-start (0% CPU, 0 MB RAM until a terminal or Linux app is opened).
public enum LaunchAtLoginManager {
    public static let label = "dev.maclinuxsubsystem.host"

    public static var launchAgentsDir: URL {
        MLTPaths.homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
    }

    public static var plistURL: URL {
        launchAgentsDir.appendingPathComponent("\(label).plist")
    }

    public static func isEnabled() -> Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    public static func resolvedHostExecutablePath() -> String {
        let installed = MLTPaths.installedHostApp
            .appendingPathComponent("Contents/MacOS/MacLinuxSubsystem").path
        if FileManager.default.isExecutableFile(atPath: installed) {
            return installed
        }
        let sysInstalled = "/Applications/MacLinuxSubsystem.app/Contents/MacOS/MacLinuxSubsystem"
        if FileManager.default.isExecutableFile(atPath: sysInstalled) {
            return sysInstalled
        }
        if let bundleExec = Bundle.main.executablePath,
           bundleExec.hasSuffix("/MacLinuxSubsystem") {
            return bundleExec
        }
        return sysInstalled
    }

    @discardableResult
    public static func setEnabled(_ enabled: Bool) throws -> Bool {
        let fm = FileManager.default
        if enabled {
            try fm.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)
            let execPath = resolvedHostExecutablePath()
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": [execPath, "--background"],
                "RunAtLoad": true,
                "KeepAlive": false,
                "ProcessType": "Interactive",
                "LimitLoadToSessionType": "Aqua"
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            MLTLogger.shared.log("Enabled Launch at macOS Login: \(plistURL.path)")
            return true
        } else {
            if fm.fileExists(atPath: plistURL.path) {
                try fm.removeItem(at: plistURL)
                MLTLogger.shared.log("Disabled Launch at macOS Login (removed \(plistURL.path))")
            }
            return false
        }
    }
}
