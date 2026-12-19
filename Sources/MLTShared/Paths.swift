import Foundation

public enum MLTPaths {
    public static var homeDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
    }

    public static var appSupportDir: URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("MacLinuxSubsystem", isDirectory: true)
    }

    public static var configFile: URL {
        appSupportDir.appendingPathComponent("config.json")
    }

    public static var controlSocket: URL {
        // Keep path short (< 104 bytes for sockaddr_un.sun_path on macOS!)
        let tmp = URL(fileURLWithPath: "/tmp", isDirectory: true)
        return tmp.appendingPathComponent("mlt-\(getuid()).sock")
    }

    public static var ptySocket: URL {
        let tmp = URL(fileURLWithPath: "/tmp", isDirectory: true)
        return tmp.appendingPathComponent("mlt-\(getuid())-pty.sock")
    }

    public static var vmDir: URL {
        appSupportDir.appendingPathComponent("vm", isDirectory: true)
    }

    public static var imagesDir: URL {
        appSupportDir.appendingPathComponent("images", isDirectory: true)
    }

    public static var runtimeDir: URL {
        appSupportDir.appendingPathComponent("runtime", isDirectory: true)
    }

    public static var zshSyncDir: URL {
        runtimeDir.appendingPathComponent("zsh-sync", isDirectory: true)
    }

    public static var stagingDir: URL {
        appSupportDir.appendingPathComponent("staging", isDirectory: true)
    }

    public static var logsDir: URL {
        appSupportDir.appendingPathComponent("logs", isDirectory: true)
    }

    public static var vmDisk: URL {
        vmDir.appendingPathComponent("disk.img")
    }

    public static var vmKernel: URL {
        vmDir.appendingPathComponent("vmlinux")
    }

    public static var vmInitrd: URL {
        vmDir.appendingPathComponent("initrd.img")
    }

    public static var vmSavedState: URL {
        vmDir.appendingPathComponent("state.vzvmsave")
    }

    public static var vmMachineID: URL {
        vmDir.appendingPathComponent("machine-id.bin")
    }

    public static var vmProvisionMarker: URL {
        vmDir.appendingPathComponent("provisioned.json")
    }

    public static var hostLogFile: URL {
        logsDir.appendingPathComponent("host.log")
    }

    public static var consoleLogFile: URL {
        logsDir.appendingPathComponent("vm-console.log")
    }

    public static var applicationsDir: URL {
        let sysApps = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if FileManager.default.isWritableFile(atPath: sysApps.path) {
            return sysApps
        }
        return homeDirectory.appendingPathComponent("Applications", isDirectory: true)
    }

    public static var linuxAppsDir: URL {
        applicationsDir.appendingPathComponent("Linux Apps", isDirectory: true)
    }

    public static var installedHostApp: URL {
        applicationsDir.appendingPathComponent("MacLinuxSubsystem.app", isDirectory: true)
    }

    public static var arm64TerminalApp: URL {
        applicationsDir.appendingPathComponent("LTerm(Arm).app", isDirectory: true)
    }

    public static var x86TerminalApp: URL {
        applicationsDir.appendingPathComponent("LTerm(x86_64).app", isDirectory: true)
    }

    public static var legacyTerminalApps: [URL] {
        [
            applicationsDir.appendingPathComponent("Linux arm64 Terminal.app", isDirectory: true),
            applicationsDir.appendingPathComponent("Linux x86_64 Terminal.app", isDirectory: true)
        ]
    }

    public static var itermDynamicProfilesDir: URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Application Support", isDirectory: true)
            .appendingPathComponent("iTerm2", isDirectory: true)
            .appendingPathComponent("DynamicProfiles", isDirectory: true)
    }

    public static var itermProfileFile: URL {
        itermDynamicProfilesDir.appendingPathComponent("MacLinuxSubsystem.json")
    }

    public static func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [appSupportDir, vmDir, imagesDir, runtimeDir, stagingDir, logsDir, linuxAppsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
