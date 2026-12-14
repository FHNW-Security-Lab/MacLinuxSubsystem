import Foundation
import AppKit
import MLTShared

signal(SIGPIPE, SIG_IGN)
let args = Array(CommandLine.arguments.dropFirst())

// Synchronous provisioning mode invoked by `mlt init` (uses this binary's com.apple.security.virtualization entitlement!)
if args.contains("--provision") {
    var cfg = MLTConfig.load()
    var force = args.contains("--force")
    if let idx = args.firstIndex(of: "--distro"), idx + 1 < args.count {
        if let d = MLTDistro(rawValue: args[idx + 1]) {
            if d != cfg.distro { force = true }
            cfg.distro = d
        }
    }
    do {
        try cfg.save()
        try Provisioner.provision(config: cfg, force: force) { msg in
            print(msg)
            fflush(stdout)
        }
        exit(0)
    } catch {
        fputs("Provisioning error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

// Single-instance check: if the host daemon is already running, tell it to show the Settings UI window!
if let fd = try? MLTFraming.connectUnixSocket(path: MLTPaths.controlSocket.path) {
    let openUI = !args.contains("--background")
    if openUI {
        try? MLTFraming.writeJSON(fd: fd, value: MLTControlRequest(action: "open_settings"))
        _ = try? MLTFraming.readJSON(fd: fd, as: MLTControlResponse.self)
    }
    Darwin.close(fd)
    exit(0)
}

// Start AppKit run loop (Menu Bar + Virtualization.framework + Native Wayland Compositor)
let app = NSApplication.shared
let delegate = HostAppDelegate()
app.delegate = delegate
app.run()
