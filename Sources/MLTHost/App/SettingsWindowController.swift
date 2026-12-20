import Foundation
import AppKit
import SwiftUI
import MLTShared

public protocol SettingsWindowDelegate: AnyObject {
    func settingsSnapshot() -> MLTStatusSnapshot
    func settingsConfig() -> MLTConfig
    func settingsDiscoveredApps() -> [MLTDesktopApp]
    func settingsDidSaveConfig(_ config: MLTConfig)
    func settingsDidToggleAppLink(arch: MLTArch, desktopID: String, linked: Bool)
    func settingsDidUnlinkAllApps()
    func settingsDidLaunchApp(_ app: MLTDesktopApp)
    func settingsDidRequestRescanApps()
    func settingsDidRequestVMStart()
    func settingsDidRequestVMPause()
    func settingsDidRequestVMStop()
    func settingsDidRequestOpenTerminal(arch: MLTArch)
    func settingsDidRequestInstallITermProfiles() -> String
    func settingsDidRequestDeleteAllData(completion: @escaping (Result<String, Error>) -> Void)
    func settingsDidRequestResetLinux(
        distro: MLTDistro,
        diskSizeGB: Int,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func settingsDidRequestResizeDisk(
        toGB: Int,
        progress: @escaping (String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    )
    func settingsUSBDevices() -> [MLTUSBDeviceInfo]
    func settingsDidRequestRefreshUSB() -> [MLTUSBDeviceInfo]
    func settingsDidToggleUSBDevice(_ device: MLTUSBDeviceInfo, completion: @escaping (Result<String, Error>) -> Void)
    func settingsDidRequestDetachAllUSB() -> String
    func settingsZshSyncSummary() -> String
    func settingsDidRequestSyncZshNow(completion: @escaping (Result<String, Error>) -> Void)
    func settingsLinuxPorts() -> [MLTLinuxPortInfo]
    func settingsDidRequestRefreshLinuxPorts(completion: @escaping ([MLTLinuxPortInfo]) -> Void)
    func settingsDidToggleLinuxPort(_ port: MLTLinuxPortInfo) -> Result<String, Error>
    func settingsDidRequestStopAllPorts() -> String
    func settingsCustomRuleError(for ruleID: String) -> String?
    func settingsIsCustomRuleActive(_ ruleID: String) -> Bool
    func settingsWindowDidOpen()
    func settingsWindowDidClose()
}

/// Observable view model driving the native macOS Settings window (event-driven, zero polling timers).
public final class SettingsViewModel: ObservableObject {
    @Published public var config: MLTConfig
    @Published public var status: MLTStatusSnapshot
    @Published public var discoveredApps: [MLTDesktopApp]
    @Published public var searchText: String = ""
    @Published public var archFilter: Int = 0 // 0 = All, 1 = ARM64, 2 = x86_64
    @Published public var selectedTab: Int = 0
    @Published public var bannerMessage: String?
    @Published public var itermInstalled: Bool = ITermIntegration.isITermInstalled()
    @Published public var macOSDefaultSameFolderActive: Bool? = ITermIntegration.isMacOSDefaultProfileSameFolderEnabled()
    @Published public var storageStats: MLTStorageStats = MLTStorageStats.collect()
    @Published public var resizeTargetGB: Int
    @Published public var resetDistro: MLTDistro
    @Published public var resetDiskSizeGB: Int
    @Published public var maintenanceBusy: Bool = false
    @Published public var maintenanceProgress: String = ""
    @Published public var usbDevices: [MLTUSBDeviceInfo] = []
    @Published public var usbBusyLocationID: UInt32? = nil
    @Published public var zshSyncSummary: String = ""
    @Published public var zshSyncBusy: Bool = false
    @Published public var linuxPorts: [MLTLinuxPortInfo] = []
    @Published public var portsRefreshBusy: Bool = false
    @Published public var newRuleHostBind: String = "127.0.0.1"
    @Published public var newRuleHostPortText: String = ""
    @Published public var newRuleGuestPortText: String = ""
    @Published public var newRuleName: String = ""

    public weak var delegate: SettingsWindowDelegate?

    public init(config: MLTConfig, status: MLTStatusSnapshot, apps: [MLTDesktopApp]) {
        var initialCfg = config
        initialCfg.launchAtLogin = LaunchAtLoginManager.isEnabled()
        self.config = initialCfg
        self.status = status
        self.discoveredApps = apps
        self.resetDistro = config.distro
        self.resetDiskSizeGB = config.diskSizeGB
        let stats = status.storage ?? MLTStorageStats.collect()
        self.storageStats = stats
        let logicalGB = stats.diskLogicalBytes > 0
            ? Int((stats.diskLogicalBytes + (1024 * 1024 * 1024) / 2) / (1024 * 1024 * 1024))
            : config.diskSizeGB
        self.resizeTargetGB = max(16, min(512, logicalGB))
    }

    public var currentDiskCapacityGB: Int {
        if storageStats.diskLogicalBytes > 0 {
            let gib: UInt64 = 1024 * 1024 * 1024
            return max(1, Int((storageStats.diskLogicalBytes + gib / 2) / gib))
        }
        return config.diskSizeGB
    }

    public func refreshFromDelegate() {
        guard let d = delegate else { return }
        let newCfg = d.settingsConfig()
        let newStatus = d.settingsSnapshot()
        self.config = newCfg
        self.config.launchAtLogin = LaunchAtLoginManager.isEnabled()
        self.status = newStatus
        self.discoveredApps = d.settingsDiscoveredApps()
        self.itermInstalled = ITermIntegration.isITermInstalled()
        self.macOSDefaultSameFolderActive = ITermIntegration.isMacOSDefaultProfileSameFolderEnabled()
        self.storageStats = newStatus.storage ?? MLTStorageStats.collect()
        self.usbDevices = d.settingsUSBDevices()
        self.zshSyncSummary = d.settingsZshSyncSummary()
        self.linuxPorts = d.settingsLinuxPorts()
        if !maintenanceBusy {
            self.resetDistro = newCfg.distro
            self.resetDiskSizeGB = newCfg.diskSizeGB
            self.resizeTargetGB = max(16, min(512, currentDiskCapacityGB))
        }
    }

    public func refreshStorageStats() {
        self.storageStats = MLTStorageStats.collect()
    }

    public func confirmAndResizeDisk() {
        guard !maintenanceBusy, storageStats.isProvisioned else { return }
        let currentGB = currentDiskCapacityGB
        let targetGB = max(16, min(512, resizeTargetGB))
        guard targetGB != currentGB else { return }

        let isShrink = targetGB < currentGB
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isShrink
            ? "Shrink Linux Disk to \(targetGB) GB? (Requires Reboot)"
            : "Expand Linux Disk to \(targetGB) GB? (Requires Reboot)"
        let extra = isShrink
            ? "\n\nShrinking runs an offline ext4 filesystem check and shrinks /dev/vda before truncating the sparse image. If your Linux files require more space, it aborts safely without modifying the disk."
            : "\n\nBecause the disk is APFS sparse, expanding it only raises the maximum capacity — macOS will not consume extra disk space until files are written inside Linux."
        alert.informativeText = "Changing the Linux virtual disk from \(currentGB) GB to \(targetGB) GB requires rebooting the Linux VM.\n\nIf you click OK, MacLinuxSubsystem will stop the VM, resize the disk image, reboot Linux, and automatically adjust the guest ext4 filesystem. Active Linux terminals and GUI windows will be closed during the reboot; all your Linux files are preserved.\(extra)"
        alert.addButton(withTitle: "OK — Reboot & Resize")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        maintenanceBusy = true
        maintenanceProgress = "Stopping Linux VM to resize disk (\(currentGB) GB → \(targetGB) GB)..."
        delegate?.settingsDidRequestResizeDisk(
            toGB: targetGB,
            progress: { [weak self] msg in
                self?.maintenanceProgress = msg
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.maintenanceBusy = false
                self.maintenanceProgress = ""
                self.refreshFromDelegate()
                switch result {
                case .success(let msg):
                    self.showBanner(msg)
                case .failure(let err):
                    self.showBanner("Disk resize failed: \(err.localizedDescription)")
                }
            }
        )
    }

    public func confirmAndResetLinux() {
        guard !maintenanceBusy else { return }
        let isFreshInstall = !storageStats.isProvisioned
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = isFreshInstall
            ? "Install Clean \(resetDistro.displayName)?"
            : "Reset & Reinstall Clean Linux?"
        alert.informativeText = isFreshInstall
            ? "This will download and provision a clean \(resetDistro.displayName) (ARM64 + x86_64) Linux environment with a \(resetDiskSizeGB) GB sparse virtual disk.\n\nYour macOS files are never modified."
            : "This will stop the Linux VM, wipe the existing Linux disk (all installed Linux packages and files inside Linux), unlink Linux GUI apps, and install a brand-new clean \(resetDistro.displayName) (\(resetDiskSizeGB) GB sparse disk).\n\nYour macOS files (mounted at /mnt/mac) are never deleted."
        alert.addButton(withTitle: isFreshInstall ? "Install Clean Linux" : "Reset & Reinstall")
        alert.addButton(withTitle: "Cancel")

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        maintenanceBusy = true
        maintenanceProgress = "Preparing clean \(resetDistro.displayName) install..."
        delegate?.settingsDidRequestResetLinux(
            distro: resetDistro,
            diskSizeGB: resetDiskSizeGB,
            progress: { [weak self] msg in
                self?.maintenanceProgress = msg
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.maintenanceBusy = false
                self.maintenanceProgress = ""
                self.refreshFromDelegate()
                switch result {
                case .success(let msg):
                    self.showBanner(msg)
                case .failure(let err):
                    self.showBanner("Reset failed: \(err.localizedDescription)")
                }
            }
        )
    }

    public func confirmAndDeleteAllData() {
        guard !maintenanceBusy else { return }
        let totalText = MLTStorageStats.formatBytes(storageStats.totalBytes)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Delete All Linux Data?"
        alert.informativeText = "This will stop the Linux VM and permanently delete all Linux data (\(totalText)):\n\n• Linux virtual disk (disk.img) & all files inside Linux\n• Kernel, initrd, and saved VM states\n• Cached Ubuntu/Debian install images\n• Linked Linux GUI apps in /Applications/Linux Apps\n\nYour macOS files in your home folder are never touched. You can reinstall Linux anytime from this tab."
        alert.addButton(withTitle: "Delete All Data")
        alert.addButton(withTitle: "Cancel")
        if let firstBtn = alert.buttons.first {
            firstBtn.hasDestructiveAction = true
        }

        guard alert.runModal() == .alertFirstButtonReturn else { return }

        maintenanceBusy = true
        maintenanceProgress = "Stopping VM and removing all Linux disks & data..."
        delegate?.settingsDidRequestDeleteAllData { [weak self] result in
            guard let self else { return }
            self.maintenanceBusy = false
            self.maintenanceProgress = ""
            self.refreshFromDelegate()
            switch result {
            case .success(let msg):
                self.showBanner(msg)
            case .failure(let err):
                self.showBanner("Delete failed: \(err.localizedDescription)")
            }
        }
    }

    public func addSharedFolderViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share Folder"
        panel.message = "Choose a macOS folder to share live into Linux at /mnt/shared/<name> (and ~/Shared/<name>)"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let path = url.path
        if config.sharedFolders.contains(where: { $0.hostPath == path }) {
            showBanner("Folder \"\(url.lastPathComponent)\" is already shared.")
            return
        }
        var baseName = url.lastPathComponent
        if baseName.isEmpty || baseName == "/" { baseName = "folder" }
        var uniqueName = baseName
        var idx = 2
        let existingNames = Set(config.sharedFolders.map { $0.name.lowercased() })
        while existingNames.contains(uniqueName.lowercased()) {
            uniqueName = "\(baseName)-\(idx)"
            idx += 1
        }
        config.sharedFolders.append(MLTSharedFolder(name: uniqueName, hostPath: path, readOnly: false, enabled: true))
        saveConfig(banner: "Shared \"\(uniqueName)\" live at /mnt/shared/\(uniqueName)")
    }

    public func removeSharedFolder(id: String) {
        config.sharedFolders.removeAll { $0.id == id }
        saveConfig(banner: "Removed shared folder (applied live).")
    }

    public func refreshUSBDevices() {
        if let list = delegate?.settingsDidRequestRefreshUSB() {
            self.usbDevices = list
        }
    }

    public func toggleUSBDevice(_ device: MLTUSBDeviceInfo) {
        guard usbBusyLocationID == nil else { return }
        usbBusyLocationID = device.locationID
        delegate?.settingsDidToggleUSBDevice(device) { [weak self] result in
            guard let self else { return }
            self.usbBusyLocationID = nil
            self.refreshFromDelegate()
            switch result {
            case .success(let msg):
                self.showBanner(msg)
            case .failure(let err):
                self.showBanner("USB error: \(err.localizedDescription)")
            }
        }
    }

    public func detachAllUSB() {
        let msg = delegate?.settingsDidRequestDetachAllUSB() ?? "Detached all USB devices"
        refreshFromDelegate()
        showBanner(msg)
    }

    public func syncZshNow() {
        guard !zshSyncBusy else { return }
        zshSyncBusy = true
        delegate?.settingsDidRequestSyncZshNow { [weak self] result in
            guard let self else { return }
            self.zshSyncBusy = false
            self.refreshFromDelegate()
            switch result {
            case .success(let msg):
                self.showBanner(msg)
            case .failure(let err):
                self.showBanner("Zsh sync failed: \(err.localizedDescription)")
            }
        }
    }

    public func refreshLinuxPorts() {
        guard !portsRefreshBusy else { return }
        portsRefreshBusy = true
        delegate?.settingsDidRequestRefreshLinuxPorts { [weak self] ports in
            guard let self else { return }
            self.portsRefreshBusy = false
            self.linuxPorts = ports
            self.refreshFromDelegate()
        }
    }

    public func toggleLinuxPort(_ port: MLTLinuxPortInfo) {
        guard let result = delegate?.settingsDidToggleLinuxPort(port) else { return }
        refreshFromDelegate()
        switch result {
        case .success(let msg):
            showBanner(msg)
        case .failure(let err):
            showBanner(err.localizedDescription)
        }
    }

    public func stopAllLinuxPorts() {
        let msg = delegate?.settingsDidRequestStopAllPorts() ?? "Stopped all port forwards"
        refreshFromDelegate()
        showBanner(msg)
    }

    public func addCustomPortRule() {
        let hTrim = newRuleHostPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        let gTrim = newRuleGuestPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let hostP = UInt16(hTrim), hostP > 0 else {
            showBanner("Enter a valid macOS host port (1–65535).")
            return
        }
        let guestP: UInt16
        if gTrim.isEmpty {
            guestP = hostP
        } else if let parsed = UInt16(gTrim), parsed > 0 {
            guestP = parsed
        } else {
            showBanner("Enter a valid Linux guest port (1–65535).")
            return
        }
        if config.customPortForwards.contains(where: { $0.hostPort == hostP && $0.hostBind == newRuleHostBind }) {
            showBanner("A NAT rule for \(newRuleHostBind):\(hostP) already exists.")
            return
        }
        let rule = MLTCustomPortForward(
            name: newRuleName.trimmingCharacters(in: .whitespacesAndNewlines),
            hostBind: newRuleHostBind,
            hostPort: hostP,
            guestPort: guestP,
            enabled: true
        )
        config.customPortForwards.append(rule)
        newRuleHostPortText = ""
        newRuleGuestPortText = ""
        newRuleName = ""
        saveConfig(banner: "Added NAT forward \(rule.hostBind):\(rule.hostPort) → Linux :\(rule.guestPort)")
    }

    public func removeCustomPortRule(id: String) {
        config.customPortForwards.removeAll { $0.id == id }
        saveConfig(banner: "Removed custom NAT port forward rule.")
    }

    public var filteredApps: [MLTDesktopApp] {
        discoveredApps.filter { app in
            if archFilter == 1 && app.arch != .arm64 { return false }
            if archFilter == 2 && app.arch != .x86_64 { return false }
            let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if q.isEmpty { return true }
            return app.name.lowercased().contains(q)
                || app.id.lowercased().contains(q)
                || (app.comment?.lowercased().contains(q) ?? false)
        }
    }

    public func isLinked(_ app: MLTDesktopApp) -> Bool {
        config.linkedApps.contains(MLTConfig.appLinkKey(arch: app.arch, id: app.id))
    }

    public func toggleLink(_ app: MLTDesktopApp, linked: Bool) {
        delegate?.settingsDidToggleAppLink(arch: app.arch, desktopID: app.id, linked: linked)
        refreshFromDelegate()
    }

    public func saveConfig(banner: String = "Settings saved.") {
        delegate?.settingsDidSaveConfig(config)
        refreshFromDelegate()
        showBanner(banner)
    }

    public func showBanner(_ msg: String) {
        bannerMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            if self?.bannerMessage == msg {
                self?.bannerMessage = nil
            }
        }
    }
}

// MARK: - SwiftUI Settings View

private struct MLTSettingsRootView: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        VStack(spacing: 0) {
            // Top Quick-Action Bar: open ARM64 / x86_64 terminals directly from the app window
            HStack(spacing: 10) {
                Image(systemName: "terminal.fill")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("MacLinuxSubsystem")
                        .font(.headline)
                    Text("\(vm.status.distro.displayName) • \(vm.status.vmState.rawValue.capitalized) • x86: \(vm.status.x86BackendActive)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    vm.delegate?.settingsDidRequestOpenTerminal(arch: .arm64)
                } label: {
                    Label("LTerm(Arm)", systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    vm.delegate?.settingsDidRequestOpenTerminal(arch: .x86_64)
                } label: {
                    Label("LTerm(x86_64)", systemImage: "cpu")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)

            Divider()

            TabView(selection: $vm.selectedTab) {
                LinuxAppsSettingsTab(vm: vm)
                    .tabItem {
                        Label("Linux Apps", systemImage: "square.grid.2x2")
                    }
                    .tag(0)

                SharingUSBZshSettingsTab(vm: vm)
                    .tabItem {
                        Label("Sharing & Zsh", systemImage: "folder.badge.gearshape")
                    }
                    .tag(1)

                ITermSettingsTab(vm: vm)
                    .tabItem {
                        Label("iTerm2 & Tabs", systemImage: "rectangle.stack")
                    }
                    .tag(2)

                PowerSettingsTab(vm: vm)
                    .tabItem {
                        Label("Power & Battery", systemImage: "battery.100.bolt")
                    }
                    .tag(3)

                StorageResetSettingsTab(vm: vm)
                    .tabItem {
                        Label("Storage & Reset", systemImage: "internaldrive")
                    }
                    .tag(4)

                GeneralVMSettingsTab(vm: vm)
                    .tabItem {
                        Label("VM & Network", systemImage: "network")
                    }
                    .tag(5)
            }
            .padding(16)

            if let banner = vm.bannerMessage {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                    Text(banner)
                        .font(.callout)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor))
            }
        }
        .frame(minWidth: 740, minHeight: 560)
    }
}

// MARK: - Tab 2: File Sharing, USB Devices & Zsh Sync

private struct SharingUSBZshSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // 1. Host <-> Linux File Sharing (Live VirtioFS!)
                GroupBox("Host ↔ Linux File Sharing (Live — No Reboot Needed)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Share macOS Home Folder (~)")
                                    .font(.body.weight(.semibold))
                                Text("Accessible inside Linux (ARM64 & x86_64) at /mnt/mac and ~/Mac")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Toggle("Read-Only", isOn: Binding(
                                get: { vm.config.shareMacHomeReadOnly },
                                set: {
                                    vm.config.shareMacHomeReadOnly = $0
                                    vm.saveConfig(banner: $0 ? "macOS Home share set to Read-Only (live)." : "macOS Home share set to Read/Write (live).")
                                }
                            ))
                            .disabled(!vm.config.shareMacHome)
                            .font(.caption)

                            Toggle("", isOn: Binding(
                                get: { vm.config.shareMacHome },
                                set: {
                                    vm.config.shareMacHome = $0
                                    vm.saveConfig(banner: $0 ? "Enabled macOS Home sharing at /mnt/mac." : "Disabled macOS Home sharing.")
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        Divider()

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Custom Shared Folders (/mnt/shared/<name> & ~/Shared/<name>)")
                                    .font(.callout.weight(.semibold))
                                Text("Add any macOS directory (Downloads, Projects, External Drives) to exchange files live.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                vm.addSharedFolderViaPanel()
                            } label: {
                                Label("Add Folder…", systemImage: "folder.badge.plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }

                        if vm.config.sharedFolders.isEmpty {
                            Text("No custom folders added yet. Click \"Add Folder…\" to share any macOS folder into /mnt/shared.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.vertical, 4)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(vm.config.sharedFolders.indices, id: \.self) { idx in
                                    let folder = vm.config.sharedFolders[idx]
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder.fill")
                                            .foregroundColor(folder.enabled ? .accentColor : .secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("/mnt/shared/\(folder.name)")
                                                .font(.callout.weight(.medium))
                                            Text(folder.hostPath)
                                                .font(.caption2)
                                                .foregroundColor(.secondary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Toggle("RO", isOn: Binding(
                                            get: { vm.config.sharedFolders[idx].readOnly },
                                            set: {
                                                vm.config.sharedFolders[idx].readOnly = $0
                                                vm.saveConfig(banner: "Updated \(folder.name) permissions (live).")
                                            }
                                        ))
                                        .font(.caption)
                                        .help("Mount read-only inside Linux")

                                        Toggle("", isOn: Binding(
                                            get: { vm.config.sharedFolders[idx].enabled },
                                            set: {
                                                vm.config.sharedFolders[idx].enabled = $0
                                                vm.saveConfig(banner: $0 ? "Enabled share \(folder.name) (live)." : "Disabled share \(folder.name) (live).")
                                            }
                                        ))
                                        .toggleStyle(.switch)
                                        .labelsHidden()

                                        Button {
                                            NSWorkspace.shared.open(URL(fileURLWithPath: folder.hostPath))
                                        } label: {
                                            Image(systemName: "arrow.up.right.square")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Reveal in Finder")

                                        Button(role: .destructive) {
                                            vm.removeSharedFolder(id: folder.id)
                                        } label: {
                                            Image(systemName: "trash")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Remove shared folder")
                                    }
                                    .padding(.vertical, 3)
                                    if idx < vm.config.sharedFolders.count - 1 {
                                        Divider()
                                    }
                                }
                            }
                        }
                    }
                    .padding(8)
                }

                // 2. Zsh Default Shell & One-Way macOS -> Linux Sync
                GroupBox("Default Shell & One-Way Zsh / Oh-My-Zsh Sync (macOS → Linux)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Default Linux Shell:")
                                .frame(width: 170, alignment: .leading)
                            Picker("", selection: Binding(
                                get: { vm.config.defaultShell },
                                set: {
                                    vm.config.defaultShell = $0
                                    vm.saveConfig(banner: "Default Linux shell set to \($0.rawValue) (applies to new terminals).")
                                }
                            )) {
                                ForEach(MLTDefaultShell.allCases, id: \.rawValue) { sh in
                                    Text(sh.displayName).tag(sh)
                                }
                            }
                            .labelsHidden()
                        }

                        Divider()

                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("Sync ~/.zshrc & ~/.oh-my-zsh from macOS → Linux (One-Way)")
                                    .font(.body.weight(.semibold))
                                Text("Automatically syncs your macOS .zshrc and Oh-My-Zsh themes/plugins one-way into Linux on every VM start & resume (changes in Linux never overwrite macOS). Put Linux-only overrides in ~/.zshrc.linux.local.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { vm.config.syncZshFromMac },
                                set: {
                                    vm.config.syncZshFromMac = $0
                                    vm.saveConfig(banner: $0 ? "Enabled one-way Zsh & Oh-My-Zsh sync (macOS → Linux)." : "Disabled automatic Zsh sync.")
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        HStack(spacing: 10) {
                            Text(vm.zshSyncSummary.isEmpty ? "Ready" : vm.zshSyncSummary)
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Button {
                                vm.syncZshNow()
                            } label: {
                                if vm.zshSyncBusy {
                                    Text("Syncing...")
                                } else {
                                    Label("Sync Zsh Now", systemImage: "arrow.triangle.2.circlepath")
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(vm.zshSyncBusy || !vm.config.syncZshFromMac)
                        }
                    }
                    .padding(8)
                }

                // 3. USB Device Passthrough (Also accessible directly in the Menu Bar Tray Icon!)
                GroupBox("USB Devices (Also Available Directly in the Menu Bar Tray Icon)") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Toggle any external USB device to pass it through into Linux (USB/IP via kernel vhci-hcd, visible in both ARM64 & x86_64).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Spacer()
                            Button {
                                vm.refreshUSBDevices()
                                vm.showBanner("Refreshed USB devices.")
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)

                            if vm.usbDevices.contains(where: { $0.isAttached }) {
                                Button("Detach All") {
                                    vm.detachAllUSB()
                                }
                                .controlSize(.small)
                            }
                        }

                        if vm.usbDevices.isEmpty {
                            Text("No external USB devices currently connected.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .padding(.vertical, 6)
                        } else {
                            Divider()
                            VStack(spacing: 6) {
                                ForEach(vm.usbDevices) { dev in
                                    HStack(spacing: 10) {
                                        Image(systemName: dev.isAttached ? "cable.connector.horizontal" : "cable.connector")
                                            .foregroundColor(dev.isAttached ? .green : .secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            HStack(spacing: 6) {
                                                Text(dev.displayName)
                                                    .font(.callout.weight(.medium))
                                                Text(dev.vidPidString)
                                                    .font(.caption2.monospaced())
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.secondary.opacity(0.15))
                                                    .cornerRadius(4)
                                                Text(dev.speedLabel)
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            }
                                            if let err = dev.lastError, !err.isEmpty {
                                                Text(err)
                                                    .font(.caption2)
                                                    .foregroundColor(.orange)
                                                    .lineLimit(2)
                                            } else if dev.isAttached {
                                                Text("Shared into Linux (vhci port \(dev.attachedPort ?? 0))")
                                                    .font(.caption2)
                                                    .foregroundColor(.green)
                                            }
                                        }
                                        Spacer()
                                        if vm.usbBusyLocationID == dev.locationID {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Toggle("", isOn: Binding(
                                                get: { dev.isAttached },
                                                set: { _ in vm.toggleUSBDevice(dev) }
                                            ))
                                            .toggleStyle(.switch)
                                            .labelsHidden()
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .padding(8)
                }
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Tab 2: iTerm2 & Terminal Tabs Settings

private struct ITermSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    private var macOSStatusText: String {
        guard vm.itermInstalled else { return "iTerm2 not installed" }
        switch vm.macOSDefaultSameFolderActive {
        case .some(true): return "macOS Default: Same folder"
        case .some(false): return "macOS Default: Home (~)"
        case .none: return "macOS Default: Not configured yet"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("New Tab Working Directory (iTerm2)") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Open new iTerm2 tab in same folder (Linux & native macOS)")
                                    .font(.body.weight(.semibold))
                                Text("When enabled, Cmd+T (and Ctrl+T in Linux) opens a new tab in the current working directory for both Linux terminals (ARM64 / x86_64) and iTerm2's native macOS Default profile. iTerm2 always keeps native macOS as your default startup profile.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { vm.config.itermOpenTabInSameFolder },
                                set: { enabled in
                                    vm.config.itermOpenTabInSameFolder = enabled
                                    vm.saveConfig(banner: enabled
                                        ? "Same-folder tabs enabled for Linux & native macOS (restart iTerm2 if open)."
                                        : "Same-folder tabs disabled for Linux & native macOS (restart iTerm2 if open).")
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        Divider()

                        HStack(spacing: 8) {
                            Label(vm.itermInstalled ? "iTerm2 detected" : "iTerm2 not found", systemImage: vm.itermInstalled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundColor(vm.itermInstalled ? .green : .orange)
                            Text("•")
                                .foregroundColor(.secondary)
                            Text("Linux Tabs: \(vm.config.itermOpenTabInSameFolder ? "Same folder" : "Home (~)")")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("•")
                                .foregroundColor(.secondary)
                            Text(macOSStatusText)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Text("Tip: Changes to Linux tabs apply immediately. If iTerm2 is already running, quit and reopen iTerm2 (Cmd+Q) so the native macOS Default profile picks up the change.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                }

                GroupBox("Linux Terminal Shortcuts") {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ctrl+T opens new Linux tab (in addition to Cmd+T)")
                                .font(.body.weight(.semibold))
                            Text("Intercepts Ctrl+T inside Linux ARM64 and x86_64 terminals to open another Linux tab of the same architecture.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { vm.config.ctrlTOpensNewTab },
                            set: { enabled in
                                vm.config.ctrlTOpensNewTab = enabled
                                vm.saveConfig(banner: enabled ? "Ctrl+T shortcut enabled for Linux tabs." : "Ctrl+T shortcut disabled.")
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                    .padding(8)
                }

                GroupBox("iTerm2 Dynamic Profiles") {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("LTerm(Arm) & LTerm(x86_64)")
                                .font(.body.weight(.medium))
                            Text("Stored in ~/Library/Application Support/iTerm2/DynamicProfiles/MacLinuxSubsystem.json")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Install / Refresh Profiles") {
                            let msg = vm.delegate?.settingsDidRequestInstallITermProfiles() ?? "Done"
                            vm.refreshFromDelegate()
                            vm.showBanner(msg)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(8)
                }
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Tab 1: Opt-In Linux Apps Linking

private struct LinuxAppsSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Applications Folder Integration")
                        .font(.headline)
                    Text("LTerm(Arm) & LTerm(x86_64) apps are enabled in /Applications by default. Installed Linux GUI apps are opt-in (default: none).")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text("\(vm.config.linkedApps.count) GUI linked")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.15))
                    .cornerRadius(6)
            }

            GroupBox("Default Terminal Apps in /Applications") {
                VStack(spacing: 6) {
                    HStack {
                        Image(systemName: "terminal.fill")
                            .foregroundColor(.green)
                        Text("LTerm(Arm).app")
                            .font(.body.weight(.medium))
                        Text("Native Apple Silicon")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Launch") {
                            vm.delegate?.settingsDidRequestOpenTerminal(arch: .arm64)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Toggle("", isOn: Binding(
                            get: { vm.config.linkArm64TerminalApp },
                            set: {
                                vm.config.linkArm64TerminalApp = $0
                                vm.saveConfig()
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                    Divider()
                    HStack {
                        Image(systemName: "cpu")
                            .foregroundColor(.blue)
                        Text("LTerm(x86_64).app")
                            .font(.body.weight(.medium))
                        Text("Rosetta / Emulated")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Launch") {
                            vm.delegate?.settingsDidRequestOpenTerminal(arch: .x86_64)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Toggle("", isOn: Binding(
                            get: { vm.config.linkX86TerminalApp },
                            set: {
                                vm.config.linkX86TerminalApp = $0
                                vm.saveConfig()
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                }
                .padding(4)
            }

            HStack(spacing: 8) {
                TextField("Search installed Linux apps...", text: $vm.searchText)
                    .textFieldStyle(.roundedBorder)

                Picker("", selection: $vm.archFilter) {
                    Text("All").tag(0)
                    Text("ARM64").tag(1)
                    Text("x86_64").tag(2)
                }
                .pickerStyle(.segmented)
                .frame(width: 180)
            }

            GroupBox {
                if vm.filteredApps.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "app.dashed")
                            .font(.system(size: 30))
                            .foregroundColor(.secondary)
                        if vm.discoveredApps.isEmpty {
                            Text("No Linux GUI apps scanned yet")
                                .font(.callout.bold())
                            Text("Start the Linux VM and click \"Rescan Apps\" (or install GUI apps with `apt install ...`).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        } else if vm.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let archName = vm.archFilter == 2 ? "x86_64" : (vm.archFilter == 1 ? "ARM64" : "Linux")
                            Text("No \(archName) GUI apps installed yet")
                                .font(.callout.bold())
                            Text("Install GUI apps inside \(archName) Linux with `sudo apt install ...` and they will appear here automatically.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                        } else {
                            Text("No apps match \"\(vm.searchText)\"")
                                .font(.callout)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                } else {
                    List {
                        ForEach(vm.filteredApps, id: \.self) { app in
                            AppLinkRow(
                                app: app,
                                isLinked: Binding(
                                    get: { vm.isLinked(app) },
                                    set: { vm.toggleLink(app, linked: $0) }
                                ),
                                onLaunch: {
                                    vm.delegate?.settingsDidLaunchApp(app)
                                    vm.showBanner("Launching \(app.name)...")
                                }
                            )
                        }
                    }
                    .listStyle(.inset)
                }
            }

            HStack {
                Button {
                    vm.delegate?.settingsDidRequestRescanApps()
                    vm.showBanner("Rescanning Linux .desktop apps...")
                } label: {
                    Label("Rescan Apps", systemImage: "arrow.clockwise")
                }

                Button {
                    try? FileManager.default.createDirectory(at: MLTPaths.linuxAppsDir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(MLTPaths.linuxAppsDir)
                } label: {
                    Label("Open Folder", systemImage: "folder")
                }

                Spacer()

                Button(role: .destructive) {
                    vm.delegate?.settingsDidUnlinkAllApps()
                    vm.refreshFromDelegate()
                    vm.showBanner("Unlinked all Linux apps.")
                } label: {
                    Text("Unlink All")
                }
                .disabled(vm.config.linkedApps.isEmpty)
            }
        }
        .padding(.top, 8)
    }
}

private struct AppLinkRow: View {
    let app: MLTDesktopApp
    @Binding var isLinked: Bool
    let onLaunch: () -> Void

    private var appIcon: NSImage? {
        guard let b64 = app.iconBase64, let data = Data(base64Encoded: b64) else { return nil }
        return NSImage(data: data)
    }

    var body: some View {
        HStack(spacing: 10) {
            if let img = appIcon {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 28, height: 28)
                    .cornerRadius(6)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 22))
                    .foregroundColor(.accentColor)
                    .frame(width: 28, height: 28)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(app.name)
                        .font(.body.weight(.medium))
                    Text(app.arch.rawValue)
                        .font(.caption2.bold())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(app.arch == .x86_64 ? Color.blue.opacity(0.18) : Color.green.opacity(0.18))
                        .foregroundColor(app.arch == .x86_64 ? .blue : .green)
                        .cornerRadius(4)
                }
                Text(app.comment?.isEmpty == false ? "\(app.comment!) • \(app.id)" : app.id)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            Button("Launch", action: onLaunch)
                .buttonStyle(.bordered)
                .controlSize(.small)

            Toggle("", isOn: $isLinked)
                .toggleStyle(.switch)
                .labelsHidden()
                .help("Link \(app.name) into ~/Applications/Linux Apps")
        }
        .padding(.vertical, 3)
    }
}

// MARK: - Tab 2: Power & Battery Settings (Modes 1–3)

private struct PowerSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    private var powerSourceText: String {
        if vm.status.lowPowerMode { return "Low Power Mode" }
        return vm.status.onBattery ? "Battery" : "AC Power"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Power Saving Mode (Live)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Current Source:")
                                .foregroundColor(.secondary)
                            Text(powerSourceText)
                                .bold()
                            Spacer()
                            Text("VM: \(vm.status.vmState.rawValue)")
                                .font(.caption.bold())
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.secondary.opacity(0.15))
                                .cornerRadius(5)
                        }

                        Picker("Mode", selection: Binding(
                            get: { vm.config.powerMode },
                            set: { newMode in
                                vm.config.powerMode = newMode
                                vm.saveConfig()
                            }
                        )) {
                            ForEach(MLTPowerMode.allCases, id: \.rawValue) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.radioGroup)

                        Toggle("Suspend VM state to disk when reclaiming RAM (fast resume)", isOn: Binding(
                            get: { vm.config.suspendToDiskOnStop },
                            set: {
                                vm.config.suspendToDiskOnStop = $0
                                vm.saveConfig()
                            }
                        ))
                    }
                    .padding(6)
                }

                GroupBox("Idle Timeouts (when 0 terminals & 0 GUI windows are open)") {
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                        GridRow {
                            Text("Condition").font(.caption.bold()).foregroundColor(.secondary)
                            Text("Auto-Pause (0% CPU)").font(.caption.bold()).foregroundColor(.secondary)
                            Text("Auto-Suspend / Stop (0 MB RAM)").font(.caption.bold()).foregroundColor(.secondary)
                        }
                        Divider()
                        GridRow {
                            Text("AC Power")
                            Stepper("\(vm.config.idlePauseSecondsAC) s", value: $vm.config.idlePauseSecondsAC, in: 10...600, step: 10)
                            Stepper("\(vm.config.idleStopSecondsAC / 60) min", value: Binding(
                                get: { max(1, vm.config.idleStopSecondsAC / 60) },
                                set: { vm.config.idleStopSecondsAC = $0 * 60 }
                            ), in: 1...120)
                        }
                        GridRow {
                            Text("Battery")
                            Stepper("\(vm.config.idlePauseSecondsBattery) s", value: $vm.config.idlePauseSecondsBattery, in: 5...300, step: 5)
                            Stepper("\(vm.config.idleStopSecondsBattery / 60) min", value: Binding(
                                get: { max(1, vm.config.idleStopSecondsBattery / 60) },
                                set: { vm.config.idleStopSecondsBattery = $0 * 60 }
                            ), in: 1...60)
                        }
                        GridRow {
                            Text("Low Power Mode")
                            Stepper("\(vm.config.idlePauseSecondsLowPower) s", value: $vm.config.idlePauseSecondsLowPower, in: 5...120, step: 5)
                            Stepper("\(vm.config.idleStopSecondsLowPower / 60) min", value: Binding(
                                get: { max(1, vm.config.idleStopSecondsLowPower / 60) },
                                set: { vm.config.idleStopSecondsLowPower = $0 * 60 }
                            ), in: 1...30)
                        }
                        Divider()
                        GridRow {
                            Text("Mode 3 Grace")
                            Stepper("\(vm.config.aggressiveGraceSeconds) s", value: $vm.config.aggressiveGraceSeconds, in: 1...60, step: 1)
                            Text("Delay before clean shutdown")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(6)
                }

                HStack {
                    Spacer()
                    Button("Save Timeouts") {
                        vm.saveConfig()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Tab 4: Storage, Disk Usage, Clean Reset & Delete All Data

private struct StorageResetSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    private var usageFraction: Double {
        let cap = Double(vm.storageStats.diskLogicalBytes)
        guard cap > 0 else { return 0 }
        return min(1.0, max(0.0, Double(vm.storageStats.diskAllocatedBytes) / cap))
    }

    private var usagePercentText: String {
        guard vm.storageStats.diskLogicalBytes > 0 else { return "0%" }
        return String(format: "%.1f%%", usageFraction * 100.0)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Linux Disk Space (APFS Sparse)") {
                    VStack(alignment: .leading, spacing: 10) {
                        if vm.storageStats.isProvisioned {
                            HStack {
                                Text("\(MLTStorageStats.formatBytes(vm.storageStats.diskAllocatedBytes)) used on macOS")
                                    .font(.headline)
                                Spacer()
                                Text("Virtual Capacity: \(MLTStorageStats.formatBytes(vm.storageStats.diskLogicalBytes)) (\(usagePercentText))")
                                    .font(.callout)
                                    .foregroundColor(.secondary)
                            }
                            ProgressView(value: usageFraction)
                                .progressViewStyle(.linear)
                            Text("The Linux disk is an APFS sparse ext4 image — macOS only allocates disk blocks actually written inside Linux (up to the virtual capacity).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "externaldrive.badge.xmark")
                                    .foregroundColor(.orange)
                                Text("No Linux disk is currently installed.")
                                    .font(.headline)
                            }
                            Text("Click \"Install Clean Linux…\" below to provision a fresh Ubuntu 26.04 LTS or Debian 13 disk.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Divider()

                        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                            GridRow {
                                Text("Linux Virtual Disk (vm/disk.img):")
                                    .foregroundColor(.secondary)
                                Text(vm.storageStats.isProvisioned
                                    ? "\(MLTStorageStats.formatBytes(vm.storageStats.diskAllocatedBytes)) actual / \(MLTStorageStats.formatBytes(vm.storageStats.diskLogicalBytes)) max"
                                    : "Not provisioned")
                                    .font(.callout.monospacedDigit())
                            }
                            GridRow {
                                Text("VM Files (disk + kernel + initrd + state):")
                                    .foregroundColor(.secondary)
                                Text(MLTStorageStats.formatBytes(vm.storageStats.vmDirBytes))
                                    .font(.callout.monospacedDigit())
                            }
                            GridRow {
                                Text("Cached Distro Images (images/):")
                                    .foregroundColor(.secondary)
                                Text(MLTStorageStats.formatBytes(vm.storageStats.imagesCacheBytes))
                                    .font(.callout.monospacedDigit())
                            }
                            GridRow {
                                Text("Total MacLinuxSubsystem Storage:")
                                    .font(.callout.bold())
                                Text(MLTStorageStats.formatBytes(vm.storageStats.totalBytes))
                                    .font(.callout.bold().monospacedDigit())
                            }
                        }

                        if vm.storageStats.isProvisioned {
                            Divider()

                            VStack(alignment: .leading, spacing: 6) {
                                Text("Change Virtual Disk Size (Preserves Data — Reboots VM)")
                                    .font(.callout.weight(.semibold))
                                HStack(spacing: 12) {
                                    Stepper("\(vm.resizeTargetGB) GB (APFS sparse)", value: $vm.resizeTargetGB, in: 16...512, step: 8)
                                        .disabled(vm.maintenanceBusy)
                                    Spacer()
                                    Button {
                                        vm.confirmAndResizeDisk()
                                    } label: {
                                        Label("Apply Size & Reboot…", systemImage: "arrow.left.and.right.circle")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(vm.maintenanceBusy || vm.resizeTargetGB == vm.currentDiskCapacityGB)
                                }
                                Text("Resizes both the macOS sparse disk image and the guest Linux ext4 filesystem automatically after rebooting the VM.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        Divider()

                        HStack(spacing: 10) {
                            Button {
                                vm.refreshStorageStats()
                                vm.showBanner("Refreshed Linux disk usage.")
                            } label: {
                                Label("Refresh Usage", systemImage: "arrow.clockwise")
                            }
                            .disabled(vm.maintenanceBusy)

                            Button {
                                try? MLTPaths.ensureDirectories()
                                NSWorkspace.shared.open(MLTPaths.appSupportDir)
                            } label: {
                                Label("Reveal Storage Folder", systemImage: "folder")
                            }
                        }
                    }
                    .padding(8)
                }

                if vm.maintenanceBusy {
                    GroupBox("Operation in Progress") {
                        HStack(spacing: 12) {
                            ProgressView()
                                .controlSize(.small)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(vm.maintenanceProgress.isEmpty ? "Working..." : vm.maintenanceProgress)
                                    .font(.callout.weight(.medium))
                                Text("Please keep MacLinuxSubsystem running until this completes.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(8)
                    }
                }

                GroupBox("Reset & Reinstall Clean Linux") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Wipes the existing Linux virtual disk and installs a brand-new clean ARM64 + x86_64 Linux system. Your macOS files (mounted at /mnt/mac) are never affected.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack {
                            Text("Linux Distribution:")
                                .frame(width: 175, alignment: .leading)
                            Picker("", selection: $vm.resetDistro) {
                                ForEach(MLTDistro.allCases, id: \.rawValue) { d in
                                    Text(d.displayName).tag(d)
                                }
                            }
                            .labelsHidden()
                            .disabled(vm.maintenanceBusy)
                        }

                        HStack {
                            Text("Virtual Disk Capacity:")
                                .frame(width: 175, alignment: .leading)
                            Stepper("\(vm.resetDiskSizeGB) GB (APFS sparse)", value: $vm.resetDiskSizeGB, in: 16...512, step: 16)
                                .disabled(vm.maintenanceBusy)
                        }

                        HStack {
                            Spacer()
                            Button {
                                vm.confirmAndResetLinux()
                            } label: {
                                Label(
                                    vm.storageStats.isProvisioned ? "Reset & Reinstall Clean Linux…" : "Install Clean Linux…",
                                    systemImage: "arrow.counterclockwise.circle"
                                )
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(vm.maintenanceBusy)
                        }
                    }
                    .padding(8)
                }

                GroupBox("Delete All Linux Data") {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Remove all Linux disks, saved VM states, cached distro images, and linked Linux GUI apps.")
                                .font(.callout.weight(.medium))
                            Text("Frees up \(MLTStorageStats.formatBytes(vm.storageStats.totalBytes)) on macOS. Your macOS files in ~/ are never deleted.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            vm.confirmAndDeleteAllData()
                        } label: {
                            Label("Delete All Data…", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .disabled(vm.maintenanceBusy)
                    }
                    .padding(8)
                }
            }
            .padding(.top, 4)
        }
    }
}

// MARK: - Tab 5: VM Controls, VPN Networking, Architecture & Resources

private struct GeneralVMSettingsTab: View {
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Virtual Machine Status & Controls") {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(vm.status.distro.displayName) — \(vm.status.vmState.rawValue.capitalized)")
                                .font(.headline)
                            Text("x86_64 Engine: \(vm.status.x86BackendActive) • Active: \(vm.status.activePTYSessions) terminal(s), \(vm.status.activeGUIWindows) GUI window(s)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Start / Resume") {
                            vm.delegate?.settingsDidRequestVMStart()
                            vm.showBanner("Starting / resuming Linux VM...")
                        }
                        .disabled(vm.status.vmState == .running || vm.status.vmState == .starting || vm.status.vmState == .provisioning || vm.status.vmState == .notProvisioned)

                        Button("Pause") {
                            vm.delegate?.settingsDidRequestVMPause()
                            vm.showBanner("Pausing VM (0% CPU)...")
                        }
                        .disabled(vm.status.vmState != .running)

                        Button("Stop") {
                            vm.delegate?.settingsDidRequestVMStop()
                            vm.showBanner("Stopping VM...")
                        }
                        .disabled(vm.status.vmState == .stopped || vm.status.vmState == .notProvisioned || vm.status.vmState == .provisioning)
                    }
                    .padding(6)
                }

                GroupBox("Startup & Login") {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Start MacLinuxSubsystem automatically at macOS login")
                                .font(.body.weight(.semibold))
                            Text("Launches silently in the menu bar on boot (--background). The Linux VM remains stopped (0% CPU, 0 MB RAM) until you open a terminal or Linux app.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { vm.config.launchAtLogin },
                            set: { enabled in
                                vm.config.launchAtLogin = enabled
                                vm.saveConfig(banner: enabled
                                    ? "Enabled start at macOS login (LaunchAgent installed)."
                                    : "Disabled start at macOS login.")
                            }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                    }
                    .padding(8)
                }

                GroupBox("Network & VPN") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Route Linux network through macOS Host / VPN (Recommended)")
                                    .font(.body.weight(.semibold))
                                Text("Routes Linux DNS (via macOS native resolver / split-DNS) and outbound TCP through macOS host sockets over Virtio-VSOCK with automatic VPN MTU clamping — works seamlessly with Cisco AnyConnect, GlobalProtect, WireGuard, OpenVPN, Tailscale, and corporate firewalls.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { vm.config.vpnHostNetworking },
                                set: { enabled in
                                    vm.config.vpnHostNetworking = enabled
                                    vm.saveConfig(banner: enabled
                                        ? "Host/VPN networking enabled (applied live to Linux)."
                                        : "Direct vmnet networking enabled (applied live to Linux).")
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        Divider()

                        HStack(spacing: 8) {
                            let vpnOn = vm.status.vpnActive ?? false
                            Label(
                                vm.status.networkSummary ?? "Detecting macOS network...",
                                systemImage: vpnOn ? "lock.shield.fill" : "network"
                            )
                            .font(.caption)
                            .foregroundColor(vpnOn ? .green : .secondary)
                            Spacer()
                            Text(vm.config.vpnHostNetworking ? "Mode: Host/VPN Tunnel" : "Mode: Direct vmnet")
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                        }

                        HStack(spacing: 16) {
                            HStack(spacing: 4) {
                                Text("Linux NAT IP:")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Text(vm.status.guestIP ?? (vm.status.vmState == .running ? "Assigning…" : "VM stopped"))
                                    .font(.caption.monospaced())
                                    .foregroundColor(.primary)
                            }
                            if let gw = vm.status.hostGatewayIP, !gw.isEmpty {
                                HStack(spacing: 4) {
                                    Text("Host Gateway:")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text(gw)
                                        .font(.caption.monospaced())
                                        .foregroundColor(.primary)
                                }
                            }
                            Spacer()
                        }
                    }
                    .padding(8)
                }

                GroupBox("Host → Guest NAT & Port Forwarding (Localhost)") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Auto-forward Linux localhost ports to macOS localhost (WSL2-style)")
                                    .font(.body.weight(.semibold))
                                Text("Off by default: ports are NOT automatically exposed to macOS. Pick individual Linux 127.0.0.1 listening ports below or from the Menu Bar → Forwarded Ports. Ports that do not listen on 127.0.0.1 are hidden.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { vm.config.autoForwardLocalhostPorts },
                                set: { enabled in
                                    vm.config.autoForwardLocalhostPorts = enabled
                                    vm.saveConfig(banner: enabled
                                        ? "WSL2-style auto-forwarding enabled for Linux 127.0.0.1 ports."
                                        : "Opt-in mode active — select individual ports in the Menu Bar or Settings.")
                                }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                        }

                        Divider()

                        HStack {
                            Text("Detected Linux Localhost Ports (127.0.0.1 / 0.0.0.0 / ::1)")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if vm.linuxPorts.contains(where: { $0.isForwarded }) {
                                Button("Stop All") {
                                    vm.stopAllLinuxPorts()
                                }
                                .controlSize(.small)
                            }
                            Button(action: { vm.refreshLinuxPorts() }) {
                                Label(vm.portsRefreshBusy ? "Scanning…" : "Refresh", systemImage: "arrow.clockwise")
                            }
                            .controlSize(.small)
                            .disabled(vm.portsRefreshBusy || vm.status.vmState != .running)
                        }

                        if vm.status.vmState != .running {
                            Text("Start the Linux VM to detect listening 127.0.0.1 ports (for example, `python3 -m http.server 8000`).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else if vm.linuxPorts.isEmpty {
                            Text("No Linux services currently listening on 127.0.0.1 / localhost. Start a server in Linux and click Refresh (or open Menu Bar → Forwarded Ports).")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(vm.linuxPorts) { p in
                                    HStack(spacing: 10) {
                                        Image(systemName: p.isForwarded ? "arrow.left.arrow.right.circle.fill" : "network")
                                            .foregroundColor(p.isForwarded ? .green : .secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(":\(p.port)")
                                                    .font(.body.monospaced().weight(.semibold))
                                                Text(p.displayProcess)
                                                    .font(.body)
                                                Text(p.listenAddress)
                                                    .font(.caption2.monospaced())
                                                    .padding(.horizontal, 5)
                                                    .padding(.vertical, 1)
                                                    .background(Color.secondary.opacity(0.15))
                                                    .cornerRadius(4)
                                                if p.isForwarded {
                                                    Text(p.isAutoForwarded ? "Auto" : "Forwarded")
                                                        .font(.caption2.weight(.semibold))
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1)
                                                        .background(Color.green.opacity(0.2))
                                                        .foregroundColor(.green)
                                                        .cornerRadius(4)
                                                }
                                            }
                                            if p.isForwarded {
                                                let hostDisp = p.hostBindAddress == "0.0.0.0" ? "0.0.0.0:\(p.hostPort)" : "localhost:\(p.hostPort)"
                                                Text("macOS \(hostDisp) → Linux 127.0.0.1:\(p.port) (via VSOCK — VPN-proof)")
                                                    .font(.caption2)
                                                    .foregroundColor(.secondary)
                                            } else if let err = p.lastError, !err.isEmpty {
                                                Text(err)
                                                    .font(.caption2)
                                                    .foregroundColor(.orange)
                                            }
                                        }
                                        Spacer()
                                        Toggle("", isOn: Binding(
                                            get: { p.isForwarded },
                                            set: { _ in vm.toggleLinuxPort(p) }
                                        ))
                                        .toggleStyle(.switch)
                                        .labelsHidden()
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Persistent Custom NAT Port Rules (Optional)")
                                .font(.subheadline.weight(.semibold))
                            Text("Forward a fixed macOS port (localhost or LAN 0.0.0.0) to a Linux port — useful for privileged ports like :80 → localhost:8080 or LAN sharing.")
                                .font(.caption)
                                .foregroundColor(.secondary)

                            HStack(spacing: 8) {
                                Picker("", selection: $vm.newRuleHostBind) {
                                    Text("127.0.0.1 (Local)").tag("127.0.0.1")
                                    Text("0.0.0.0 (LAN)").tag("0.0.0.0")
                                }
                                .labelsHidden()
                                .frame(width: 135)

                                TextField("Host port", text: $vm.newRuleHostPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 85)

                                Text("→")
                                    .foregroundColor(.secondary)

                                TextField("Linux port", text: $vm.newRuleGuestPortText)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 85)

                                TextField("Label (optional)", text: $vm.newRuleName)
                                    .textFieldStyle(.roundedBorder)

                                Button("Add") {
                                    vm.addCustomPortRule()
                                }
                                .disabled(vm.newRuleHostPortText.trimmingCharacters(in: .whitespaces).isEmpty)
                            }

                            if !vm.config.customPortForwards.isEmpty {
                                VStack(spacing: 5) {
                                    ForEach($vm.config.customPortForwards) { $rule in
                                        let ruleID = rule.id
                                        let ruleErr = vm.delegate?.settingsCustomRuleError(for: ruleID)
                                        let ruleActive = vm.delegate?.settingsIsCustomRuleActive(ruleID) ?? false
                                        HStack(spacing: 8) {
                                            Image(systemName: ruleActive ? "checkmark.circle.fill" : "circle")
                                                .foregroundColor(ruleActive ? .green : .secondary)
                                                .font(.caption)
                                            VStack(alignment: .leading, spacing: 1) {
                                                HStack(spacing: 6) {
                                                    Text("\(rule.hostBind):\(rule.hostPort) → Linux :\(rule.guestPort)")
                                                        .font(.caption.monospaced().weight(.semibold))
                                                    if !rule.name.isEmpty {
                                                        Text("(\(rule.name))")
                                                            .font(.caption)
                                                            .foregroundColor(.secondary)
                                                    }
                                                }
                                                if let ruleErr, !ruleErr.isEmpty {
                                                    Text(ruleErr)
                                                        .font(.caption2)
                                                        .foregroundColor(.orange)
                                                }
                                            }
                                            Spacer()
                                            Toggle("", isOn: Binding(
                                                get: { rule.enabled },
                                                set: { v in
                                                    rule.enabled = v
                                                    vm.saveConfig(banner: v ? "Enabled NAT rule :\(rule.hostPort) → :\(rule.guestPort)" : "Disabled NAT rule :\(rule.hostPort)")
                                                }
                                            ))
                                            .toggleStyle(.switch)
                                            .labelsHidden()
                                            Button(role: .destructive) {
                                                vm.removeCustomPortRule(id: ruleID)
                                            } label: {
                                                Image(systemName: "trash")
                                            }
                                            .buttonStyle(.borderless)
                                        }
                                        .padding(.vertical, 2)
                                    }
                                }
                            }
                        }
                    }
                    .padding(8)
                }

                GroupBox("Architecture, Keyboard & Resources") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("x86_64 Execution Engine:")
                                .frame(width: 210, alignment: .leading)
                            Picker("", selection: $vm.config.x86Backend) {
                                Text("Auto (Apple Rosetta → QEMU fallback)").tag(MLTX86Backend.auto)
                                Text("Apple Rosetta for Linux").tag(MLTX86Backend.rosetta)
                                Text("QEMU User Emulation").tag(MLTX86Backend.qemu)
                            }
                            .labelsHidden()
                        }

                        HStack {
                            Text("Wayland GUI Keyboard Layout:")
                                .frame(width: 210, alignment: .leading)
                            Picker("", selection: $vm.config.keyboardLayout) {
                                Text("Auto — Mirror macOS Layout (e.g. AltGr WEur / Alt+a → ä)").tag(MLTKeyboardLayout.auto)
                                Text("DE (US) — Built-in AltGr Umlauts").tag(MLTKeyboardLayout.deUS)
                                Text("US").tag(MLTKeyboardLayout.us)
                                Text("DE").tag(MLTKeyboardLayout.de)
                            }
                            .labelsHidden()
                        }

                        Divider()

                        HStack {
                            Text("CPU Cores (next boot):")
                                .frame(width: 210, alignment: .leading)
                            Stepper("\(vm.config.cpuCount) cores", value: $vm.config.cpuCount, in: 1...16)
                        }

                        HStack {
                            Text("Max RAM (next boot):")
                                .frame(width: 210, alignment: .leading)
                            Stepper("\(vm.config.memoryMB) MB", value: $vm.config.memoryMB, in: 1024...16384, step: 512)
                        }

                        HStack {
                            Text("Min Balloon RAM (idle):")
                                .frame(width: 210, alignment: .leading)
                            Stepper("\(vm.config.minBalloonMemoryMB) MB", value: $vm.config.minBalloonMemoryMB, in: 256...2048, step: 128)
                        }
                    }
                    .padding(8)
                }

                GroupBox("Diagnostics & Config") {
                    HStack(spacing: 10) {
                        Button("Reveal Logs") {
                            try? MLTPaths.ensureDirectories()
                            NSWorkspace.shared.open(MLTPaths.logsDir)
                        }
                        Button("Open Config Folder") {
                            try? MLTPaths.ensureDirectories()
                            NSWorkspace.shared.open(MLTPaths.appSupportDir)
                        }
                        Spacer()
                        Button("Save Settings") {
                            vm.saveConfig()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(6)
                }

                Text("Note: You can switch between Ubuntu 26.04 LTS and Debian 13 or resize the virtual disk directly in the Storage & Reset tab. macOS Terminal.app is never modified, and iTerm2 always keeps native macOS as your default profile.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 4)
        }
        .onAppear {
            if vm.status.vmState == .running {
                vm.refreshLinuxPorts()
            }
        }
    }
}

// MARK: - Window Controller

public final class SettingsWindowController: NSObject, NSWindowDelegate {
    public private(set) var window: NSWindow?
    private let viewModel: SettingsViewModel
    public weak var delegate: SettingsWindowDelegate? {
        didSet { viewModel.delegate = delegate }
    }

    public init(config: MLTConfig, status: MLTStatusSnapshot, apps: [MLTDesktopApp]) {
        self.viewModel = SettingsViewModel(config: config, status: status, apps: apps)
        super.init()
    }

    public var isVisible: Bool {
        window?.isVisible == true
    }

    public func refresh() {
        DispatchQueue.main.async { [weak self] in
            self?.viewModel.refreshFromDelegate()
        }
    }

    public func showWindow(tab: Int? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let tab { self.viewModel.selectedTab = tab }
            self.viewModel.refreshFromDelegate()
            if self.viewModel.status.vmState == .running {
                self.viewModel.refreshLinuxPorts()
            }

            if self.window == nil {
                let rootView = MLTSettingsRootView(vm: self.viewModel)
                let hosting = NSHostingController(rootView: rootView)
                let win = NSWindow(contentViewController: hosting)
                win.title = "MacLinuxSubsystem Settings"
                win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                win.setContentSize(NSSize(width: 760, height: 630))
                win.minSize = NSSize(width: 740, height: 560)
                win.isReleasedWhenClosed = false
                win.delegate = self
                win.center()
                self.window = win
            }

            self.delegate?.settingsWindowDidOpen()
            NSApp.activate(ignoringOtherApps: true)
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    public func windowWillClose(_ notification: Notification) {
        delegate?.settingsWindowDidClose()
    }
}
