import Foundation

public enum MLTVSOCKPort {
    public static let control: UInt32 = 5000
    public static let pty: UInt32 = 5001
    public static let wayland: UInt32 = 5002
    public static let dns: UInt32 = 5003
    public static let tcpTunnel: UInt32 = 5004
    public static let usbIP: UInt32 = 5005
    public static let portForward: UInt32 = 5006
}

public struct MLTLinuxPortInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UInt16 { port }
    public var port: UInt16
    public var listenAddress: String // "127.0.0.1", "0.0.0.0", "::1", "::"
    public var ipv4: Bool
    public var ipv6: Bool
    public var processName: String
    public var pid: Int
    public var isForwarded: Bool
    public var hostPort: UInt16
    public var hostBindAddress: String
    public var isAutoForwarded: Bool
    public var lastError: String?

    public init(
        port: UInt16,
        listenAddress: String = "127.0.0.1",
        ipv4: Bool = true,
        ipv6: Bool = false,
        processName: String = "",
        pid: Int = 0,
        isForwarded: Bool = false,
        hostPort: UInt16? = nil,
        hostBindAddress: String = "127.0.0.1",
        isAutoForwarded: Bool = false,
        lastError: String? = nil
    ) {
        self.port = port
        self.listenAddress = listenAddress
        self.ipv4 = ipv4
        self.ipv6 = ipv6
        self.processName = processName
        self.pid = pid
        self.isForwarded = isForwarded
        self.hostPort = hostPort ?? port
        self.hostBindAddress = hostBindAddress
        self.isAutoForwarded = isAutoForwarded
        self.lastError = lastError
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        port = try c.decode(UInt16.self, forKey: .port)
        listenAddress = try c.decodeIfPresent(String.self, forKey: .listenAddress) ?? "127.0.0.1"
        ipv4 = try c.decodeIfPresent(Bool.self, forKey: .ipv4) ?? true
        ipv6 = try c.decodeIfPresent(Bool.self, forKey: .ipv6) ?? false
        processName = try c.decodeIfPresent(String.self, forKey: .processName) ?? ""
        pid = try c.decodeIfPresent(Int.self, forKey: .pid) ?? 0
        isForwarded = try c.decodeIfPresent(Bool.self, forKey: .isForwarded) ?? false
        hostPort = try c.decodeIfPresent(UInt16.self, forKey: .hostPort) ?? port
        hostBindAddress = try c.decodeIfPresent(String.self, forKey: .hostBindAddress) ?? "127.0.0.1"
        isAutoForwarded = try c.decodeIfPresent(Bool.self, forKey: .isAutoForwarded) ?? false
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
    }

    public var displayProcess: String {
        let p = processName.trimmingCharacters(in: .whitespacesAndNewlines)
        return p.isEmpty ? "linux-service" : p
    }
}

public struct MLTUSBDeviceInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UInt32 { locationID }
    public var locationID: UInt32
    public var vendorID: UInt16
    public var productID: UInt16
    public var vendorName: String
    public var productName: String
    public var serialNumber: String?
    public var deviceClass: UInt8
    public var speed: Int // USB/IP speed: 1=low, 2=full, 3=high, 5=super, 6=super+
    public var isAttached: Bool
    public var attachedPort: Int?
    public var lastError: String?

    public init(
        locationID: UInt32,
        vendorID: UInt16,
        productID: UInt16,
        vendorName: String,
        productName: String,
        serialNumber: String? = nil,
        deviceClass: UInt8 = 0,
        speed: Int = 3,
        isAttached: Bool = false,
        attachedPort: Int? = nil,
        lastError: String? = nil
    ) {
        self.locationID = locationID
        self.vendorID = vendorID
        self.productID = productID
        self.vendorName = vendorName
        self.productName = productName
        self.serialNumber = serialNumber
        self.deviceClass = deviceClass
        self.speed = speed
        self.isAttached = isAttached
        self.attachedPort = attachedPort
        self.lastError = lastError
    }

    public var vidPidString: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    public var displayName: String {
        let p = productName.trimmingCharacters(in: .whitespacesAndNewlines)
        let v = vendorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !p.isEmpty && !v.isEmpty && !p.lowercased().hasPrefix(v.lowercased()) {
            return "\(v) \(p)"
        }
        if !p.isEmpty { return p }
        if !v.isEmpty { return "\(v) USB Device" }
        return "USB Device \(vidPidString)"
    }

    public var speedLabel: String {
        switch speed {
        case 1: return "USB 1.0 Low"
        case 2: return "USB 1.1 Full"
        case 3: return "USB 2.0 High"
        case 5: return "USB 3.0 Super"
        case 6: return "USB 3.1 Super+"
        default: return "USB"
        }
    }
}

public struct MLTStorageStats: Codable, Equatable, Sendable {
    public var isProvisioned: Bool
    public var diskLogicalBytes: UInt64
    public var diskAllocatedBytes: UInt64
    public var vmDirBytes: UInt64
    public var imagesCacheBytes: UInt64
    public var totalBytes: UInt64

    public init(
        isProvisioned: Bool = false,
        diskLogicalBytes: UInt64 = 0,
        diskAllocatedBytes: UInt64 = 0,
        vmDirBytes: UInt64 = 0,
        imagesCacheBytes: UInt64 = 0,
        totalBytes: UInt64 = 0
    ) {
        self.isProvisioned = isProvisioned
        self.diskLogicalBytes = diskLogicalBytes
        self.diskAllocatedBytes = diskAllocatedBytes
        self.vmDirBytes = vmDirBytes
        self.imagesCacheBytes = imagesCacheBytes
        self.totalBytes = totalBytes
    }

    public static func collect() -> MLTStorageStats {
        let fm = FileManager.default
        let provisioned = fm.fileExists(atPath: MLTPaths.vmDisk.path)
            && fm.fileExists(atPath: MLTPaths.vmKernel.path)
            && fm.fileExists(atPath: MLTPaths.vmInitrd.path)

        var diskLogical: UInt64 = 0
        var diskAlloc: UInt64 = 0
        var st = stat()
        if lstat(MLTPaths.vmDisk.path, &st) == 0 {
            diskLogical = UInt64(max(0, st.st_size))
            diskAlloc = UInt64(max(0, st.st_blocks)) * 512
        }

        let vmBytes = allocatedDirectorySize(MLTPaths.vmDir)
        let imgBytes = allocatedDirectorySize(MLTPaths.imagesDir)
        let totalBytes = allocatedDirectorySize(MLTPaths.appSupportDir)

        return MLTStorageStats(
            isProvisioned: provisioned,
            diskLogicalBytes: diskLogical,
            diskAllocatedBytes: diskAlloc,
            vmDirBytes: vmBytes,
            imagesCacheBytes: imgBytes,
            totalBytes: totalBytes
        )
    }

    private static func allocatedDirectorySize(_ dir: URL) -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            var st = stat()
            if lstat(fileURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG {
                total &+= UInt64(max(0, st.st_blocks)) * 512
            }
        }
        return total
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        f.countStyle = .binary
        return f.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }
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
    public var storage: MLTStorageStats?
    public var vpnHostNetworking: Bool?
    public var vpnActive: Bool?
    public var networkSummary: String?
    public var guestIP: String?
    public var hostGatewayIP: String?
    public var forwardedPortsCount: Int?
    public var listeningPortsCount: Int?
    public var autoForwardLocalhostPorts: Bool?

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
        lastError: String? = nil,
        storage: MLTStorageStats? = nil,
        vpnHostNetworking: Bool? = nil,
        vpnActive: Bool? = nil,
        networkSummary: String? = nil,
        guestIP: String? = nil,
        hostGatewayIP: String? = nil,
        forwardedPortsCount: Int? = nil,
        listeningPortsCount: Int? = nil,
        autoForwardLocalhostPorts: Bool? = nil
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
        self.storage = storage
        self.vpnHostNetworking = vpnHostNetworking
        self.vpnActive = vpnActive
        self.networkSummary = networkSummary
        self.guestIP = guestIP
        self.hostGatewayIP = hostGatewayIP
        self.forwardedPortsCount = forwardedPortsCount
        self.listeningPortsCount = listeningPortsCount
        self.autoForwardLocalhostPorts = autoForwardLocalhostPorts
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
    public var diskSizeGB: Int?
    public var usbLocationID: UInt32?
    public var guestPort: UInt16?
    public var hostPort: UInt16?
    public var hostBindAddress: String?
    public var autoOffset: Bool?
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
        diskSizeGB: Int? = nil,
        usbLocationID: UInt32? = nil,
        guestPort: UInt16? = nil,
        hostPort: UInt16? = nil,
        hostBindAddress: String? = nil,
        autoOffset: Bool? = nil,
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
        self.diskSizeGB = diskSizeGB
        self.usbLocationID = usbLocationID
        self.guestPort = guestPort
        self.hostPort = hostPort
        self.hostBindAddress = hostBindAddress
        self.autoOffset = autoOffset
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
    public var usbDevices: [MLTUSBDeviceInfo]?
    public var ports: [MLTLinuxPortInfo]?

    public init(
        ok: Bool,
        message: String? = nil,
        status: MLTStatusSnapshot? = nil,
        apps: [MLTDesktopApp]? = nil,
        linkedApps: [String]? = nil,
        config: MLTConfig? = nil,
        usbDevices: [MLTUSBDeviceInfo]? = nil,
        ports: [MLTLinuxPortInfo]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.status = status
        self.apps = apps
        self.linkedApps = linkedApps
        self.config = config
        self.usbDevices = usbDevices
        self.ports = ports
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
    public var dnsSearchDomains: [String]?
    public var vpnHostNetworking: Bool?
    public var autoForwardPorts: Bool?
    public var mtu: Int?
    public var usbDevID: UInt32?
    public var usbSpeed: Int?
    public var usbPort: Int?
    public var shareMacHome: Bool?
    public var defaultShell: String?
    public var syncZsh: Bool?
    public var arch: MLTArch?
    public var desktopID: String?
    public var command: [String]?
    public var cwd: String?
    public var rosettaActive: Bool?
    public var x86Backend: String?
    public var apps: [MLTDesktopApp]?
    public var ports: [MLTLinuxPortInfo]?
    public var guestIP: String?
    public var hostGatewayIP: String?
    public var ok: Bool?
    public var message: String?

    public init(
        type: String,
        unixTimeSec: Int64? = nil,
        unixTimeNsec: Int64? = nil,
        dnsServers: [String]? = nil,
        dnsSearchDomains: [String]? = nil,
        vpnHostNetworking: Bool? = nil,
        autoForwardPorts: Bool? = nil,
        mtu: Int? = nil,
        usbDevID: UInt32? = nil,
        usbSpeed: Int? = nil,
        usbPort: Int? = nil,
        shareMacHome: Bool? = nil,
        defaultShell: String? = nil,
        syncZsh: Bool? = nil,
        arch: MLTArch? = nil,
        desktopID: String? = nil,
        command: [String]? = nil,
        cwd: String? = nil,
        rosettaActive: Bool? = nil,
        x86Backend: String? = nil,
        apps: [MLTDesktopApp]? = nil,
        ports: [MLTLinuxPortInfo]? = nil,
        guestIP: String? = nil,
        hostGatewayIP: String? = nil,
        ok: Bool? = nil,
        message: String? = nil
    ) {
        self.type = type
        self.unixTimeSec = unixTimeSec
        self.unixTimeNsec = unixTimeNsec
        self.dnsServers = dnsServers
        self.dnsSearchDomains = dnsSearchDomains
        self.vpnHostNetworking = vpnHostNetworking
        self.autoForwardPorts = autoForwardPorts
        self.mtu = mtu
        self.usbDevID = usbDevID
        self.usbSpeed = usbSpeed
        self.usbPort = usbPort
        self.shareMacHome = shareMacHome
        self.defaultShell = defaultShell
        self.syncZsh = syncZsh
        self.arch = arch
        self.desktopID = desktopID
        self.command = command
        self.cwd = cwd
        self.rosettaActive = rosettaActive
        self.x86Backend = x86Backend
        self.apps = apps
        self.ports = ports
        self.guestIP = guestIP
        self.hostGatewayIP = hostGatewayIP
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
