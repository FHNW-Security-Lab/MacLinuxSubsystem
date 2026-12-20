import Foundation
import AppKit
import Virtualization
import MLTShared

public final class HostAppDelegate: NSObject, NSApplicationDelegate,
    VMManagerDelegate, PowerManagerDelegate, WaylandCompositorDelegate,
    HostIPCDelegate, StatusBarActionsDelegate, SettingsWindowDelegate
{
    private var config: MLTConfig
    private let configLock = NSLock()
    private let maintenanceLock = NSLock()
    private var maintenanceInProgress = false

    private let vmManager: VMManager
    private let powerManager: PowerManager
    private let waylandCompositor: WaylandCompositor
    private let appBundleSync: AppBundleSync
    private let ipcServer: HostIPCServer
    private var statusBar: StatusBarController?
    private var settingsWindow: SettingsWindowController?
    private var isSettingsWindowOpen = false

    public override init() {
        try? MLTPaths.ensureDirectories()
        let loaded = MLTConfig.load()
        self.config = loaded
        self.vmManager = VMManager(config: loaded)
        self.powerManager = PowerManager(vmManager: vmManager, config: loaded)
        self.waylandCompositor = WaylandCompositor(config: loaded)
        self.appBundleSync = AppBundleSync(initialLinkedKeys: Set(loaded.linkedApps))
        self.ipcServer = HostIPCServer(vmManager: vmManager, powerManager: powerManager)
        super.init()

        self.vmManager.delegate = self
        self.powerManager.delegate = self
        self.waylandCompositor.delegate = self
        self.ipcServer.delegate = self
        self.vmManager.portForwardManager.onTrafficActivity = { [weak self] in
            self?.powerManager.noteTransientActivity()
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusBar = StatusBarController()
        statusBar?.delegate = self
        statusBar?.refresh(snapshot: currentStatusSnapshot())

        // Enforce default terminal launchers (/Applications/LTerm(Arm).app & LTerm(x86_64).app)
        // and explicit opt-in linkedApps policy (/Applications/Linux Apps/) on launch
        let cfg = currentConfig()
        appBundleSync.syncTerminalLauncherApps(arm64Enabled: cfg.linkArm64TerminalApp, x86Enabled: cfg.linkX86TerminalApp)
        appBundleSync.applyLinkedKeys(Set(cfg.linkedApps))

        do {
            try ipcServer.start()
            MLTLogger.shared.log("MacLinuxSubsystem Host Daemon started (PID \(getpid()), distro=\(config.distro.rawValue), powerMode=\(config.powerMode.rawValue))")
            if !CommandLine.arguments.contains("--background") {
                openSettingsWindow()
            }
        } catch {
            MLTLogger.shared.log("Failed to start IPC server: \(error)", level: "ERROR")
            NSApp.terminate(nil)
        }
    }

    public func applicationDidBecomeActive(_ notification: Notification) {
        raiseVisibleAppWindows()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let raised = raiseVisibleAppWindows()
        if !raised {
            openSettingsWindow()
        }
        return true
    }

    @discardableResult
    private func raiseVisibleAppWindows() -> Bool {
        // ONLY consider real user windows (Settings window + Wayland GUI toplevels),
        // NEVER AppKit's internal NSStatusBarWindow (which is always visible in NSApp.windows)!
        let realWindows = NSApp.windows.filter { win in
            if win is NSPanel { return false }
            if let sw = settingsWindow?.window, win === sw { return true }
            if win.contentView is WaylandSurfaceView { return true }
            return false
        }

        var found = false
        var frontmost: NSWindow?
        for win in realWindows {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            if win.isVisible {
                win.orderFrontRegardless()
                if frontmost == nil { frontmost = win }
                found = true
            }
        }
        if let front = frontmost {
            NSApp.activate(ignoringOtherApps: true)
            front.makeKeyAndOrderFront(nil)
        }
        return found
    }

    public func applicationWillTerminate(_ notification: Notification) {
        ipcServer.stop()
        vmManager.portForwardManager.stopAllListeners()
        if vmManager.state == .running || vmManager.state == .paused {
            let sem = DispatchSemaphore(value: 0)
            vmManager.gracefulStop(reason: "MacLinuxTerminal quitting") { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 7)
        }
    }

    // MARK: - VMManagerDelegate

    public func vmManager(_ manager: VMManager, didChangeState state: MLTVMState) {
        powerManager.onVMStateChanged(state)
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    public func vmManager(_ manager: VMManager, didReceiveDesktopApps apps: [MLTDesktopApp]) {
        let allowed = Set(currentConfig().linkedApps)
        appBundleSync.sync(apps: apps, linkedKeys: allowed)
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    public func vmManager(_ manager: VMManager, didAcceptWaylandConnection connection: VZVirtioSocketConnection) {
        waylandCompositor.acceptVSOCKConnection(connection)
    }

    // MARK: - PowerManagerDelegate

    public func powerManagerDidUpdate(_ manager: PowerManager) {
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    // MARK: - WaylandCompositorDelegate

    public func compositorDidChangeWindowCount(_ compositor: WaylandCompositor, count: Int) {
        let cur = powerManager.activeGUIWindows
        if count > cur {
            for _ in 0..<(count - cur) { powerManager.guiWindowOpened() }
        } else if count < cur {
            for _ in 0..<(cur - count) { powerManager.guiWindowClosed() }
        }
        updateActivationPolicy()
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    private func updateActivationPolicy() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let needsRegular = self.isSettingsWindowOpen || self.powerManager.activeGUIWindows > 0
            let target: NSApplication.ActivationPolicy = needsRegular ? .regular : .accessory
            if NSApp.activationPolicy() != target {
                NSApp.setActivationPolicy(target)
            }
        }
    }

    // MARK: - HostIPCDelegate & StatusBarActionsDelegate

    public func currentStatusSnapshot() -> MLTStatusSnapshot {
        let cfg = currentConfig()
        let netSnap = vmManager.networkProxy.snapshot()
        let (guestIP, hostGW) = vmManager.portForwardManager.networkAddresses()
        let (fwdCount, listenCount) = vmManager.portForwardManager.counts()
        return MLTStatusSnapshot(
            vmState: vmManager.state,
            distro: cfg.distro,
            powerMode: powerManager.powerMode,
            onBattery: powerManager.onBattery,
            lowPowerMode: powerManager.lowPowerMode,
            activePTYSessions: powerManager.activePTYSessions,
            activeGUIWindows: powerManager.activeGUIWindows,
            keepAwakeCount: powerManager.keepAwakeCount,
            rosettaActive: vmManager.rosettaActive,
            x86BackendActive: vmManager.x86BackendActive,
            guestReady: vmManager.guestReady,
            idleSeconds: powerManager.currentIdleSeconds,
            idlePauseTimeoutSeconds: powerManager.effectivePauseTimeoutSeconds,
            idleStopTimeoutSeconds: powerManager.effectiveStopTimeoutSeconds,
            syncedAppsCount: appBundleSync.currentApps().count,
            linkedAppsCount: cfg.linkedApps.count,
            hostPID: getpid(),
            lastError: vmManager.lastError,
            storage: MLTStorageStats.collect(),
            vpnHostNetworking: cfg.vpnHostNetworking,
            vpnActive: netSnap.vpnActive,
            networkSummary: netSnap.summary,
            guestIP: guestIP,
            hostGatewayIP: hostGW,
            forwardedPortsCount: fwdCount,
            listeningPortsCount: listenCount,
            autoForwardLocalhostPorts: cfg.autoForwardLocalhostPorts
        )
    }

    public func currentConfig() -> MLTConfig {
        configLock.withLock { config }
    }

    public func setPowerMode(_ mode: MLTPowerMode) throws {
        configLock.withLock { config.powerMode = mode }
        try powerManager.setPowerMode(mode)
        statusBar?.refresh(snapshot: currentStatusSnapshot())
    }

    public func updateConfigKey(_ key: String, value: String) throws -> MLTConfig {
        var cfg = currentConfig()
        switch key.lowercased() {
        case "distro":
            guard let d = MLTDistro(rawValue: value) else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected ubuntu-26.04 or debian-13"])
            }
            cfg.distro = d
        case "power-mode", "powermode":
            guard let m = MLTPowerMode.parse(value) else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 1, 2, or 3"])
            }
            cfg.powerMode = m
        case "x86-backend", "x86backend":
            guard let b = MLTX86Backend(rawValue: value) else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected auto, rosetta, or qemu"])
            }
            cfg.x86Backend = b
        case "keyboard", "keyboard-layout":
            guard let k = MLTKeyboardLayout(rawValue: value) else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected auto, de-us, us, or de"])
            }
            cfg.keyboardLayout = k
        case "cpu", "cpus":
            guard let n = Int(value), n >= 1, n <= 16 else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 1..16"])
            }
            cfg.cpuCount = n
        case "ram", "memory-mb":
            guard let mb = Int(value), mb >= 512, mb <= 32768 else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 512..32768"])
            }
            cfg.memoryMB = mb
        case "idle-pause-ac":
            guard let s = Int(value), s >= 5 else { throw NSError(domain: "mlt", code: 2, userInfo: nil) }
            cfg.idlePauseSecondsAC = s
        case "idle-pause-battery":
            guard let s = Int(value), s >= 5 else { throw NSError(domain: "mlt", code: 2, userInfo: nil) }
            cfg.idlePauseSecondsBattery = s
        case "idle-stop-ac":
            guard let s = Int(value), s >= 30 else { throw NSError(domain: "mlt", code: 2, userInfo: nil) }
            cfg.idleStopSecondsAC = s
        case "idle-stop-battery":
            guard let s = Int(value), s >= 15 else { throw NSError(domain: "mlt", code: 2, userInfo: nil) }
            cfg.idleStopSecondsBattery = s
        case "same-folder-tab", "iterm-same-folder":
            let enabled = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
            cfg.itermOpenTabInSameFolder = enabled
            ITermIntegration.applySameFolderTabSetting(enabled)
        case "ctrl-t-tab", "ctrlt":
            cfg.ctrlTOpensNewTab = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "vpn-network", "vpn-tunnel", "host-network":
            cfg.vpnHostNetworking = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "auto-forward-ports", "auto-ports", "wsl-ports":
            cfg.autoForwardLocalhostPorts = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "disk-gb", "disk":
            guard let gb = Int(value), gb >= 16, gb <= 512 else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected 16..512 (GB)"])
            }
            cfg.diskSizeGB = gb
        case "zsh-sync", "sync-zsh":
            cfg.syncZshFromMac = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "default-shell", "shell":
            guard let sh = MLTDefaultShell(rawValue: value.lowercased()) else {
                throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Expected zsh or bash"])
            }
            cfg.defaultShell = sh
        case "share-mac-home":
            cfg.shareMacHome = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "share-mac-home-ro":
            cfg.shareMacHomeReadOnly = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
        case "launch-at-login", "autostart", "start-on-boot", "login":
            let enabled = (value.lowercased() == "true" || value == "1" || value.lowercased() == "yes")
            try LaunchAtLoginManager.setEnabled(enabled)
            cfg.launchAtLogin = enabled
        default:
            throw NSError(domain: "mlt", code: 2, userInfo: [NSLocalizedDescriptionKey: "Unknown config key: \(key)"])
        }

        try cfg.save()
        configLock.withLock { self.config = cfg }
        vmManager.updateConfig(cfg)
        powerManager.updateConfig(cfg)
        waylandCompositor.updateConfig(cfg)
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
        return cfg
    }

    public func syncedDesktopApps() -> [MLTDesktopApp] {
        appBundleSync.currentApps()
    }

    public func linkedAppKeys() -> [String] {
        currentConfig().linkedApps
    }

    public func setAppLinked(query: String, arch: MLTArch?, linked: Bool) throws -> String {
        let apps = appBundleSync.currentApps()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Match by exact key ("arm64:foo.desktop"), desktop id ("foo.desktop" / "foo"), or friendly name ("Galculator")
        let matching = apps.filter { app in
            if let arch, app.arch != arch { return false }
            let key = MLTConfig.appLinkKey(arch: app.arch, id: app.id).lowercased()
            let idNoExt = app.id.lowercased().replacingOccurrences(of: ".desktop", with: "")
            return key == q || app.id.lowercased() == q || idNoExt == q || app.name.lowercased() == q
        }

        let targetKey: String
        let label: String
        if let found = matching.first {
            targetKey = MLTConfig.appLinkKey(arch: found.arch, id: found.id)
            label = "\(found.name) (\(found.arch.rawValue), \(found.id))"
        } else if !linked {
            // Allow unlinking even if VM is stopped / app wasn't scanned yet
            let existing = currentConfig().linkedApps
            if let hit = existing.first(where: { k in
                let kl = k.lowercased()
                return kl == q || kl.hasSuffix(":\(q)") || kl.hasSuffix(":\(q).desktop")
            }) {
                targetKey = hit
                label = hit
            } else {
                throw NSError(domain: "mlt", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Linked app '\(query)' not found."
                ])
            }
        } else {
            // Allow adding an explicit desktop ID even before scan if it ends in .desktop, otherwise tell user what's available
            if q.hasSuffix(".desktop") {
                let a = arch ?? .arm64
                targetKey = MLTConfig.appLinkKey(arch: a, id: query)
                label = targetKey
            } else {
                let avail = apps.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
                throw NSError(domain: "mlt", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "Linux app '\(query)' not found. Discovered apps: \(avail.isEmpty ? "none (run `mlt apps sync`)" : avail)"
                ])
            }
        }

        var cfg = currentConfig()
        var set = Set(cfg.linkedApps)
        if linked {
            set.insert(targetKey)
        } else {
            set.remove(targetKey)
        }
        cfg.linkedApps = Array(set).sorted()
        try cfg.save()
        configLock.withLock { self.config = cfg }
        appBundleSync.applyLinkedKeys(set)
        statusBar?.refresh(snapshot: currentStatusSnapshot())

        return linked
            ? "Linked \(label) into ~/Applications/Linux Apps/"
            : "Unlinked \(label) from ~/Applications/Linux Apps/"
    }

    public func unlinkAllApps() throws -> String {
        var cfg = currentConfig()
        cfg.linkedApps = []
        try cfg.save()
        configLock.withLock { self.config = cfg }
        appBundleSync.applyLinkedKeys([])
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        return "Unlinked all Linux apps from ~/Applications/Linux Apps/"
    }

    public func syncDesktopAppsNow() {
        vmManager.requestAppsSync()
    }

    public func openSettingsWindow() {
        openSettingsWindow(tab: nil)
    }

    public func openSettingsWindow(tab: Int?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.settingsWindow == nil {
                let ctrl = SettingsWindowController(
                    config: self.currentConfig(),
                    status: self.currentStatusSnapshot(),
                    apps: self.syncedDesktopApps()
                )
                ctrl.delegate = self
                self.settingsWindow = ctrl
            }
            if self.vmManager.state == .running && self.syncedDesktopApps().isEmpty {
                self.vmManager.requestAppsSync()
            }
            self.settingsWindow?.showWindow(tab: tab)
        }
    }

    // MARK: - Delete All Data & Clean Linux Reset

    private func beginMaintenance() throws {
        let ok: Bool = maintenanceLock.withLock {
            if maintenanceInProgress { return false }
            maintenanceInProgress = true
            return true
        }
        guard ok else {
            throw NSError(domain: "mlt", code: 16, userInfo: [NSLocalizedDescriptionKey: "A Linux storage or reset operation is already in progress."])
        }
    }

    private func endMaintenance() {
        maintenanceLock.withLock {
            maintenanceInProgress = false
        }
    }

    public func deleteAllLinuxData() throws -> String {
        try beginMaintenance()
        defer { endMaintenance() }

        MLTLogger.shared.log("Deleting all Linux disks, cached images, saved states, and linked GUI apps...")
        vmManager.stopSync(reason: "delete all Linux data", timeoutSeconds: 10)

        let fm = FileManager.default
        let targets: [URL] = [
            MLTPaths.vmDir,
            MLTPaths.imagesDir,
            MLTPaths.stagingDir,
            MLTPaths.consoleLogFile
        ]
        for url in targets {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
        try? MLTPaths.ensureDirectories()

        // Unlink all Linux GUI apps & clear discovered apps
        var cfg = currentConfig()
        cfg.linkedApps = []
        try? cfg.save()
        configLock.withLock { self.config = cfg }
        appBundleSync.sync(apps: [], linkedKeys: [])

        vmManager.refreshProvisionedState()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        MLTLogger.shared.log("All Linux data disks, images, and linked GUI apps deleted.")
        return "Deleted all Linux data disks, cached images, and linked GUI apps."
    }

    public func resetAndReinstallLinuxAsync(
        distro: MLTDistro?,
        diskSizeGB: Int?,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        do {
            try beginMaintenance()
        } catch {
            completion(.failure(error))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            defer { self.endMaintenance() }

            var cfg = self.currentConfig()
            if let distro { cfg.distro = distro }
            if let diskSizeGB { cfg.diskSizeGB = max(16, min(512, diskSizeGB)) }
            cfg.linkedApps = []
            try? cfg.save()
            self.configLock.withLock { self.config = cfg }
            self.vmManager.updateConfig(cfg)

            progress("Stopping Linux VM...")
            self.vmManager.stopSync(reason: "reset & clean reinstall Linux", timeoutSeconds: 10)
            self.vmManager.setProvisioningState(true)

            progress("Removing old Linux disk & linked GUI apps...")
            let fm = FileManager.default
            for url in [MLTPaths.vmDir, MLTPaths.stagingDir, MLTPaths.consoleLogFile] {
                if fm.fileExists(atPath: url.path) {
                    try? fm.removeItem(at: url)
                }
            }
            try? MLTPaths.ensureDirectories()
            self.appBundleSync.sync(apps: [], linkedKeys: [])

            do {
                try Provisioner.provision(config: cfg, force: true) { msg in
                    MLTLogger.shared.log("[reset] \(msg)")
                    progress(msg)
                }
                self.vmManager.setProvisioningState(false)
                if ITermIntegration.isITermInstalled() {
                    ITermIntegration.applySameFolderTabSetting(cfg.itermOpenTabInSameFolder)
                }
                DispatchQueue.main.async {
                    self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
                    self.settingsWindow?.refresh()
                }
                let doneMsg = "Reinstalled clean \(cfg.distro.displayName) (\(cfg.diskSizeGB) GB sparse disk)."
                MLTLogger.shared.log(doneMsg)
                completion(.success(doneMsg))
            } catch {
                self.vmManager.setProvisioningState(false)
                DispatchQueue.main.async {
                    self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
                    self.settingsWindow?.refresh()
                }
                MLTLogger.shared.log("Reset/reinstall failed: \(error.localizedDescription)", level: "ERROR")
                completion(.failure(error))
            }
        }
    }

    public func resetAndReinstallLinuxSync(distro: MLTDistro?, diskSizeGB: Int?) throws -> String {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<String, Error> = .failure(NSError(domain: "mlt", code: 1, userInfo: [NSLocalizedDescriptionKey: "Reset cancelled"]))
        resetAndReinstallLinuxAsync(distro: distro, diskSizeGB: diskSizeGB, progress: { _ in }) { res in
            out = res
            sem.signal()
        }
        sem.wait()
        return try out.get()
    }

    public func resizeLinuxDiskAsync(
        toGB rawTargetGB: Int,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let targetGB = max(16, min(512, rawTargetGB))
        guard Provisioner.isProvisioned() else {
            completion(.failure(VMManagerError.notProvisioned))
            return
        }
        let currentGB = Provisioner.currentDiskLogicalGB()
        if targetGB == currentGB {
            completion(.success("Linux disk is already \(currentGB) GB."))
            return
        }
        do {
            try beginMaintenance()
        } catch {
            completion(.failure(error))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            defer { self.endMaintenance() }

            do {
                progress("Stopping Linux VM to resize disk (\(currentGB) GB → \(targetGB) GB)...")
                self.vmManager.stopSync(reason: "resize Linux disk to \(targetGB) GB", timeoutSeconds: 10)
                try? FileManager.default.removeItem(at: MLTPaths.vmSavedState)
                self.vmManager.setProvisioningState(true)

                if targetGB > currentGB {
                    progress("Growing sparse disk image from \(currentGB) GB to \(targetGB) GB...")
                    try Provisioner.resizeDiskFile(toGB: targetGB)
                } else {
                    try Provisioner.shrinkDiskOffline(toGB: targetGB) { msg in
                        MLTLogger.shared.log("[resize] \(msg)")
                        progress(msg)
                    }
                }

                var cfg = self.currentConfig()
                cfg.diskSizeGB = targetGB
                try? cfg.save()
                self.configLock.withLock { self.config = cfg }
                self.vmManager.updateConfig(cfg)
                Provisioner.updateProvisionMarkerDiskSize(toGB: targetGB)

                self.vmManager.setProvisioningState(false)
                progress("Rebooting Linux VM to apply \(targetGB) GB disk & adjust guest ext4 filesystem...")
                try self.vmManager.ensureRunningSync(timeoutSeconds: 60)

                progress("Adjusting guest ext4 filesystem (/dev/vda)...")
                let fsSummary = try self.vmManager.resizeGuestFilesystemSync(timeoutSeconds: 60)

                DispatchQueue.main.async {
                    self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
                    self.settingsWindow?.refresh()
                }
                let doneMsg = "Resized Linux disk to \(targetGB) GB — \(fsSummary)"
                MLTLogger.shared.log(doneMsg)
                completion(.success(doneMsg))
            } catch {
                self.vmManager.setProvisioningState(false)
                DispatchQueue.main.async {
                    self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
                    self.settingsWindow?.refresh()
                }
                MLTLogger.shared.log("Disk resize failed: \(error.localizedDescription)", level: "ERROR")
                completion(.failure(error))
            }
        }
    }

    public func resizeLinuxDiskSync(toGB: Int) throws -> String {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<String, Error> = .failure(NSError(domain: "mlt", code: 1, userInfo: [NSLocalizedDescriptionKey: "Disk resize cancelled"]))
        resizeLinuxDiskAsync(toGB: toGB, progress: { _ in }) { res in
            out = res
            sem.signal()
        }
        sem.wait()
        return try out.get()
    }

    public func listUSBDevices(refresh: Bool) -> [MLTUSBDeviceInfo] {
        refresh ? vmManager.usbManager.refreshDevices(notify: false) : vmManager.usbManager.currentDevices()
    }

    public func attachUSBDeviceSync(locationID: UInt32) throws -> String {
        let msg = try vmManager.attachUSBDeviceSync(locationID: locationID)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return msg
    }

    public func detachUSBDevice(locationID: UInt32) -> String {
        let msg = vmManager.detachUSBDevice(locationID: locationID)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return msg
    }

    public func detachAllUSBDevices() -> String {
        vmManager.detachAllUSBDevices()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return "Detached all USB devices from Linux"
    }

    public func syncZshNowSync() throws -> String {
        let cfg = currentConfig()
        guard cfg.syncZshFromMac else {
            return "Zsh sync is disabled in Settings (enable it to sync ~/.zshrc & ~/.oh-my-zsh from macOS)."
        }
        let (_, summary) = vmManager.zshSyncManager.stageSnapshotFromMac(force: true)
        if vmManager.state == .running || vmManager.state == .paused {
            try vmManager.ensureRunningSync()
            vmManager.syncGuestZsh(force: false)
        }
        DispatchQueue.main.async { [weak self] in
            self?.settingsWindow?.refresh()
        }
        return summary
    }

    public func reloadSharedFoldersFromDisk() -> String {
        let diskCfg = MLTConfig.load()
        let updated: MLTConfig = configLock.withLock {
            self.config.sharedFolders = diskCfg.sharedFolders
            self.config.shareMacHome = diskCfg.shareMacHome
            self.config.shareMacHomeReadOnly = diskCfg.shareMacHomeReadOnly
            return self.config
        }
        vmManager.updateConfig(updated)
        vmManager.updateDirectorySharesLive(for: updated)
        DispatchQueue.main.async { [weak self] in
            self?.settingsWindow?.refresh()
        }
        return "Reloaded \(updated.sharedFolders.filter { $0.enabled }.count) custom shared folder(s) live"
    }

    public func listLinuxPorts(refresh: Bool) -> [MLTLinuxPortInfo] {
        if refresh {
            return vmManager.scanGuestPortsSync(timeoutSeconds: 0.6)
        }
        return vmManager.portForwardManager.currentPorts()
    }

    public func forwardLinuxPort(guestPort: UInt16, hostPort: UInt16?, hostBind: String, autoOffset: Bool = false) throws -> String {
        let msg = try vmManager.portForwardManager.forwardPort(
            guestPort: guestPort,
            hostPort: hostPort,
            hostBind: hostBind,
            autoOffsetIfBusy: autoOffset
        )
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return msg
    }

    public func unforwardLinuxPort(guestPort: UInt16) -> String {
        let msg = vmManager.portForwardManager.unforwardPort(guestPort: guestPort)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return msg
    }

    public func stopAllLinuxPortForwards() -> String {
        let msg = vmManager.portForwardManager.stopAllDynamicForwards()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return msg
    }

    public func reloadCustomPortForwardsFromDisk() -> String {
        let diskCfg = MLTConfig.load()
        let updated: MLTConfig = configLock.withLock {
            self.config.customPortForwards = diskCfg.customPortForwards
            self.config.autoForwardLocalhostPorts = diskCfg.autoForwardLocalhostPorts
            return self.config
        }
        vmManager.updateConfig(updated)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusBar?.refresh(snapshot: self.currentStatusSnapshot())
            self.settingsWindow?.refresh()
        }
        return "Reloaded \(updated.customPortForwards.filter { $0.enabled }.count) custom NAT port rule(s)"
    }

    // MARK: - StatusBarActionsDelegate

    public func statusSnapshotForMenu() -> MLTStatusSnapshot { currentStatusSnapshot() }
    public func desktopAppsForMenu() -> [MLTDesktopApp] { syncedDesktopApps() }
    public func linkedAppKeysForMenu() -> Set<String> { Set(currentConfig().linkedApps) }
    public func isITermSameFolderTabEnabledForMenu() -> Bool { currentConfig().itermOpenTabInSameFolder }
    public func isLaunchAtLoginEnabledForMenu() -> Bool { LaunchAtLoginManager.isEnabled() }
    public func usbDevicesForMenu() -> [MLTUSBDeviceInfo] { vmManager.usbManager.refreshDevices(notify: false) }
    public func linuxPortsForMenu() -> [MLTLinuxPortInfo] { vmManager.scanGuestPortsSync(timeoutSeconds: 0.35) }
    public func isAutoForwardPortsEnabledForMenu() -> Bool { currentConfig().autoForwardLocalhostPorts }

    public func didToggleLinuxPort(_ port: MLTLinuxPortInfo) {
        do {
            let msg = try vmManager.portForwardManager.togglePort(port)
            MLTLogger.shared.log(msg)
            statusBar?.refresh(snapshot: currentStatusSnapshot())
            settingsWindow?.refresh()
        } catch let pfErr as HostPortForwardError {
            MLTLogger.shared.log("Port forward conflict for :\(port.port): \(pfErr.localizedDescription)", level: "WARN")
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                _ = self.presentPortConflictOfferAndRetry(guestPort: port.port, error: pfErr)
            }
        } catch {
            MLTLogger.shared.log("Port forward toggle failed for :\(port.port): \(error.localizedDescription)", level: "WARN")
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Could Not Forward Port :\(port.port)"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @discardableResult
    private func presentPortConflictOfferAndRetry(guestPort: UInt16, error: HostPortForwardError) -> Result<String, Error> {
        let alert = NSAlert()
        alert.alertStyle = .informational

        if let suggested = error.suggestedPort {
            let diff = Int(suggested) - Int(error.requestedPort)
            let offsetNote = diff > 0 ? " (+\(diff))" : ""
            switch error {
            case .portInUseOnMacOS(let req, _):
                alert.messageText = "Port \(req) is Already in Use on macOS"
                alert.informativeText = "macOS is already using port \(req).\n\nWould you like to forward Linux :\(guestPort) to macOS localhost:\(suggested)\(offsetNote) instead?"
            case .privilegedPortOnMacOS(let req, _):
                alert.messageText = "Port \(req) Requires Elevated Privileges on macOS"
                alert.informativeText = "Port \(req) is privileged (< 1024) on macOS.\n\nWould you like to forward Linux :\(guestPort) to macOS localhost:\(suggested) instead?"
            case .bindFailed:
                break
            }
            alert.addButton(withTitle: "Forward to localhost:\(suggested)")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                do {
                    let msg = try self.forwardLinuxPort(guestPort: guestPort, hostPort: suggested, hostBind: "127.0.0.1", autoOffset: false)
                    MLTLogger.shared.log(msg)
                    return .success(msg)
                } catch {
                    return .failure(error)
                }
            }
            return .success("Cancelled forwarding port :\(guestPort)")
        } else {
            alert.alertStyle = .warning
            alert.messageText = "Could Not Forward Port :\(guestPort)"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            return .failure(error)
        }
    }

    public func didSelectStopAllPortForwards() {
        _ = stopAllLinuxPortForwards()
    }

    public func didSelectOpenPortSettings() {
        openSettingsWindow(tab: 5)
    }

    public func didToggleLaunchAtLogin() {
        let next = !LaunchAtLoginManager.isEnabled()
        do {
            try LaunchAtLoginManager.setEnabled(next)
            var cfg = currentConfig()
            cfg.launchAtLogin = next
            try? cfg.save()
            configLock.withLock { self.config = cfg }
            statusBar?.refresh(snapshot: currentStatusSnapshot())
            settingsWindow?.refresh()
        } catch {
            MLTLogger.shared.log("Failed to toggle Launch at Login: \(error.localizedDescription)", level: "WARN")
        }
    }

    public func didToggleUSBDevice(_ device: MLTUSBDeviceInfo) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if device.isAttached {
                let msg = self.detachUSBDevice(locationID: device.locationID)
                MLTLogger.shared.log(msg)
            } else {
                do {
                    let msg = try self.attachUSBDeviceSync(locationID: device.locationID)
                    MLTLogger.shared.log(msg)
                } catch {
                    MLTLogger.shared.log("USB share failed for \(device.displayName): \(error.localizedDescription)", level: "WARN")
                    DispatchQueue.main.async {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "Could Not Share USB Device"
                        alert.informativeText = "\(device.displayName) (\(device.vidPidString))\n\n\(error.localizedDescription)"
                        alert.addButton(withTitle: "OK")
                        NSApp.activate(ignoringOtherApps: true)
                        alert.runModal()
                    }
                }
            }
        }
    }

    public func didSelectDetachAllUSBDevices() {
        _ = detachAllUSBDevices()
    }

    public func didSelectOpenSettings() {
        openSettingsWindow()
    }

    public func didToggleAppLink(_ app: MLTDesktopApp) {
        let key = MLTConfig.appLinkKey(arch: app.arch, id: app.id)
        let currentlyLinked = currentConfig().linkedApps.contains(key)
        _ = try? setAppLinked(query: key, arch: app.arch, linked: !currentlyLinked)
    }

    public func didSelectOpenTerminal(arch: MLTArch) {
        ITermIntegration.openTerminal(arch: arch)
    }

    public func didSelectLaunchApp(_ app: MLTDesktopApp) {
        DispatchQueue.global(qos: .userInitiated).async {
            try? self.vmManager.launchDesktopApp(arch: app.arch, desktopID: app.id)
        }
    }

    public func didSelectPowerMode(_ mode: MLTPowerMode) {
        try? setPowerMode(mode)
    }

    public func didSelectPauseVM() {
        vmManager.pauseVM(reason: "menu bar action")
    }

    public func didSelectResumeVM() {
        vmManager.ensureRunning { _ in }
    }

    public func didSelectStopVM() {
        vmManager.gracefulStop(reason: "menu bar action")
    }

    public func didToggleITermSameFolderTab() {
        var cfg = currentConfig()
        cfg.itermOpenTabInSameFolder.toggle()
        try? cfg.save()
        configLock.withLock { self.config = cfg }
        ITermIntegration.applySameFolderTabSetting(cfg.itermOpenTabInSameFolder)
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    public func didSelectQuit() {
        NSApp.terminate(nil)
    }

    // MARK: - SettingsWindowDelegate

    public func settingsSnapshot() -> MLTStatusSnapshot { currentStatusSnapshot() }
    public func settingsConfig() -> MLTConfig { currentConfig() }
    public func settingsDiscoveredApps() -> [MLTDesktopApp] { syncedDesktopApps() }

    public func settingsDidSaveConfig(_ newCfg: MLTConfig) {
        let prevSameFolder = currentConfig().itermOpenTabInSameFolder
        try? newCfg.save()
        configLock.withLock { self.config = newCfg }
        vmManager.updateConfig(newCfg)
        powerManager.updateConfig(newCfg)
        waylandCompositor.updateConfig(newCfg)
        appBundleSync.syncTerminalLauncherApps(arm64Enabled: newCfg.linkArm64TerminalApp, x86Enabled: newCfg.linkX86TerminalApp)
        appBundleSync.applyLinkedKeys(Set(newCfg.linkedApps))
        if newCfg.itermOpenTabInSameFolder != prevSameFolder {
            ITermIntegration.applySameFolderTabSetting(newCfg.itermOpenTabInSameFolder)
        }
        if newCfg.launchAtLogin != LaunchAtLoginManager.isEnabled() {
            _ = try? LaunchAtLoginManager.setEnabled(newCfg.launchAtLogin)
        }
        statusBar?.refresh(snapshot: currentStatusSnapshot())
        settingsWindow?.refresh()
    }

    public func settingsDidToggleAppLink(arch: MLTArch, desktopID: String, linked: Bool) {
        let key = MLTConfig.appLinkKey(arch: arch, id: desktopID)
        _ = try? setAppLinked(query: key, arch: arch, linked: linked)
        settingsWindow?.refresh()
    }

    public func settingsDidUnlinkAllApps() {
        _ = try? unlinkAllApps()
        settingsWindow?.refresh()
    }

    public func settingsDidLaunchApp(_ app: MLTDesktopApp) {
        didSelectLaunchApp(app)
    }

    public func settingsDidRequestRescanApps() {
        DispatchQueue.global(qos: .userInitiated).async {
            if (try? self.vmManager.ensureRunningSync()) != nil {
                self.vmManager.requestAppsSync()
            }
        }
    }

    public func settingsDidRequestVMStart() {
        didSelectResumeVM()
    }

    public func settingsDidRequestVMPause() {
        didSelectPauseVM()
    }

    public func settingsDidRequestVMStop() {
        didSelectStopVM()
    }

    public func settingsDidRequestInstallITermProfiles() -> String {
        let sameDir = currentConfig().itermOpenTabInSameFolder
        if let url = try? ITermIntegration.installDynamicProfiles(openTabInSameFolder: sameDir) {
            ITermIntegration.configureMacOSDefaultProfileSameFolder(sameDir)
            return "Updated iTerm2 profiles (\(url.lastPathComponent)) & same-folder tab setting"
        }
        return "Failed to install iTerm2 profiles."
    }

    public func settingsDidRequestOpenTerminal(arch: MLTArch) {
        didSelectOpenTerminal(arch: arch)
    }

    public func settingsDidRequestDeleteAllData(completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let msg = try self.deleteAllLinuxData()
                DispatchQueue.main.async { completion(.success(msg)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    public func settingsDidRequestResetLinux(
        distro: MLTDistro,
        diskSizeGB: Int,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        resetAndReinstallLinuxAsync(
            distro: distro,
            diskSizeGB: diskSizeGB,
            progress: { msg in
                DispatchQueue.main.async { progress(msg) }
            },
            completion: { res in
                DispatchQueue.main.async { completion(res) }
            }
        )
    }

    public func settingsDidRequestResizeDisk(
        toGB: Int,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        resizeLinuxDiskAsync(
            toGB: toGB,
            progress: { msg in
                DispatchQueue.main.async { progress(msg) }
            },
            completion: { res in
                DispatchQueue.main.async { completion(res) }
            }
        )
    }

    public func settingsUSBDevices() -> [MLTUSBDeviceInfo] {
        vmManager.usbManager.currentDevices()
    }

    public func settingsDidRequestRefreshUSB() -> [MLTUSBDeviceInfo] {
        vmManager.usbManager.refreshDevices(notify: false)
    }

    public func settingsDidToggleUSBDevice(_ device: MLTUSBDeviceInfo, completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if device.isAttached {
                let msg = self.detachUSBDevice(locationID: device.locationID)
                DispatchQueue.main.async { completion(.success(msg)) }
            } else {
                do {
                    let msg = try self.attachUSBDeviceSync(locationID: device.locationID)
                    DispatchQueue.main.async { completion(.success(msg)) }
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        }
    }

    public func settingsDidRequestDetachAllUSB() -> String {
        detachAllUSBDevices()
    }

    public func settingsZshSyncSummary() -> String {
        vmManager.zshSyncManager.status().lastSummary
    }

    public func settingsDidRequestSyncZshNow(completion: @escaping (Result<String, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let msg = try self.syncZshNowSync()
                DispatchQueue.main.async { completion(.success(msg)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    public func settingsLinuxPorts() -> [MLTLinuxPortInfo] {
        vmManager.portForwardManager.currentPorts()
    }

    public func settingsDidRequestRefreshLinuxPorts(completion: @escaping ([MLTLinuxPortInfo]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let ports = self.vmManager.scanGuestPortsSync(timeoutSeconds: 0.8)
            DispatchQueue.main.async { completion(ports) }
        }
    }

    public func settingsDidToggleLinuxPort(_ port: MLTLinuxPortInfo) -> Result<String, Error> {
        do {
            let msg = try vmManager.portForwardManager.togglePort(port)
            statusBar?.refresh(snapshot: currentStatusSnapshot())
            return .success(msg)
        } catch let pfErr as HostPortForwardError {
            return presentPortConflictOfferAndRetry(guestPort: port.port, error: pfErr)
        } catch {
            return .failure(error)
        }
    }

    public func settingsDidRequestStopAllPorts() -> String {
        stopAllLinuxPortForwards()
    }

    public func settingsCustomRuleError(for ruleID: String) -> String? {
        vmManager.portForwardManager.customRuleError(for: ruleID)
    }

    public func settingsIsCustomRuleActive(_ ruleID: String) -> Bool {
        vmManager.portForwardManager.isCustomRuleActive(ruleID)
    }

    public func settingsWindowDidOpen() {
        isSettingsWindowOpen = true
        updateActivationPolicy()
    }

    public func settingsWindowDidClose() {
        isSettingsWindowOpen = false
        updateActivationPolicy()
    }
}
