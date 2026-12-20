import Foundation
import Darwin
import MLTShared

// Global state for SIGWINCH forwarding in interactive PTY mode
private var gActivePTYFD: Int32 = -1
private var gSavedTermios = termios()
private var gRawModeEnabled = false

private func restoreTerminalMode() {
    if gRawModeEnabled {
        tcsetattr(STDIN_FILENO, TCSAFLUSH, &gSavedTermios)
        gRawModeEnabled = false
    }
}

private func currentTerminalSize() -> (UInt16, UInt16) {
    var ws = winsize()
    if ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0 && ws.ws_col > 0 && ws.ws_row > 0 {
        return (ws.ws_col, ws.ws_row)
    }
    return (80, 24)
}

private func sendResizeToGuest(fd: Int32) {
    guard fd >= 0 else { return }
    let (cols, rows) = currentTerminalSize()
    var payload = Data(count: 4)
    var colsBE = cols.bigEndian
    var rowsBE = rows.bigEndian
    withUnsafeBytes(of: &colsBE) { payload.replaceSubrange(0..<2, with: $0) }
    withUnsafeBytes(of: &rowsBE) { payload.replaceSubrange(2..<4, with: $0) }
    try? MLTFraming.writeTypedFrame(fd: fd, type: MLTPTYFrameType.resize.rawValue, payload: payload)
}

private let sigwinchHandler: @convention(c) (Int32) -> Void = { _ in
    sendResizeToGuest(fd: gActivePTYFD)
}

private func ensureHostDaemonRunning() throws {
    if let fd = try? MLTFraming.connectUnixSocket(path: MLTPaths.controlSocket.path) {
        Darwin.close(fd)
        return
    }

    // Locate MacLinuxTerminal.app or local release binary
    let fm = FileManager.default
    let candidates: [URL] = [
        URL(fileURLWithPath: "/Applications/MacLinuxSubsystem.app", isDirectory: true),
        MLTPaths.installedHostApp,
        URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(),
        URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("build/MacLinuxSubsystem.app")
    ]

    var launched = false
    for appURL in candidates where appURL.pathExtension == "app" && fm.fileExists(atPath: appURL.path) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", "-a", appURL.path, "--args", "--background"]
        try? proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            launched = true
            break
        }
    }

    if !launched {
        // Fallback: direct binary invocation next to mlt
        let sibling = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("MacLinuxTerminalHost")
        if fm.isExecutableFile(atPath: sibling.path) {
            let proc = Process()
            proc.executableURL = sibling
            try? proc.run()
            launched = true
        }
    }

    // Wait up to 8 seconds for host socket
    let deadline = Date().addingTimeInterval(8.0)
    while Date() < deadline {
        if let fd = try? MLTFraming.connectUnixSocket(path: MLTPaths.controlSocket.path) {
            Darwin.close(fd)
            return
        }
        usleep(100_000)
    }
    throw NSError(domain: "mls", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Could not start MacLinuxSubsystem host daemon. Run `make install` or open MacLinuxSubsystem.app."
    ])
}

private func sendControl(_ req: MLTControlRequest) throws -> MLTControlResponse {
    try ensureHostDaemonRunning()
    let fd = try MLTFraming.connectUnixSocket(path: MLTPaths.controlSocket.path)
    defer { Darwin.close(fd) }
    try MLTFraming.writeJSON(fd: fd, value: req)
    return try MLTFraming.readJSON(fd: fd, as: MLTControlResponse.self)
}

private func mapMacCwdToLinux(_ macPath: String) -> String? {
    let home = MLTPaths.homeDirectory.path
    if macPath == home {
        return "/mnt/mac"
    }
    if macPath.hasPrefix(home + "/") {
        let rel = String(macPath.dropFirst(home.count))
        return "/mnt/mac" + rel
    }
    return nil
}

private func extractOSC7Cwd(from data: Data) -> String? {
    // Parse standard OSC 7 emitted by Linux PROMPT_COMMAND: `\x1b]7;file://linux<path>\x07`
    let prefix = Data([0x1B, 0x5D, 0x37, 0x3B, 0x66, 0x69, 0x6C, 0x65, 0x3A, 0x2F, 0x2F]) // "\e]7;file://"
    guard let startRange = data.range(of: prefix, options: .backwards) else { return nil }
    let afterHostStart = startRange.upperBound
    guard let belIdx = data[afterHostStart...].firstIndex(of: 0x07) else { return nil }
    guard let body = String(data: data[afterHostStart..<belIdx], encoding: .utf8) else { return nil }
    // Strip hostname ("linux") up to first '/'
    guard let slashIdx = body.firstIndex(of: "/") else { return nil }
    let path = String(body[slashIdx...])
    return path.isEmpty ? nil : path
}

private func runInteractiveOrPiped(
    arch: MLTArch,
    command: [String],
    cwd: String?,
    forceTTY: Bool?,
    asRoot: Bool = false,
    sameDir: Bool = false
) -> Int32 {
    do {
        try ensureHostDaemonRunning()
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        return 1
    }

    let isTTY = forceTTY ?? (isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0)
    let (cols, rows) = isTTY ? currentTerminalSize() : (80, 24)
    let term = ProcessInfo.processInfo.environment["TERM"] ?? "xterm-256color"

    let resolvedCwd: String?
    if let cwd {
        resolvedCwd = cwd
    } else if command.isEmpty {
        resolvedCwd = nil // login shell starts in Linux $HOME
    } else {
        resolvedCwd = mapMacCwdToLinux(FileManager.default.currentDirectoryPath)
    }

    let fd: Int32
    do {
        fd = try MLTFraming.connectUnixSocket(path: MLTPaths.ptySocket.path)
    } catch {
        fputs("mlt: failed to connect to PTY socket: \(error.localizedDescription)\n", stderr)
        return 1
    }
    defer {
        gActivePTYFD = -1
        restoreTerminalMode()
        Darwin.close(fd)
    }

    let startReq = MLTPTYStartRequest(
        arch: arch,
        command: command,
        cwd: resolvedCwd,
        env: [:],
        cols: cols,
        rows: rows,
        isTTY: isTTY,
        term: term,
        asRoot: asRoot,
        sameDir: sameDir
    )
    do {
        let startData = try JSONEncoder().encode(startReq)
        try MLTFraming.writeTypedFrame(fd: fd, type: MLTPTYFrameType.start.rawValue, payload: startData)
    } catch {
        fputs("mlt: failed to send start request: \(error.localizedDescription)\n", stderr)
        return 1
    }

    if isTTY {
        if tcgetattr(STDIN_FILENO, &gSavedTermios) == 0 {
            var raw = gSavedTermios
            cfmakeraw(&raw)
            if tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 {
                gRawModeEnabled = true
            }
        }
        gActivePTYFD = fd
        signal(SIGWINCH, sigwinchHandler)
    }

    var exitCode: Int32 = 0
    let doneSem = DispatchSemaphore(value: 0)
    let cwdLock = NSLock()
    var trackedLinuxCwd: String? = resolvedCwd
    let enableNewTabShortcuts = isTTY && command.isEmpty && ITermIntegration.isITermInstalled()
    let enableCtrlTTab = enableNewTabShortcuts && MLTConfig.load().ctrlTOpensNewTab
    let cmdTSentinel: [UInt8] = [0x1B, 0x5B, 0x39, 0x39, 0x39, 0x7E] // "\e[999~" sent by iTerm2 Linux profile Cmd+T keymap

    // Reader thread: Guest -> macOS stdout
    DispatchQueue.global(qos: .userInteractive).async {
        defer { doneSem.signal() }
        while true {
            do {
                let (ftype, payload) = try MLTFraming.readTypedFrame(fd: fd)
                switch MLTPTYFrameType(rawValue: ftype) {
                case .data:
                    if !payload.isEmpty {
                        if let parsedCwd = extractOSC7Cwd(from: payload) {
                            cwdLock.withLock { trackedLinuxCwd = parsedCwd }
                        }
                        try? MLTFraming.writeAll(fd: STDOUT_FILENO, data: payload)
                    }
                case .exit:
                    if payload.count >= 4 {
                        let be = payload.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
                        exitCode = Int32(bigEndian: be)
                    }
                    return
                case .error:
                    restoreTerminalMode()
                    let msg = String(data: payload, encoding: .utf8) ?? "Unknown error"
                    fputs("mlt: \(msg)\n", stderr)
                    exitCode = 1
                    return
                default:
                    break
                }
            } catch {
                return
            }
        }
    }

    // Writer thread: macOS stdin -> Guest (with split-read-safe Cmd+T `\e[999~` & Ctrl+T `0x14` detection)
    DispatchQueue.global(qos: .userInteractive).async {
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        var pendingEsc: [UInt8] = []

        func sendBytes(_ bytes: [UInt8]) -> Bool {
            if bytes.isEmpty { return true }
            return (try? MLTFraming.writeTypedFrame(fd: fd, type: MLTPTYFrameType.data.rawValue, payload: Data(bytes))) != nil
        }

        while true {
            // If we have a partial prefix of `\e[999~` buffered, wait up to 25ms for the remaining bytes;
            // if nothing arrives (user just pressed plain Escape!), flush the partial buffer to Linux immediately!
            if !pendingEsc.isEmpty {
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&pfd, 1, 25)
                if ready == 0 {
                    if !sendBytes(pendingEsc) { break }
                    pendingEsc.removeAll(keepingCapacity: true)
                    continue
                }
            }

            let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
            if n > 0 {
                if !enableNewTabShortcuts {
                    if !sendBytes(Array(buf[0..<n])) { break }
                    continue
                }

                // Ctrl+T (0x14) pressed standalone -> open new Linux tab at this exact tab's Linux path
                if enableCtrlTTab && pendingEsc.isEmpty && n == 1 && buf[0] == 0x14 {
                    let curPath = cwdLock.withLock { trackedLinuxCwd }
                    ITermIntegration.openNewTabInCurrentWindow(arch: arch, cwd: curPath)
                    continue
                }

                // Stream-match `\e[999~` cleanly even if iTerm2 splits it across multiple read() calls
                var outBatch: [UInt8] = []
                outBatch.reserveCapacity(n)
                var writeFailed = false

                for idx in 0..<n {
                    let b = buf[idx]
                    if !pendingEsc.isEmpty {
                        if b == cmdTSentinel[pendingEsc.count] {
                            pendingEsc.append(b)
                            if pendingEsc.count == cmdTSentinel.count {
                                // Complete Cmd+T sentinel matched! Flush any prior bytes and open new Linux tab.
                                if !sendBytes(outBatch) { writeFailed = true; break }
                                outBatch.removeAll(keepingCapacity: true)
                                pendingEsc.removeAll(keepingCapacity: true)
                                let curPath = cwdLock.withLock { trackedLinuxCwd }
                                ITermIntegration.openNewTabInCurrentWindow(arch: arch, cwd: curPath)
                            }
                        } else {
                            // Not our sentinel (e.g. arrow key `\e[A`): emit buffered prefix + current byte
                            outBatch.append(contentsOf: pendingEsc)
                            pendingEsc.removeAll(keepingCapacity: true)
                            if b == cmdTSentinel[0] {
                                pendingEsc.append(b)
                            } else {
                                outBatch.append(b)
                            }
                        }
                    } else if b == cmdTSentinel[0] {
                        // Start potential match for `\e[999~`
                        if !outBatch.isEmpty {
                            if !sendBytes(outBatch) { writeFailed = true; break }
                            outBatch.removeAll(keepingCapacity: true)
                        }
                        pendingEsc.append(b)
                    } else {
                        outBatch.append(b)
                    }
                }
                if writeFailed { break }
                if !outBatch.isEmpty && !sendBytes(outBatch) { break }
            } else if n == 0 {
                if !pendingEsc.isEmpty { _ = sendBytes(pendingEsc) }
                if !isTTY {
                    try? MLTFraming.writeTypedFrame(fd: fd, type: MLTPTYFrameType.eof.rawValue, payload: Data())
                }
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }
    }

    doneSem.wait()
    restoreTerminalMode()
    return exitCode
}

private func printStatus(_ s: MLTStatusSnapshot) {
    let powerSource = s.lowPowerMode ? "Low Power Mode" : (s.onBattery ? "Battery" : "AC Power")
    print("MacLinuxSubsystem Status")
    print("  VM State:       \(s.vmState.rawValue)")
    print("  Distro:         \(s.distro.displayName)")
    print("  x86_64 Engine:  \(s.x86BackendActive) (Rosetta: \(s.rosettaActive ? "active" : "off"))")
    print("  Power Mode:     \(s.powerMode.displayName)")
    print("  Power Source:   \(powerSource)")
    print("  Active Work:    \(s.activePTYSessions) terminal(s), \(s.activeGUIWindows) Wayland GUI window(s)")
    if let stopSec = s.idleStopTimeoutSeconds {
        print("  Idle Timeouts:  pause after \(s.idlePauseTimeoutSeconds)s, suspend/stop after \(stopSec)s (idle: \(s.idleSeconds)s)")
    } else {
        print("  Idle Timeouts:  pause after \(s.idlePauseTimeoutSeconds)s, no auto-stop (idle: \(s.idleSeconds)s)")
    }
    print("  Linux Apps:     \(s.linkedAppsCount) linked in \(MLTPaths.linuxAppsDir.path) (\(s.syncedAppsCount) installed)")
    if let st = s.storage {
        if st.isProvisioned {
            let used = MLTStorageStats.formatBytes(st.diskAllocatedBytes)
            let cap = MLTStorageStats.formatBytes(st.diskLogicalBytes)
            let cache = MLTStorageStats.formatBytes(st.imagesCacheBytes)
            let tot = MLTStorageStats.formatBytes(st.totalBytes)
            print("  Linux Disk:     \(used) used on macOS / \(cap) sparse (Total: \(tot), Cache: \(cache))")
        } else {
            let tot = MLTStorageStats.formatBytes(st.totalBytes)
            print("  Linux Disk:     Not provisioned (Total data: \(tot))")
        }
    }
    if let netSummary = s.networkSummary {
        let mode = (s.vpnHostNetworking ?? true) ? "Host/VPN Tunnel" : "Direct vmnet"
        print("  Network / VPN:  \(mode) — \(netSummary)")
    }
    if let gIP = s.guestIP, !gIP.isEmpty {
        let gwPart = s.hostGatewayIP.map { " (Gateway: \($0))" } ?? ""
        print("  Guest NAT IP:   \(gIP)\(gwPart)")
    }
    let fwdCnt = s.forwardedPortsCount ?? 0
    let listenCnt = s.listeningPortsCount ?? 0
    let autoStr = (s.autoForwardLocalhostPorts ?? false) ? "Auto-Forward ON" : "Opt-In"
    print("  Port Forwards:  \(fwdCnt) active, \(listenCnt) Linux listening (\(autoStr))")
    if let err = s.lastError, !err.isEmpty {
        print("  Last Error:     \(err)")
    }
}

private func printUsage() {
    print("""
    mls (alias: mlt) — MacLinuxSubsystem CLI (ARM64 + x86_64 Linux, Zero-X11 Wayland GUI, macOS Power Saving)

    Usage:
      mls init [--distro ubuntu-26.04|debian-13] [--force]
                                         Download & provision Linux VM + iTerm2 profiles
      mls shell [--arch arm64|x86_64] [--cwd <dir>]
                                         Open interactive Linux terminal (auto-wakes VM)
      mls open-terminal [--arch arm64|x86_64]
                                         Open a new terminal window (iTerm2 / Terminal.app) for Linux
      mls run [--arch arm64|x86_64] [--tty] [--gui] [--] <command...>
                                         Run a command or Wayland GUI app in Linux
      mls launch --arch <arm64|x86_64> --id <desktop-id>
                                         Launch an installed Linux GUI .desktop app
      mls status [--json]                Show VM, architecture, GUI & power status
      mls power mode <1|2|3|balanced|instant|aggressive>
                                         Switch power-saving mode live (Modes 1–3)
      mls power <pause|resume|stop>      Control VM power state manually
      mls apps [list|sync|link <app>|unlink <app>|unlink-all]
                                         Manage which Linux GUI apps link to /Applications/Linux Apps (default: none)
      mls settings                       Open the native macOS Settings UI window
      mls config [show|set <key> <val>]  View or update configuration
      mls usb [list|attach <id>|detach <id>|detach-all]
                                         Share/detach macOS USB devices into Linux (also in tray icon)
      mls ports [list|forward <port> [--host-port <p>] [--bind 127.0.0.1|0.0.0.0] [--auto-offset]|unforward <port>|unforward-all|add-rule <hostP> <guestP> [--bind <addr>]|remove-rule <hostP>]
                                         Inspect & forward any Linux listening port to macOS localhost (offers +1 if busy; auto-removes when freed)
      mls shares [list|add <dir> [--name <n>] [--ro]|remove <n>]
                                         Configure live Host <-> Linux shared folders (/mnt/shared)
      mls zsh sync                       Trigger immediate one-way ~/.zshrc & ~/.oh-my-zsh sync
      mls iterm install                  Install/refresh iTerm2 Dynamic Profiles
      mls resize-disk <16..512> --yes    Resize Linux disk + guest ext4 filesystem (reboots VM, preserves data)
      mls reset [--distro <id>] [--disk-gb <N>] --yes
                                         Wipe Linux disk and reinstall a clean Linux environment
      mls delete-data --yes              Stop VM and delete all Linux disks, cached images, and data
    """)
}

// MARK: - Main Entry

signal(SIGPIPE, SIG_IGN)
let args = Array(CommandLine.arguments.dropFirst())

guard let subcmd = args.first else {
    exit(runInteractiveOrPiped(arch: .arm64, command: [], cwd: nil, forceTTY: nil))
}

switch subcmd {
case "-h", "--help", "help":
    printUsage()
    exit(0)

case "init":
    var distro: MLTDistro?
    var force = false
    var i = 1
    while i < args.count {
        if args[i] == "--distro", i + 1 < args.count {
            distro = MLTDistro(rawValue: args[i + 1])
            if distro == nil {
                fputs("Invalid distro '\(args[i + 1])'. Supported: ubuntu-26.04, debian-13\n", stderr)
                exit(1)
            }
            i += 2
        } else if args[i] == "--force" {
            force = true
            i += 1
        } else {
            i += 1
        }
    }
    var cfg = MLTConfig.load()
    if let distro { cfg.distro = distro }
    try? cfg.save()

    // Invoke host binary in synchronous --provision mode (which carries com.apple.security.virtualization!)
    let fm = FileManager.default
    let hostCandidates = [
        "/Applications/MacLinuxSubsystem.app/Contents/MacOS/MacLinuxSubsystem",
        MLTPaths.installedHostApp.appendingPathComponent("Contents/MacOS/MacLinuxSubsystem").path,
        URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("MacLinuxSubsystem").path,
        URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("build/MacLinuxSubsystem.app/Contents/MacOS/MacLinuxSubsystem").path
    ]
    guard let hostBin = hostCandidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
        fputs("mls: MacLinuxSubsystem host binary not found. Build & install with `make install`.\n", stderr)
        exit(1)
    }

    var hostArgs = ["--provision", "--distro", cfg.distro.rawValue]
    if force { hostArgs.append("--force") }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: hostBin)
    proc.arguments = hostArgs
    do {
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            exit(proc.terminationStatus)
        }
        if ITermIntegration.isITermInstalled() {
            let p = try ITermIntegration.installDynamicProfiles(openTabInSameFolder: cfg.itermOpenTabInSameFolder)
            ITermIntegration.configureMacOSDefaultProfileSameFolder(cfg.itermOpenTabInSameFolder)
            print("Installed iTerm2 Dynamic Profiles: \(p.path)")
        }
        exit(0)
    } catch {
        fputs("mlt init failed: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "open-terminal":
    var arch: MLTArch = .arm64
    var forceNew = false
    var i = 1
    while i < args.count {
        if (args[i] == "--arch" || args[i] == "-a"), i + 1 < args.count {
            arch = MLTArch(rawValue: args[i + 1]) ?? .arm64
            i += 2
        } else if args[i] == "--new" {
            forceNew = true
            i += 1
        } else {
            i += 1
        }
    }
    ITermIntegration.openTerminal(arch: arch, reuseExisting: !forceNew)
    exit(0)

case "shell":
    var arch: MLTArch = .arm64
    var cwd: String?
    var sameDir = false
    var i = 1
    while i < args.count {
        if (args[i] == "--arch" || args[i] == "-a"), i + 1 < args.count {
            guard let parsed = MLTArch(rawValue: args[i + 1]) else {
                fputs("Invalid arch '\(args[i + 1])'. Expected arm64 or x86_64.\n", stderr)
                exit(1)
            }
            arch = parsed
            i += 2
        } else if args[i] == "--cwd", i + 1 < args.count {
            cwd = args[i + 1]
            i += 2
        } else if args[i] == "--same-dir" {
            sameDir = true
            i += 1
        } else {
            i += 1
        }
    }
    exit(runInteractiveOrPiped(arch: arch, command: [], cwd: cwd, forceTTY: true, sameDir: sameDir))

case "run":
    var arch: MLTArch = .arm64
    var cwd: String?
    var forceTTY: Bool? = false
    var asRoot = false
    var detachedGUI = false
    var cmd: [String] = []
    var i = 1
    while i < args.count {
        let a = args[i]
        if a == "--" {
            cmd = Array(args[(i + 1)...])
            break
        } else if (a == "--arch" || a == "-a"), i + 1 < args.count {
            arch = MLTArch(rawValue: args[i + 1]) ?? .arm64
            i += 2
        } else if a == "--cwd", i + 1 < args.count {
            cwd = args[i + 1]
            i += 2
        } else if a == "--tty" || a == "-t" {
            forceTTY = true
            i += 1
        } else if a == "--root" {
            asRoot = true
            i += 1
        } else if a == "--gui" {
            detachedGUI = true
            i += 1
        } else {
            cmd = Array(args[i...])
            break
        }
    }
    if cmd.isEmpty {
        fputs("Usage: mlt run [--arch arm64|x86_64] [--root] [--gui] [--] <command...>\n", stderr)
        exit(1)
    }
    if detachedGUI {
        do {
            let resp = try sendControl(MLTControlRequest(action: "launch_cmd", arch: arch, command: cmd, cwd: cwd))
            if !resp.ok {
                fputs("mlt: \(resp.message ?? "Launch failed")\n", stderr)
                exit(1)
            }
            exit(0)
        } catch {
            fputs("mlt: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    exit(runInteractiveOrPiped(arch: arch, command: cmd, cwd: cwd, forceTTY: forceTTY, asRoot: asRoot))

case "launch":
    var arch: MLTArch = .arm64
    var desktopID: String?
    var i = 1
    while i < args.count {
        if args[i] == "--arch", i + 1 < args.count {
            arch = MLTArch(rawValue: args[i + 1]) ?? .arm64
            i += 2
        } else if args[i] == "--id", i + 1 < args.count {
            desktopID = args[i + 1]
            i += 2
        } else {
            i += 1
        }
    }
    guard let desktopID else {
        fputs("Usage: mlt launch --arch <arm64|x86_64> --id <desktop-id>\n", stderr)
        exit(1)
    }
    do {
        let resp = try sendControl(MLTControlRequest(action: "launch_app", arch: arch, desktopID: desktopID))
        if !resp.ok {
            fputs("mlt: \(resp.message ?? "Failed to launch app")\n", stderr)
            exit(1)
        }
        exit(0)
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "status":
    let asJSON = args.contains("--json")
    do {
        let resp = try sendControl(MLTControlRequest(action: "status"))
        guard let st = resp.status else {
            fputs("mlt: no status returned\n", stderr)
            exit(1)
        }
        if asJSON {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? enc.encode(st), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
        } else {
            printStatus(st)
        }
        exit(0)
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "power":
    let action = args.count > 1 ? args[1] : "status"
    do {
        switch action {
        case "mode":
            guard args.count > 2, let mode = MLTPowerMode.parse(args[2]) else {
                fputs("Usage: mlt power mode <1|2|3|balanced|instant|aggressive>\n", stderr)
                exit(1)
            }
            let resp = try sendControl(MLTControlRequest(action: "power_mode", powerMode: mode.rawValue))
            print(resp.message ?? "OK")
            exit(resp.ok ? 0 : 1)
        case "pause", "resume", "stop", "start":
            let resp = try sendControl(MLTControlRequest(action: action))
            print(resp.message ?? "OK")
            exit(resp.ok ? 0 : 1)
        default:
            let resp = try sendControl(MLTControlRequest(action: "status"))
            if let st = resp.status { printStatus(st) }
            exit(resp.ok ? 0 : 1)
        }
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "apps":
    let sub = args.count > 1 ? args[1] : "list"
    do {
        switch sub {
        case "link", "unlink":
            var target: String?
            var arch: MLTArch?
            var i = 2
            while i < args.count {
                if (args[i] == "--arch" || args[i] == "-a"), i + 1 < args.count {
                    arch = MLTArch(rawValue: args[i + 1])
                    i += 2
                } else {
                    target = args[i]
                    i += 1
                }
            }
            guard let target else {
                fputs("Usage: mlt apps \(sub) <name-or-desktop-id> [--arch arm64|x86_64]\n", stderr)
                exit(1)
            }
            let resp = try sendControl(MLTControlRequest(
                action: sub == "link" ? "link_app" : "unlink_app",
                arch: arch,
                desktopID: target
            ))
            if let msg = resp.message { print(msg) }
            exit(resp.ok ? 0 : 1)

        case "unlink-all":
            let resp = try sendControl(MLTControlRequest(action: "unlink_all_apps"))
            if let msg = resp.message { print(msg) }
            exit(resp.ok ? 0 : 1)

        default:
            let resp = try sendControl(MLTControlRequest(action: sub == "sync" ? "sync_apps" : "list_apps"))
            if let msg = resp.message { print(msg) }
            let linkedSet = Set(resp.linkedApps ?? [])
            if let apps = resp.apps {
                if apps.isEmpty {
                    print("No Linux GUI apps detected yet. Install a GUI app with `apt install ...` or run `mlt apps sync`.")
                } else {
                    for a in apps {
                        let key = MLTConfig.appLinkKey(arch: a.arch, id: a.id)
                        let mark = linkedSet.contains(key) ? "[linked]    " : "[not linked]"
                        print("  \(mark) [\(a.arch.rawValue)] \(a.name) (\(a.id))")
                    }
                    print("\nTip: Use `mlt apps link <name>` or Settings (`mlt settings`) to link apps into \(MLTPaths.linuxAppsDir.path) (default: none).")
                }
            }
            exit(resp.ok ? 0 : 1)
        }
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "settings":
    do {
        let resp = try sendControl(MLTControlRequest(action: "open_settings"))
        if let msg = resp.message { print(msg) }
        exit(resp.ok ? 0 : 1)
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "config":
    let sub = args.count > 1 ? args[1] : "show"
    if sub == "set", args.count >= 4 {
        do {
            let resp = try sendControl(MLTControlRequest(action: "config_set", configKey: args[2], configValue: args[3]))
            print(resp.message ?? (resp.ok ? "OK" : "Failed"))
            exit(resp.ok ? 0 : 1)
        } catch {
            fputs("mlt: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    } else {
        let cfg = MLTConfig.load()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(cfg), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
        exit(0)
    }

case "usb":
    let sub = args.count > 1 ? args[1] : "list"
    do {
        switch sub {
        case "attach", "share":
            guard args.count >= 3 else {
                fputs("Usage: mls usb attach <location-hex-or-vid:pid>\n", stderr)
                exit(1)
            }
            let query = args[2].lowercased()
            let listResp = try sendControl(MLTControlRequest(action: "usb_list"))
            let devs = listResp.usbDevices ?? []
            let matched = devs.first(where: {
                String(format: "0x%x", $0.locationID) == query
                    || String(format: "%x", $0.locationID) == query
                    || "\($0.locationID)" == query
                    || $0.vidPidString.lowercased() == query
                    || $0.displayName.lowercased().contains(query)
            })
            guard let dev = matched else {
                fputs("mls: USB device matching '\(args[2])' not found. Run `mls usb list`.\n", stderr)
                exit(1)
            }
            let resp = try sendControl(MLTControlRequest(action: "usb_attach", usbLocationID: dev.locationID))
            print(resp.message ?? (resp.ok ? "Shared \(dev.displayName)" : "Failed"))
            exit(resp.ok ? 0 : 1)

        case "detach", "unshare":
            guard args.count >= 3 else {
                fputs("Usage: mls usb detach <location-hex-or-vid:pid>\n", stderr)
                exit(1)
            }
            let query = args[2].lowercased()
            let listResp = try sendControl(MLTControlRequest(action: "usb_list"))
            let devs = listResp.usbDevices ?? []
            let matched = devs.first(where: {
                String(format: "0x%x", $0.locationID) == query
                    || String(format: "%x", $0.locationID) == query
                    || "\($0.locationID)" == query
                    || $0.vidPidString.lowercased() == query
                    || $0.displayName.lowercased().contains(query)
            })
            guard let dev = matched else {
                fputs("mls: USB device matching '\(args[2])' not found.\n", stderr)
                exit(1)
            }
            let resp = try sendControl(MLTControlRequest(action: "usb_detach", usbLocationID: dev.locationID))
            print(resp.message ?? "Detached")
            exit(resp.ok ? 0 : 1)

        case "detach-all":
            let resp = try sendControl(MLTControlRequest(action: "usb_detach_all"))
            print(resp.message ?? "Detached all USB devices")
            exit(resp.ok ? 0 : 1)

        default:
            let resp = try sendControl(MLTControlRequest(action: "usb_list"))
            let devs = resp.usbDevices ?? []
            if devs.isEmpty {
                print("No external USB devices detected on macOS.")
            } else {
                for d in devs {
                    let state = d.isAttached ? "[shared port \(d.attachedPort ?? 0)]" : "[macOS]        "
                    print(String(format: "  %@  0x%08x  %@  %@ (%@)", state, d.locationID, d.vidPidString, d.displayName, d.speedLabel))
                }
            }
            exit(0)
        }
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "ports":
    let sub = args.count > 1 ? args[1] : "list"
    do {
        switch sub {
        case "forward", "add":
            guard args.count >= 3, let gPort = UInt16(args[2]), gPort > 0 else {
                fputs("Usage: mls ports forward <linux-port> [--host-port <p>] [--bind 127.0.0.1|0.0.0.0] [--auto-offset]\n", stderr)
                exit(1)
            }
            var hPort: UInt16?
            var bindAddr = "127.0.0.1"
            var autoOff = false
            var i = 3
            while i < args.count {
                if args[i] == "--host-port", i + 1 < args.count { hPort = UInt16(args[i + 1]); i += 2 }
                else if args[i] == "--bind", i + 1 < args.count { bindAddr = args[i + 1]; i += 2 }
                else if args[i] == "--auto-offset" || args[i] == "-f" { autoOff = true; i += 1 }
                else { i += 1 }
            }
            let resp = try sendControl(MLTControlRequest(
                action: "port_forward",
                guestPort: gPort,
                hostPort: hPort,
                hostBindAddress: bindAddr,
                autoOffset: autoOff
            ))
            print(resp.message ?? (resp.ok ? "Forwarded port :\(gPort)" : "Failed"))
            exit(resp.ok ? 0 : 1)

        case "unforward", "stop", "rm":
            guard args.count >= 3, let gPort = UInt16(args[2]), gPort > 0 else {
                fputs("Usage: mls ports unforward <linux-port>\n", stderr)
                exit(1)
            }
            let resp = try sendControl(MLTControlRequest(action: "port_unforward", guestPort: gPort))
            print(resp.message ?? "Stopped forwarding port :\(gPort)")
            exit(resp.ok ? 0 : 1)

        case "unforward-all", "stop-all":
            let resp = try sendControl(MLTControlRequest(action: "port_unforward_all"))
            print(resp.message ?? "Stopped all port forwards")
            exit(resp.ok ? 0 : 1)

        case "add-rule":
            guard args.count >= 4, let hPort = UInt16(args[2]), hPort > 0, let gPort = UInt16(args[3]), gPort > 0 else {
                fputs("Usage: mls ports add-rule <host-port> <linux-port> [--bind 127.0.0.1|0.0.0.0] [--name <label>]\n", stderr)
                exit(1)
            }
            var bindAddr = "127.0.0.1"
            var label = ""
            var i = 4
            while i < args.count {
                if args[i] == "--bind", i + 1 < args.count { bindAddr = args[i + 1]; i += 2 }
                else if args[i] == "--name", i + 1 < args.count { label = args[i + 1]; i += 2 }
                else { i += 1 }
            }
            var cfg = MLTConfig.load()
            cfg.customPortForwards.removeAll { $0.hostPort == hPort && $0.hostBind == bindAddr }
            cfg.customPortForwards.append(MLTCustomPortForward(name: label, hostBind: bindAddr, hostPort: hPort, guestPort: gPort, enabled: true))
            try cfg.save()
            _ = try? sendControl(MLTControlRequest(action: "reload_ports"))
            print("Added persistent NAT rule: \(bindAddr):\(hPort) -> Linux :\(gPort)")
            exit(0)

        case "remove-rule":
            guard args.count >= 3, let hPort = UInt16(args[2]), hPort > 0 else {
                fputs("Usage: mls ports remove-rule <host-port>\n", stderr)
                exit(1)
            }
            var cfg = MLTConfig.load()
            let before = cfg.customPortForwards.count
            cfg.customPortForwards.removeAll { $0.hostPort == hPort }
            if cfg.customPortForwards.count == before {
                fputs("mls: custom NAT rule for host port \(hPort) not found.\n", stderr)
                exit(1)
            }
            try cfg.save()
            _ = try? sendControl(MLTControlRequest(action: "reload_ports"))
            print("Removed persistent NAT rule for host port \(hPort).")
            exit(0)

        default:
            let resp = try sendControl(MLTControlRequest(action: "ports_list"))
            let cfg = resp.config ?? MLTConfig.load()
            if let st = resp.status, let ip = st.guestIP, !ip.isEmpty {
                print("Linux NAT IP: \(ip)\(st.hostGatewayIP.map { "  (Host Gateway: \($0))" } ?? "")")
            }
            print("Auto-Forward Listening Ports (WSL2-style): \(cfg.autoForwardLocalhostPorts ? "ON" : "OFF (opt-in)")")
            let ports = resp.ports ?? []
            if ports.isEmpty {
                print("Detected Linux listening ports: none")
            } else {
                print("Detected Linux listening ports:")
                for p in ports {
                    let st = p.isForwarded
                        ? (p.isAutoForwarded ? "[auto -> \(p.hostBindAddress):\(p.hostPort)]" : "[fwd -> \(p.hostBindAddress):\(p.hostPort)]")
                        : "[not forwarded]"
                    print(String(format: "  :%-5d  %-16s  (%@)  %@", Int(p.port), (p.displayProcess as NSString).utf8String!, p.listenAddress, st))
                }
            }
            if !cfg.customPortForwards.isEmpty {
                print("Persistent Custom NAT Rules:")
                for r in cfg.customPortForwards {
                    let tag = r.enabled ? "[on] " : "[off]"
                    let lbl = r.name.isEmpty ? "" : " (\(r.name))"
                    print("  \(tag) \(r.hostBind):\(r.hostPort) -> Linux :\(r.guestPort)\(lbl)")
                }
            }
            exit(0)
        }
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "zsh":
    do {
        let resp = try sendControl(MLTControlRequest(action: "sync_zsh"))
        print(resp.message ?? (resp.ok ? "Synced Zsh" : "Failed"))
        exit(resp.ok ? 0 : 1)
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "shares":
    let sub = args.count > 1 ? args[1] : "list"
    var cfg = MLTConfig.load()
    switch sub {
    case "add":
        guard args.count >= 3 else {
            fputs("Usage: mls shares add <macOS-folder-path> [--name <mount-name>] [--ro]\n", stderr)
            exit(1)
        }
        let rawPath = (args[2] as NSString).expandingTildeInPath
        let absPath = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absPath, isDirectory: &isDir), isDir.boolValue else {
            fputs("mls: directory does not exist: \(absPath)\n", stderr)
            exit(1)
        }
        var customName = URL(fileURLWithPath: absPath).lastPathComponent
        var ro = false
        var i = 3
        while i < args.count {
            if args[i] == "--name", i + 1 < args.count { customName = args[i + 1]; i += 2 }
            else if args[i] == "--ro" || args[i] == "--read-only" { ro = true; i += 1 }
            else { i += 1 }
        }
        cfg.sharedFolders.removeAll { $0.hostPath == absPath || $0.name == customName }
        cfg.sharedFolders.append(MLTSharedFolder(name: customName, hostPath: absPath, readOnly: ro, enabled: true))
        try? cfg.save()
        _ = try? sendControl(MLTControlRequest(action: "reload_shares"))
        print("Added shared folder '\(customName)' (\(absPath)) -> /mnt/shared/\(customName)\(ro ? " [RO]" : "")")
        exit(0)

    case "remove", "rm":
        guard args.count >= 3 else {
            fputs("Usage: mls shares remove <name-or-path>\n", stderr)
            exit(1)
        }
        let q = args[2]
        let before = cfg.sharedFolders.count
        cfg.sharedFolders.removeAll { $0.name == q || $0.hostPath == q }
        if cfg.sharedFolders.count == before {
            fputs("mls: shared folder '\(q)' not found.\n", stderr)
            exit(1)
        }
        try? cfg.save()
        _ = try? sendControl(MLTControlRequest(action: "reload_shares"))
        print("Removed shared folder '\(q)'.")
        exit(0)

    default:
        print("macOS Home (~): \(cfg.shareMacHome ? (cfg.shareMacHomeReadOnly ? "enabled (Read-Only) -> /mnt/mac" : "enabled (Read/Write) -> /mnt/mac") : "disabled")")
        if cfg.sharedFolders.isEmpty {
            print("Custom Shared Folders (/mnt/shared): none")
        } else {
            print("Custom Shared Folders (/mnt/shared):")
            for f in cfg.sharedFolders {
                let st = f.enabled ? (f.readOnly ? "[RO]" : "[RW]") : "[off]"
                print("  \(st) /mnt/shared/\(f.name)  <-  \(f.hostPath)")
            }
        }
        exit(0)
    }

case "iterm":
    do {
        let cfg = MLTConfig.load()
        let url = try ITermIntegration.installDynamicProfiles(openTabInSameFolder: cfg.itermOpenTabInSameFolder)
        let macOK = ITermIntegration.configureMacOSDefaultProfileSameFolder(cfg.itermOpenTabInSameFolder)
        print("Installed iTerm2 Dynamic Profiles at \(url.path) (same-folder tab: \(cfg.itermOpenTabInSameFolder ? "on" : "off"), macOS Default profile updated: \(macOK))")
        exit(0)
    } catch {
        fputs("mlt: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "resize-disk":
    guard args.count >= 2, let targetGB = Int(args[1]), targetGB >= 16, targetGB <= 512 else {
        fputs("Usage: mls resize-disk <16..512> --yes\n", stderr)
        exit(1)
    }
    guard args.contains("--yes") else {
        fputs("Notice: Resizing the Linux disk to \(targetGB) GB requires rebooting the Linux VM (all Linux files are preserved, and the guest ext4 filesystem is adjusted automatically).\n", stderr)
        fputs("Re-run with `mls resize-disk \(targetGB) --yes` to proceed (or use Settings → Storage & Reset).\n", stderr)
        exit(1)
    }
    print("Rebooting Linux VM and resizing disk + guest ext4 filesystem to \(targetGB) GB...")
    do {
        let resp = try sendControl(MLTControlRequest(action: "resize_disk", diskSizeGB: targetGB))
        print(resp.message ?? (resp.ok ? "Disk resize complete." : "Disk resize failed"))
        exit(resp.ok ? 0 : 1)
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "delete-data":
    guard args.contains("--yes") else {
        fputs("WARNING: This stops the Linux VM and deletes ALL Linux disks, cached images, saved states, and linked GUI apps.\n", stderr)
        fputs("Re-run with `mls delete-data --yes` to confirm (or use Settings → Storage & Reset).\n", stderr)
        exit(1)
    }
    do {
        let resp = try sendControl(MLTControlRequest(action: "delete_all_data"))
        print(resp.message ?? (resp.ok ? "Deleted all Linux data." : "Failed"))
        exit(resp.ok ? 0 : 1)
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

case "reset":
    guard args.contains("--yes") else {
        fputs("WARNING: This wipes your Linux disk and reinstalls a clean Linux environment.\n", stderr)
        fputs("Re-run with `mls reset [--distro ubuntu-26.04|debian-13] [--disk-gb 64] --yes` to confirm (or use Settings → Storage & Reset).\n", stderr)
        exit(1)
    }
    var distro: MLTDistro?
    var diskGB: Int?
    var i = 1
    while i < args.count {
        if args[i] == "--distro", i + 1 < args.count {
            distro = MLTDistro(rawValue: args[i + 1])
            i += 2
        } else if args[i] == "--disk-gb", i + 1 < args.count {
            diskGB = Int(args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    print("Resetting & reinstalling clean Linux (this may take 1–2 minutes)...")
    do {
        let resp = try sendControl(MLTControlRequest(action: "reset_linux", distro: distro, diskSizeGB: diskGB))
        print(resp.message ?? (resp.ok ? "Reset complete." : "Reset failed"))
        exit(resp.ok ? 0 : 1)
    } catch {
        fputs("mls: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

default:
    fputs("Unknown command: \(subcmd)\n", stderr)
    printUsage()
    exit(1)
}
