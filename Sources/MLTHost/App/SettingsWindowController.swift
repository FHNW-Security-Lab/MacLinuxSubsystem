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

    public weak var delegate: SettingsWindowDelegate?

    public init(config: MLTConfig, status: MLTStatusSnapshot, apps: [MLTDesktopApp]) {
        self.config = config
        self.status = status
        self.discoveredApps = apps
    }

    public func refreshFromDelegate() {
        guard let d = delegate else { return }
        self.config = d.settingsConfig()
        self.status = d.settingsSnapshot()
        self.discoveredApps = d.settingsDiscoveredApps()
        self.itermInstalled = ITermIntegration.isITermInstalled()
        self.macOSDefaultSameFolderActive = ITermIntegration.isMacOSDefaultProfileSameFolderEnabled()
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
                    Label("ARM64 Terminal", systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button {
                    vm.delegate?.settingsDidRequestOpenTerminal(arch: .x86_64)
                } label: {
                    Label("x86_64 Terminal", systemImage: "cpu")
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

                ITermSettingsTab(vm: vm)
                    .tabItem {
                        Label("iTerm2 & Tabs", systemImage: "rectangle.stack")
                    }
                    .tag(1)

                PowerSettingsTab(vm: vm)
                    .tabItem {
                        Label("Power & Battery", systemImage: "battery.100.bolt")
                    }
                    .tag(2)

                GeneralVMSettingsTab(vm: vm)
                    .tabItem {
                        Label("General & VM", systemImage: "cpu")
                    }
                    .tag(3)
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
        .frame(minWidth: 640, minHeight: 520)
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
                            Text("Linux arm64 Terminal & Linux x86_64 Terminal")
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
                    Text("Linux arm64 & x86_64 Terminal apps are enabled in /Applications by default. Installed Linux GUI apps are opt-in (default: none).")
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
                        Text("Linux arm64 Terminal.app")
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
                        Text("Linux x86_64 Terminal.app")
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

// MARK: - Tab 3: General, VM Resources, Keyboard & iTerm2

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
                        .disabled(vm.status.vmState == .running || vm.status.vmState == .starting)

                        Button("Pause") {
                            vm.delegate?.settingsDidRequestVMPause()
                            vm.showBanner("Pausing VM (0% CPU)...")
                        }
                        .disabled(vm.status.vmState != .running)

                        Button("Stop") {
                            vm.delegate?.settingsDidRequestVMStop()
                            vm.showBanner("Stopping VM...")
                        }
                        .disabled(vm.status.vmState == .stopped || vm.status.vmState == .notProvisioned)
                    }
                    .padding(6)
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

                Text("Note: Switch between Ubuntu 26.04 LTS and Debian 13 anytime via `mls init --distro debian-13 --force` (or `--distro ubuntu-26.04 --force`). macOS Terminal.app is never modified, and iTerm2 always keeps native macOS as your default profile.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(.top, 4)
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

    public func showWindow() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewModel.refreshFromDelegate()

            if self.window == nil {
                let rootView = MLTSettingsRootView(vm: self.viewModel)
                let hosting = NSHostingController(rootView: rootView)
                let win = NSWindow(contentViewController: hosting)
                win.title = "MacLinuxSubsystem Settings"
                win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
                win.setContentSize(NSSize(width: 680, height: 580))
                win.minSize = NSSize(width: 640, height: 520)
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
