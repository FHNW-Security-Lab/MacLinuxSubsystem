import Foundation

public enum MLTDistro: String, Codable, CaseIterable, Sendable {
    case ubuntu2604 = "ubuntu-26.04"
    case debian13 = "debian-13"

    public var displayName: String {
        switch self {
        case .ubuntu2604: return "Ubuntu 26.04 LTS (Resolute)"
        case .debian13: return "Debian 13 (Trixie)"
        }
    }
}

public enum MLTArch: String, Codable, CaseIterable, Sendable {
    case arm64
    case x86_64

    public var displayName: String {
        switch self {
        case .arm64: return "ARM64 (Native)"
        case .x86_64: return "x86_64 (Rosetta/Emulated)"
        }
    }
}

public enum MLTX86Backend: String, Codable, CaseIterable, Sendable {
    case auto
    case rosetta
    case qemu
}

/// Power-saving policy selectable between Mode 1, Mode 2, and Mode 3.
public enum MLTPowerMode: Int, Codable, CaseIterable, Sendable {
    /// Mode 1 (Balanced): Auto-pause after short idle (0% CPU, <100ms wake), then suspend/stop after longer idle (frees RAM).
    case balanced = 1
    /// Mode 2 (Instant Pause): Auto-pause after short idle (0% CPU, <100ms wake), keep RAM warm.
    case instant = 2
    /// Mode 3 (Aggressive Stop): Cleanly shut down VM shortly after the last terminal/GUI window closes (0% CPU, 0 MB RAM).
    case aggressive = 3

    public var name: String {
        switch self {
        case .balanced: return "balanced"
        case .instant: return "instant"
        case .aggressive: return "aggressive"
        }
    }

    public var displayName: String {
        switch self {
        case .balanced: return "Mode 1: Balanced (Pause -> Suspend/Stop)"
        case .instant: return "Mode 2: Instant Pause (0% CPU, Warm RAM)"
        case .aggressive: return "Mode 3: Aggressive Stop (Immediate Shutdown)"
        }
    }

    public static func parse(_ raw: String) -> MLTPowerMode? {
        switch raw.lowercased() {
        case "1", "balanced": return .balanced
        case "2", "instant", "pause": return .instant
        case "3", "aggressive", "stop", "shutdown": return .aggressive
        default: return nil
        }
    }
}

public enum MLTKeyboardLayout: String, Codable, CaseIterable, Sendable {
    /// Mirrors active macOS input source (e.g. AltGr WEur v1.6) via UCKeyTranslate into XKB!
    case auto
    /// US layout with Alt/Option+a/o/u/s/e -> ä/ö/ü/ß/€ (EurKEY / de-us).
    case deUS = "de-us"
    case us
    case de
}

public struct MLTSharedFolder: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var hostPath: String
    public var readOnly: Bool
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        hostPath: String,
        readOnly: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.hostPath = hostPath
        self.readOnly = readOnly
        self.enabled = enabled
    }
}

public struct MLTCustomPortForward: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var hostBind: String // "127.0.0.1" (localhost only) or "0.0.0.0" (all interfaces)
    public var hostPort: UInt16
    public var guestPort: UInt16
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString,
        name: String = "",
        hostBind: String = "127.0.0.1",
        hostPort: UInt16,
        guestPort: UInt16,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.hostBind = hostBind
        self.hostPort = hostPort
        self.guestPort = guestPort
        self.enabled = enabled
    }
}

public enum MLTDefaultShell: String, Codable, CaseIterable, Sendable {
    case zsh = "zsh"
    case bash = "bash"

    public var displayName: String {
        switch self {
        case .zsh: return "Zsh (with macOS .zshrc & Oh-My-Zsh sync)"
        case .bash: return "Bash"
        }
    }
}

public struct MLTConfig: Codable, Equatable, Sendable {
    public var distro: MLTDistro = .ubuntu2604
    public var cpuCount: Int = min(max(2, ProcessInfo.processInfo.processorCount / 2), 6)
    public var memoryMB: Int = 4096
    public var minBalloonMemoryMB: Int = 512
    public var diskSizeGB: Int = 64
    public var x86Backend: MLTX86Backend = .auto
    public var powerMode: MLTPowerMode = .balanced

    /// Seconds with 0 active terminals/windows before pausing VM (AC / Battery / Low Power Mode).
    public var idlePauseSecondsAC: Int = 60
    public var idlePauseSecondsBattery: Int = 30
    public var idlePauseSecondsLowPower: Int = 15

    /// Seconds in paused state before stopping/suspending VM to reclaim RAM in Mode 1 (Balanced).
    public var idleStopSecondsAC: Int = 900       // 15 min
    public var idleStopSecondsBattery: Int = 300  // 5 min
    public var idleStopSecondsLowPower: Int = 120 // 2 min

    /// Grace seconds in Mode 3 (Aggressive) before shutting down after last session exits.
    public var aggressiveGraceSeconds: Int = 5

    /// Use saveMachineStateToURL in Mode 1 when possible (fast restore, frees RAM) vs clean shutdown.
    public var suspendToDiskOnStop: Bool = true

    /// Keyboard layout for Wayland GUI apps.
    public var keyboardLayout: MLTKeyboardLayout = .auto

    /// Linux username created inside the VM (defaults to current macOS username, sanitized).
    public var linuxUsername: String = MLTConfig.defaultLinuxUsername()

    /// Built-in terminal launcher apps in `/Applications` (`LTerm(Arm).app` & `LTerm(x86_64).app`).
    /// Enabled by default; can be toggled off anytime in Settings.
    public var linkArm64TerminalApp: Bool = true
    public var linkX86TerminalApp: Bool = true

    /// When enabled, opening a new iTerm2 tab (Cmd+T / Ctrl+T) reuses the current folder
    /// for BOTH Linux terminals (arm64/x86_64) AND iTerm2's native macOS Default profile.
    public var itermOpenTabInSameFolder: Bool = true

    /// When enabled, pressing Ctrl+T inside an iTerm2 Linux terminal opens a new Linux tab.
    /// (Cmd+T always opens a new Linux tab natively via our Linux Dynamic Profiles.)
    public var ctrlTOpensNewTab: Bool = true

    /// When enabled, routes Linux DNS (via macOS native resolver / split-DNS) and outbound TCP
    /// through macOS host sockets over Virtio-VSOCK + clamps guest MTU to match active VPN tunnels,
    /// ensuring Cisco AnyConnect, GlobalProtect, WireGuard, OpenVPN, Tailscale, and corporate VPNs work seamlessly.
    public var vpnHostNetworking: Bool = true

    /// WSL2-style auto-forwarding of Linux localhost (127.0.0.1) listening ports to macOS 127.0.0.1.
    /// Default: `false` (opt-in — select individual listening ports in the Menu Bar tray or Settings).
    public var autoForwardLocalhostPorts: Bool = false

    /// Persistent Host -> Guest NAT port forwarding rules (e.g., 127.0.0.1:8080 -> Linux :80 or 0.0.0.0:3000 -> Linux :3000).
    public var customPortForwards: [MLTCustomPortForward] = []

    /// Share macOS home directory (`~`) into Linux at `/mnt/mac` (and `~/Mac`).
    public var shareMacHome: Bool = true

    /// Mount macOS home directory read-only inside Linux.
    public var shareMacHomeReadOnly: Bool = false

    /// Additional user-configured macOS folders mounted live inside Linux at `/mnt/shared/<name>` (and `~/Shared/<name>`).
    public var sharedFolders: [MLTSharedFolder] = []

    /// Default interactive login shell inside Linux (ARM64 + x86_64).
    public var defaultShell: MLTDefaultShell = .zsh

    /// One-way sync macOS `~/.zshrc` and `~/.oh-my-zsh` -> Linux on every VM start/resume.
    public var syncZshFromMac: Bool = true

    /// Start MacLinuxSubsystem silently in the menu bar (`--background`) when macOS logs in / boots.
    public var launchAtLogin: Bool = false

    /// Explicit opt-in allowlist of Linux GUI apps to link into `/Applications/Linux Apps/`.
    /// Format: `"<arch>:<desktop-id>"`, e.g. `"arm64:galculator.desktop"`.
    /// Empty by default — NO Linux GUI apps are linked unless explicitly added by the user!
    public var linkedApps: [String] = []

    public init() {}

    public static func appLinkKey(arch: MLTArch, id: String) -> String {
        "\(arch.rawValue):\(id)"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MLTConfig()
        distro = try c.decodeIfPresent(MLTDistro.self, forKey: .distro) ?? d.distro
        cpuCount = try c.decodeIfPresent(Int.self, forKey: .cpuCount) ?? d.cpuCount
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? d.memoryMB
        minBalloonMemoryMB = try c.decodeIfPresent(Int.self, forKey: .minBalloonMemoryMB) ?? d.minBalloonMemoryMB
        diskSizeGB = try c.decodeIfPresent(Int.self, forKey: .diskSizeGB) ?? d.diskSizeGB
        x86Backend = try c.decodeIfPresent(MLTX86Backend.self, forKey: .x86Backend) ?? d.x86Backend
        powerMode = try c.decodeIfPresent(MLTPowerMode.self, forKey: .powerMode) ?? d.powerMode
        idlePauseSecondsAC = try c.decodeIfPresent(Int.self, forKey: .idlePauseSecondsAC) ?? d.idlePauseSecondsAC
        idlePauseSecondsBattery = try c.decodeIfPresent(Int.self, forKey: .idlePauseSecondsBattery) ?? d.idlePauseSecondsBattery
        idlePauseSecondsLowPower = try c.decodeIfPresent(Int.self, forKey: .idlePauseSecondsLowPower) ?? d.idlePauseSecondsLowPower
        idleStopSecondsAC = try c.decodeIfPresent(Int.self, forKey: .idleStopSecondsAC) ?? d.idleStopSecondsAC
        idleStopSecondsBattery = try c.decodeIfPresent(Int.self, forKey: .idleStopSecondsBattery) ?? d.idleStopSecondsBattery
        idleStopSecondsLowPower = try c.decodeIfPresent(Int.self, forKey: .idleStopSecondsLowPower) ?? d.idleStopSecondsLowPower
        aggressiveGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .aggressiveGraceSeconds) ?? d.aggressiveGraceSeconds
        suspendToDiskOnStop = try c.decodeIfPresent(Bool.self, forKey: .suspendToDiskOnStop) ?? d.suspendToDiskOnStop
        keyboardLayout = try c.decodeIfPresent(MLTKeyboardLayout.self, forKey: .keyboardLayout) ?? d.keyboardLayout
        linuxUsername = try c.decodeIfPresent(String.self, forKey: .linuxUsername) ?? d.linuxUsername
        linkArm64TerminalApp = try c.decodeIfPresent(Bool.self, forKey: .linkArm64TerminalApp) ?? d.linkArm64TerminalApp
        linkX86TerminalApp = try c.decodeIfPresent(Bool.self, forKey: .linkX86TerminalApp) ?? d.linkX86TerminalApp
        itermOpenTabInSameFolder = try c.decodeIfPresent(Bool.self, forKey: .itermOpenTabInSameFolder) ?? d.itermOpenTabInSameFolder
        ctrlTOpensNewTab = try c.decodeIfPresent(Bool.self, forKey: .ctrlTOpensNewTab) ?? d.ctrlTOpensNewTab
        vpnHostNetworking = try c.decodeIfPresent(Bool.self, forKey: .vpnHostNetworking) ?? d.vpnHostNetworking
        autoForwardLocalhostPorts = try c.decodeIfPresent(Bool.self, forKey: .autoForwardLocalhostPorts) ?? d.autoForwardLocalhostPorts
        customPortForwards = try c.decodeIfPresent([MLTCustomPortForward].self, forKey: .customPortForwards) ?? d.customPortForwards
        shareMacHome = try c.decodeIfPresent(Bool.self, forKey: .shareMacHome) ?? d.shareMacHome
        shareMacHomeReadOnly = try c.decodeIfPresent(Bool.self, forKey: .shareMacHomeReadOnly) ?? d.shareMacHomeReadOnly
        sharedFolders = try c.decodeIfPresent([MLTSharedFolder].self, forKey: .sharedFolders) ?? d.sharedFolders
        defaultShell = try c.decodeIfPresent(MLTDefaultShell.self, forKey: .defaultShell) ?? d.defaultShell
        syncZshFromMac = try c.decodeIfPresent(Bool.self, forKey: .syncZshFromMac) ?? d.syncZshFromMac
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? d.launchAtLogin
        linkedApps = try c.decodeIfPresent([String].self, forKey: .linkedApps) ?? []
    }

    public static func defaultLinuxUsername() -> String {
        let raw = NSUserName().lowercased()
        let filtered = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        return filtered.isEmpty ? "linux" : filtered
    }

    public static func load() -> MLTConfig {
        let url = MLTPaths.configFile
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(MLTConfig.self, from: data) else {
            return MLTConfig()
        }
        return cfg
    }

    public func save() throws {
        try MLTPaths.ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: MLTPaths.configFile, options: .atomic)
    }
}
