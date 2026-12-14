import Foundation

public enum ITermIntegration {
    public static let arm64ProfileGUID = "dev.maclinuxterminal.profile.arm64"
    public static let x86ProfileGUID = "dev.maclinuxterminal.profile.x86_64"

    public static func resolvedMLTPath() -> String {
        let candidates = [
            "/Applications/MacLinuxSubsystem.app/Contents/MacOS/mls",
            MLTPaths.installedHostApp.appendingPathComponent("Contents/MacOS/mls").path,
            MLTPaths.homeDirectory.appendingPathComponent(".local/bin/mls").path,
            MLTPaths.homeDirectory.appendingPathComponent(".local/bin/mlt").path,
            "/usr/local/bin/mls"
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return candidates[0]
    }

    public static func isITermInstalled() -> Bool {
        FileManager.default.fileExists(atPath: "/Applications/iTerm.app") ||
        FileManager.default.fileExists(atPath: MLTPaths.homeDirectory.appendingPathComponent("Applications/iTerm.app").path)
    }

    /// Writes Dynamic Profiles (`Linux arm64 Terminal` and `Linux x86_64 Terminal`) so iTerm2 discovers them automatically.
    @discardableResult
    public static func installDynamicProfiles(mltPath: String? = nil, openTabInSameFolder: Bool? = nil) throws -> URL {
        let bin = mltPath ?? resolvedMLTPath()
        let sameDir = openTabInSameFolder ?? MLTConfig.load().itermOpenTabInSameFolder
        let sameDirFlag = sameDir ? " --same-dir" : ""
        try FileManager.default.createDirectory(at: MLTPaths.itermDynamicProfilesDir, withIntermediateDirectories: true)

        // Remove legacy MacLinuxTerminal.json dynamic profile if present so iTerm2 has no duplicates
        let legacy = MLTPaths.itermDynamicProfilesDir.appendingPathComponent("MacLinuxTerminal.json")
        try? FileManager.default.removeItem(at: legacy)

        // Profile-scoped Keyboard Map ONLY for our Linux profiles (never touches macOS default iTerm2 profile!):
        // Remap Cmd+T (0x74 + Command 0x100000) to emit our private sentinel `\e[999~`, which `mls shell`
        // intercepts to open a new Linux tab in the current window (at the same directory when enabled).
        let linuxKeyMap: [String: Any] = [
            "0x74-0x100000-0x11": [
                "Action": 12,
                "Keycode": 116,
                "Modifiers": 1048576,
                "Text": "\\e[999~",
                "Version": 1
            ],
            "0x74-0x100000": [
                "Action": 12,
                "Text": "\\e[999~",
                "Version": 1
            ]
        ]

        let payload: [String: Any] = [
            "Profiles": [
                [
                    "Name": "Linux arm64 Terminal",
                    "Guid": arm64ProfileGUID,
                    "Custom Command": "Yes",
                    "Command": "\"\(bin)\" shell --arch arm64\(sameDirFlag)",
                    "Tags": ["Linux", "ARM64", "MacLinuxSubsystem"],
                    "Badge Text": "Linux arm64",
                    "Title Components": 2,
                    "Keyboard Map": linuxKeyMap,
                    "Unlimited Scrollback": false,
                    "Scrollback Lines": 10000
                ],
                [
                    "Name": "Linux x86_64 Terminal",
                    "Guid": x86ProfileGUID,
                    "Custom Command": "Yes",
                    "Command": "\"\(bin)\" shell --arch x86_64\(sameDirFlag)",
                    "Tags": ["Linux", "x86_64", "MacLinuxSubsystem"],
                    "Badge Text": "Linux x86_64",
                    "Title Components": 2,
                    "Keyboard Map": linuxKeyMap,
                    "Unlimited Scrollback": false,
                    "Scrollback Lines": 10000
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: MLTPaths.itermProfileFile, options: .atomic)
        return MLTPaths.itermProfileFile
    }

    /// Applies the "Open new iTerm2 tab in same folder" setting to BOTH Linux Dynamic Profiles
    /// AND iTerm2's native macOS Default profile (without changing which profile is default).
    @discardableResult
    public static func applySameFolderTabSetting(_ enabled: Bool) -> Bool {
        guard isITermInstalled() else { return false }
        _ = try? installDynamicProfiles(openTabInSameFolder: enabled)
        return configureMacOSDefaultProfileSameFolder(enabled)
    }

    /// Reads iTerm2 preferences from cfprefsd (`defaults export`) with fallback to the plist file on disk.
    private static func loadITermPreferences() -> [String: Any]? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        proc.arguments = ["export", "com.googlecode.iterm2", "-"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        if (try? proc.run()) != nil {
            let data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus == 0, !data.isEmpty,
               let root = (try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: nil)) as? [String: Any] {
                return root
            }
        }

        let plistURL = MLTPaths.homeDirectory
            .appendingPathComponent("Library/Preferences/com.googlecode.iterm2.plist")
        guard FileManager.default.fileExists(atPath: plistURL.path),
              let data = try? Data(contentsOf: plistURL),
              let root = (try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: nil)) as? [String: Any] else {
            return nil
        }
        return root
    }

    /// Returns whether iTerm2's native macOS Default profile is currently configured to reuse the previous directory for new tabs.
    public static func isMacOSDefaultProfileSameFolderEnabled() -> Bool? {
        guard let root = loadITermPreferences(),
              let bookmarks = root["New Bookmarks"] as? [[String: Any]] else {
            return nil
        }
        let defaultGUID = root["Default Bookmark Guid"] as? String
        for i in 0..<bookmarks.count {
            let guid = bookmarks[i]["Guid"] as? String
            let isDynamic = bookmarks[i]["Dynamic Profile Filename"] != nil
            if (defaultGUID != nil && guid == defaultGUID) || (defaultGUID == nil && i == 0 && !isDynamic) {
                let customDir = bookmarks[i]["Custom Directory"] as? String ?? "No"
                if customDir == "Recycle" { return true }
                if customDir == "Advanced" {
                    let tabOpt = bookmarks[i]["AWDS Tab Option"] as? String ?? "No"
                    return tabOpt == "Recycle"
                }
                return false
            }
        }
        return nil
    }

    /// Updates iTerm2's native macOS Default profile in `com.googlecode.iterm2.plist` so new tabs
    /// and split panes reuse the previous session's directory when `enabled == true`, while keeping
    /// new windows in `$HOME` and preventing startup window restoration from reopening Linux tabs.
    @discardableResult
    public static func configureMacOSDefaultProfileSameFolder(_ enabled: Bool) -> Bool {
        guard var root = loadITermPreferences(),
              var bookmarks = root["New Bookmarks"] as? [[String: Any]] else {
            return false
        }

        let defaultGUID = root["Default Bookmark Guid"] as? String
        var modified = false
        for i in 0..<bookmarks.count {
            let guid = bookmarks[i]["Guid"] as? String
            let isDynamic = bookmarks[i]["Dynamic Profile Filename"] != nil
            if (defaultGUID != nil && guid == defaultGUID) || (defaultGUID == nil && i == 0 && !isDynamic) {
                if enabled {
                    bookmarks[i]["Custom Directory"] = "Advanced"
                    bookmarks[i]["AWDS Window Option"] = "No"
                    bookmarks[i]["AWDS Tab Option"] = "Recycle"
                    bookmarks[i]["AWDS Pane Option"] = "Recycle"
                } else {
                    bookmarks[i]["Custom Directory"] = "No"
                    bookmarks[i]["AWDS Tab Option"] = "No"
                    bookmarks[i]["AWDS Pane Option"] = "No"
                }
                modified = true
                break
            }
        }
        guard modified else { return false }

        root["New Bookmarks"] = bookmarks
        // Keep iTerm2 starting into native macOS Default profile instead of restoring a leftover Linux window
        root["NSQuitAlwaysKeepsWindows"] = false

        guard let outData = try? PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0) else {
            return false
        }
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("mls-iterm2-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        do {
            try outData.write(to: tmpURL, options: .atomic)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            proc.arguments = ["import", "com.googlecode.iterm2", tmpURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Opens (or brings to front) a Linux shell in iTerm2 using the installed Dynamic Profile,
    /// or falls back to macOS Terminal.app.
    /// When `reuseExisting` is true (e.g. clicking `Linux arm64 Terminal.app`), an existing background/minimized
    /// Linux terminal window for that arch is raised to front instead of getting lost behind other apps.
    public static func openTerminal(arch: MLTArch, reuseExisting: Bool = false) {
        let bin = resolvedMLTPath()
        let profileName = arch == .arm64 ? "Linux arm64 Terminal" : "Linux x86_64 Terminal"
        let script: String
        if isITermInstalled() {
            _ = try? installDynamicProfiles(mltPath: bin)
            if reuseExisting {
                script = """
                tell application "iTerm"
                    activate
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                if profile name of s is "\(profileName)" then
                                    set miniaturized of w to false
                                    select t
                                    select w
                                    return
                                end if
                            end repeat
                        end repeat
                    end repeat
                    create window with profile "\(profileName)"
                end tell
                """
            } else {
                script = """
                tell application "iTerm"
                    activate
                    create window with profile "\(profileName)"
                end tell
                """
            }
        } else {
            script = """
            tell application "Terminal"
                activate
                do script "\\"\(bin)\\" shell --arch \(arch.rawValue)"
            end tell
            """
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    /// Opens a new tab in the current iTerm2 window with the same Linux arch (and same directory when enabled).
    public static func openNewTabInCurrentWindow(arch: MLTArch, cwd: String?) {
        let bin = resolvedMLTPath()
        let profileName = arch == .arm64 ? "Linux arm64 Terminal" : "Linux x86_64 Terminal"
        let reuseDir = MLTConfig.load().itermOpenTabInSameFolder

        // iTerm2's AppleScript `command` parameter splits arguments with double quotes (not single quotes!)
        let cmdArg: String
        if reuseDir, let cwd, !cwd.isEmpty {
            let escapedCwd = cwd
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            cmdArg = " command \"\\\"\(bin)\\\" shell --arch \(arch.rawValue) --cwd \\\"\(escapedCwd)\\\"\""
        } else if reuseDir {
            cmdArg = " command \"\\\"\(bin)\\\" shell --arch \(arch.rawValue) --same-dir\""
        } else {
            cmdArg = " command \"\\\"\(bin)\\\" shell --arch \(arch.rawValue)\""
        }

        let script = """
        tell application "iTerm"
            if (count of windows) > 0 then
                tell current window
                    create tab with profile "\(profileName)"\(cmdArg)
                end tell
            else
                create window with profile "\(profileName)"\(cmdArg)
            end if
        end tell
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }
}
