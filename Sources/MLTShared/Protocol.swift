import Foundation

public enum MLTVSOCKPort {
    public static let control: UInt32 = 5000
    public static let pty: UInt32 = 5001
    public static let wayland: UInt32 = 5002
}

public enum MLTVMState: String, Codable, Sendable {
    case notProvisioned = "not_provisioned"
    case provisioning = "provisioning"
    case stopped = "stopped"
    case starting = "starting"
    case running = "running"
    case pausing = "pausing"
    case paused = "paused"
    case suspending = "suspending"
    case stopping = "stopping"
    case error = "error"
}

public struct MLTDesktopApp: Codable, Equatable, Hashable, Sendable {
    public var id: String          // e.g. "org.gnome.Calculator.desktop"
    public var arch: MLTArch
    public var name: String
    public var comment: String?
    public var exec: String        // sanitized Exec line
    public var iconName: String?
    public var iconExt: String?    // "png" or "svg"
    public var iconBase64: String? // base64 bytes of icon file
    public var categories: [String]?

    public init(
        id: String,
        arch: MLTArch,
        name: String,
        comment: String? = nil,
        exec: String,
        iconName: String? = nil,
        iconExt: String? = nil,
        iconBase64: String? = nil,
        categories: [String]? = nil
    ) {
        self.id = id
        self.arch = arch
        self.name = name
        self.comment = comment
        self.exec = exec
        self.iconName = iconName
        self.iconExt = iconExt
        self.iconBase64 = iconBase64
        self.categories = categories
    }
}

public struct MLTStatusSnapshot: Codable, Sendable {
    public var vmState: MLTVMState
    public var distro: MLTDistro
    public var powerMode: MLTPowerMode
    public var onBattery: Bool
    public var lowPowerMode: Bool
    public var activePTYSessions: Int
    public var activeGUIWindows: Int
    public var keepAwakeCount: Int
    public var rosettaActive: Bool
    public var x86BackendActive: String
    public var guestReady: Bool
    public var idleSeconds: Int
    public var idlePauseTimeoutSeconds: Int
    public var idleStopTimeoutSeconds: Int?
    public var syncedAppsCount: Int
    public var linkedAppsCount: Int
    public var hostPID: Int32
    public var lastError: String?

    public init(
        vmState: MLTVMState,
        distro: MLTDistro,
        powerMode: MLTPowerMode,
        onBattery: Bool,
        lowPowerMode: Bool,
        activePTYSessions: Int,
        activeGUIWindows: Int,
        keepAwakeCount: Int,
        rosettaActive: Bool,
        x86BackendActive: String,
        guestReady: Bool,
        idleSeconds: Int,
        idlePauseTimeoutSeconds: Int,
        idleStopTimeoutSeconds: Int?,
        syncedAppsCount: Int,
        linkedAppsCount: Int,
        hostPID: Int32,
        lastError: String? = nil
    ) {
        self.vmState = vmState
        self.distro = distro
        self.powerMode = powerMode
        self.onBattery = onBattery
        self.lowPowerMode = lowPowerMode
        self.activePTYSessions = activePTYSessions
        self.activeGUIWindows = activeGUIWindows
        self.keepAwakeCount = keepAwakeCount
        self.rosettaActive = rosettaActive
        self.x86BackendActive = x86BackendActive
        self.guestReady = guestReady
        self.idleSeconds = idleSeconds
        self.idlePauseTimeoutSeconds = idlePauseTimeoutSeconds
        self.idleStopTimeoutSeconds = idleStopTimeoutSeconds
        self.syncedAppsCount = syncedAppsCount
        self.linkedAppsCount = linkedAppsCount
        self.hostPID = hostPID
        self.lastError = lastError
    }
}

// MARK: - CLI <-> Host Control IPC

public struct MLTControlRequest: Codable, Sendable {
    public var action: String
    public var powerMode: Int?
    public var arch: MLTArch?
    public var desktopID: String?
    public var command: [String]?
    public var cwd: String?
    public var distro: MLTDistro?
    public var configKey: String?
    public var configValue: String?

    public init(
        action: String,
        powerMode: Int? = nil,
        arch: MLTArch? = nil,
        desktopID: String? = nil,
        command: [String]? = nil,
        cwd: String? = nil,
        distro: MLTDistro? = nil,
        configKey: String? = nil,
        configValue: String? = nil
    ) {
        self.action = action
        self.powerMode = powerMode
        self.arch = arch
        self.desktopID = desktopID
        self.command = command
        self.cwd = cwd
        self.distro = distro
        self.configKey = configKey
        self.configValue = configValue
    }
}

public struct MLTControlResponse: Codable, Sendable {
    public var ok: Bool
    public var message: String?
    public var status: MLTStatusSnapshot?
    public var apps: [MLTDesktopApp]?
    public var linkedApps: [String]?
    public var config: MLTConfig?

    public init(
        ok: Bool,
        message: String? = nil,
        status: MLTStatusSnapshot? = nil,
        apps: [MLTDesktopApp]? = nil,
        linkedApps: [String]? = nil,
        config: MLTConfig? = nil
    ) {
        self.ok = ok
        self.message = message
        self.status = status
        self.apps = apps
        self.linkedApps = linkedApps
        self.config = config
    }
}

// MARK: - PTY / Exec Protocol (Shared between CLI <-> Host <-> Guest VSOCK Port 5001)

public struct MLTPTYStartRequest: Codable, Sendable {
    public var arch: MLTArch
    public var command: [String]  // empty => login shell
    public var cwd: String?
    public var env: [String: String]
    public var cols: UInt16
    public var rows: UInt16
    public var isTTY: Bool
    public var term: String
    public var asRoot: Bool
    public var sameDir: Bool

    public init(
        arch: MLTArch,
        command: [String] = [],
        cwd: String? = nil,
        env: [String: String] = [:],
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        isTTY: Bool = true,
        term: String = "xterm-256color",
        asRoot: Bool = false,
        sameDir: Bool = false
    ) {
        self.arch = arch
        self.command = command
        self.cwd = cwd
        self.env = env
        self.cols = cols
        self.rows = rows
        self.isTTY = isTTY
        self.term = term
        self.asRoot = asRoot
        self.sameDir = sameDir
    }
}

/// Binary frame types on PTY stream (Port 5001) and CLI PTY Unix socket.
public enum MLTPTYFrameType: UInt8 {
    case start = 1      // JSON MLTPTYStartRequest (client -> guest)
    case data = 2       // raw bytes (bidirectional stdin/stdout)
    case resize = 3     // 4 bytes: UInt16 cols (BE) + UInt16 rows (BE)
    case exit = 4       // 4 bytes: Int32 exit code (BE)
    case error = 5      // UTF-8 error message
    case eof = 6        // client stdin EOF (for non-TTY piped commands)
    case signal = 7     // 1 byte signal number
}

// MARK: - Guest Control Messages (Host <-> Guest VSOCK Port 5000)

public struct MLTGuestControlMsg: Codable, Sendable {
    public var type: String
    public var unixTimeSec: Int64?
    public var unixTimeNsec: Int64?
    public var dnsServers: [String]?
    public var arch: MLTArch?
    public var desktopID: String?
    public var command: [String]?
    public var cwd: String?
    public var rosettaActive: Bool?
    public var x86Backend: String?
    public var apps: [MLTDesktopApp]?
    public var ok: Bool?
    public var message: String?

    public init(
        type: String,
        unixTimeSec: Int64? = nil,
        unixTimeNsec: Int64? = nil,
        dnsServers: [String]? = nil,
        arch: MLTArch? = nil,
        desktopID: String? = nil,
        command: [String]? = nil,
        cwd: String? = nil,
        rosettaActive: Bool? = nil,
        x86Backend: String? = nil,
        apps: [MLTDesktopApp]? = nil,
        ok: Bool? = nil,
        message: String? = nil
    ) {
        self.type = type
        self.unixTimeSec = unixTimeSec
        self.unixTimeNsec = unixTimeNsec
        self.dnsServers = dnsServers
        self.arch = arch
        self.desktopID = desktopID
        self.command = command
        self.cwd = cwd
        self.rosettaActive = rosettaActive
        self.x86Backend = x86Backend
        self.apps = apps
        self.ok = ok
        self.message = message
    }
}

// MARK: - Wayland-over-VSOCK Bridge Framing (Port 5002)

/// Binary tunnel framing over VSOCK Port 5002 (one connection per Wayland client).
public enum MLTWaylandTunnelType: UInt8 {
    /// Raw Wayland wire bytes (client <-> compositor)
    case wire = 1
    /// Guest -> Host: poolID (UInt32 LE), size (UInt32 LE)
    case shmPoolCreate = 2
    /// Guest -> Host: poolID (UInt32 LE), newSize (UInt32 LE)
    case shmPoolResize = 3
    /// Guest -> Host: poolID (UInt32 LE)
    case shmPoolDestroy = 4
    /// Guest -> Host: poolID (UInt32 LE), offset (UInt32 LE), raw pixel bytes
    case shmDataUpdate = 5
    /// Host -> Guest: offerID (UInt32 LE), mime string len (UInt32 LE), mime bytes, payload bytes
    case clipboardPush = 6
    /// Guest -> Host: clipboard data read from client pipe
    case clipboardSelection = 7
}
