import Foundation
import AppKit
import MLTShared

public protocol StatusBarActionsDelegate: AnyObject {
    func statusSnapshotForMenu() -> MLTStatusSnapshot
    func desktopAppsForMenu() -> [MLTDesktopApp]
    func linkedAppKeysForMenu() -> Set<String>
    func isITermSameFolderTabEnabledForMenu() -> Bool
    func isLaunchAtLoginEnabledForMenu() -> Bool
    func usbDevicesForMenu() -> [MLTUSBDeviceInfo]
    func didToggleUSBDevice(_ device: MLTUSBDeviceInfo)
    func didSelectDetachAllUSBDevices()
    func linuxPortsForMenu() -> [MLTLinuxPortInfo]
    func isAutoForwardPortsEnabledForMenu() -> Bool
    func didToggleLinuxPort(_ port: MLTLinuxPortInfo)
    func didSelectStopAllPortForwards()
    func didSelectOpenPortSettings()
    func didSelectOpenSettings()
    func didToggleLaunchAtLogin()
    func didSelectOpenTerminal(arch: MLTArch)
    func didSelectLaunchApp(_ app: MLTDesktopApp)
    func didToggleAppLink(_ app: MLTDesktopApp)
    func didSelectPowerMode(_ mode: MLTPowerMode)
    func didSelectPauseVM()
    func didSelectResumeVM()
    func didSelectStopVM()
    func didToggleITermSameFolderTab()
    func didSelectQuit()
}

/// Lightweight macOS Menu Bar UI (`NSStatusItem`) showing live VM & battery/power state,
/// 1-click ARM64 & x86_64 terminals, synced Linux GUI apps, and live Power Mode 1–3 switcher.
public final class StatusBarController: NSObject, NSMenuDelegate {
    public weak var delegate: StatusBarActionsDelegate?

    private let statusItem: NSStatusItem
    private let menu: NSMenu

    public override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.menu = NSMenu()
        super.init()

        self.menu.delegate = self
        self.statusItem.menu = self.menu
        updateIcon(vmState: .stopped, activeCount: 0)
    }

    public func refresh(snapshot: MLTStatusSnapshot) {
        updateIcon(vmState: snapshot.vmState, activeCount: snapshot.activePTYSessions + snapshot.activeGUIWindows)
    }

    private func updateIcon(vmState: MLTVMState, activeCount: Int) {
        guard let btn = statusItem.button else { return }
        let symbolName: String
        switch vmState {
        case .running:
            symbolName = activeCount > 0 ? "terminal.fill" : "terminal"
        case .paused:
            symbolName = "pause.circle"
        case .starting, .provisioning, .pausing, .suspending, .stopping:
            symbolName = "bolt.horizontal.circle"
        case .stopped, .notProvisioned:
            symbolName = "terminal"
        case .error:
            symbolName = "exclamationmark.triangle"
        }
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "MacLinuxSubsystem")
        img?.isTemplate = true
        btn.image = img
        btn.toolTip = "MacLinuxSubsystem — \(vmState.rawValue)"
    }

    // Rebuild menu freshly on open (zero work when menu is closed!)
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let delegate else { return }
        let snap = delegate.statusSnapshotForMenu()
        let apps = delegate.desktopAppsForMenu()

        // Status Header
        let stateLabel: String
        switch snap.vmState {
        case .running: stateLabel = "Running (\(snap.activePTYSessions) term, \(snap.activeGUIWindows) GUI)"
        case .paused: stateLabel = "Paused (0% CPU — Instant Wake)"
        case .stopped: stateLabel = "Stopped (0% CPU, 0 MB RAM)"
        case .notProvisioned: stateLabel = "Not Provisioned (Install in Settings)"
        default: stateLabel = snap.vmState.rawValue.capitalized
        }

        let header = NSMenuItem(title: "Linux VM: \(stateLabel)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let pwrSrc = snap.lowPowerMode ? "Low Power Mode" : (snap.onBattery ? "Battery" : "AC Power")
        let subInfo = NSMenuItem(
            title: "\(snap.distro.displayName)  •  x86: \(snap.x86BackendActive)  •  \(pwrSrc)",
            action: nil,
            keyEquivalent: ""
        )
        subInfo.isEnabled = false
        menu.addItem(subInfo)
        menu.addItem(.separator())

        // Terminals
        let armItem = NSMenuItem(title: "New LTerm(Arm)", action: #selector(openARM64Terminal), keyEquivalent: "1")
        armItem.target = self
        menu.addItem(armItem)

        let x86Item = NSMenuItem(title: "New LTerm(x86_64)", action: #selector(openX86Terminal), keyEquivalent: "2")
        x86Item.target = self
        menu.addItem(x86Item)

        // Linux GUI Apps submenu (launch directly + explicit opt-in linking to ~/Applications/Linux Apps)
        let linkedKeys = delegate.linkedAppKeysForMenu()
        let appsMenu = NSMenu()
        if apps.isEmpty {
            let none = NSMenuItem(title: "No Linux GUI apps detected yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            appsMenu.addItem(none)
        } else {
            let launchHeader = NSMenuItem(title: "Launch Directly", action: nil, keyEquivalent: "")
            launchHeader.isEnabled = false
            appsMenu.addItem(launchHeader)
            for app in apps {
                let title = app.arch == .x86_64 ? "\(app.name) (x86_64)" : app.name
                let item = NSMenuItem(title: title, action: #selector(launchAppItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = app
                appsMenu.addItem(item)
            }
        }
        appsMenu.addItem(.separator())

        // Opt-in Settings submenu: choose which Linux apps appear in ~/Applications/Linux Apps/
        let linkMenu = NSMenu()
        if apps.isEmpty {
            let empty = NSMenuItem(title: "Scan Linux apps first (VM must be running)", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            linkMenu.addItem(empty)
        } else {
            let hint = NSMenuItem(title: "Toggle apps to add/remove in /Applications/Linux Apps:", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            linkMenu.addItem(hint)
            linkMenu.addItem(.separator())
            for app in apps {
                let key = MLTConfig.appLinkKey(arch: app.arch, id: app.id)
                let title = app.arch == .x86_64 ? "\(app.name) (x86_64)" : app.name
                let toggleItem = NSMenuItem(title: title, action: #selector(toggleAppLinkItem(_:)), keyEquivalent: "")
                toggleItem.target = self
                toggleItem.representedObject = app
                toggleItem.state = linkedKeys.contains(key) ? .on : .off
                linkMenu.addItem(toggleItem)
            }
        }
        let linkRoot = NSMenuItem(title: "Link to /Applications/Linux Apps (\(linkedKeys.count))", action: nil, keyEquivalent: "")
        linkRoot.submenu = linkMenu
        appsMenu.addItem(linkRoot)

        let openFolder = NSMenuItem(title: "Open /Applications/Linux Apps", action: #selector(openAppsFolder), keyEquivalent: "")
        openFolder.target = self
        appsMenu.addItem(openFolder)

        let manageInSettings = NSMenuItem(title: "Manage Apps in Settings…", action: #selector(openSettings), keyEquivalent: "")
        manageInSettings.target = self
        appsMenu.addItem(manageInSettings)

        let appsRoot = NSMenuItem(title: "Linux GUI Apps (\(apps.count) installed, \(linkedKeys.count) linked)", action: nil, keyEquivalent: "")
        appsRoot.submenu = appsMenu
        menu.addItem(appsRoot)

        // USB Devices submenu — 1-click passthrough into Linux via Tray Icon!
        let usbDevices = delegate.usbDevicesForMenu()
        let attachedUSBCount = usbDevices.filter { $0.isAttached }.count
        let usbMenu = NSMenu()
        if usbDevices.isEmpty {
            let empty = NSMenuItem(title: "No external USB devices detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            usbMenu.addItem(empty)
        } else {
            let hint = NSMenuItem(title: "Click a USB device to share into Linux / detach back to macOS:", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            usbMenu.addItem(hint)
            usbMenu.addItem(.separator())
            for dev in usbDevices {
                let suffix = dev.isAttached ? " — Shared (Linux)" : " (\(dev.vidPidString))"
                let item = NSMenuItem(title: "\(dev.displayName)\(suffix)", action: #selector(toggleUSBItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = dev
                item.state = dev.isAttached ? .on : .off
                usbMenu.addItem(item)
            }
        }
        if attachedUSBCount > 0 {
            usbMenu.addItem(.separator())
            let detachAll = NSMenuItem(title: "Detach All USB Devices", action: #selector(detachAllUSB), keyEquivalent: "")
            detachAll.target = self
            usbMenu.addItem(detachAll)
        }

        let usbTitle = attachedUSBCount > 0
            ? "USB Devices (\(attachedUSBCount) shared / \(usbDevices.count))"
            : "USB Devices (\(usbDevices.count))"
        let usbRoot = NSMenuItem(title: usbTitle, action: nil, keyEquivalent: "")
        usbRoot.submenu = usbMenu
        menu.addItem(usbRoot)

        // Forwarded Ports submenu — 1-click opt-in localhost port forwarding (like USB Devices!)
        let linuxPorts = delegate.linuxPortsForMenu()
        let autoFwd = delegate.isAutoForwardPortsEnabledForMenu()
        let forwardedCount = linuxPorts.filter { $0.isForwarded }.count
        let portsMenu = NSMenu()
        if snap.vmState != .running {
            let hint = NSMenuItem(
                title: snap.vmState == .paused
                    ? "Linux VM is paused — resume to detect listening ports"
                    : "Start Linux VM to detect listening 127.0.0.1 ports",
                action: nil,
                keyEquivalent: ""
            )
            hint.isEnabled = false
            portsMenu.addItem(hint)
        } else if linuxPorts.isEmpty {
            let empty = NSMenuItem(title: "No Linux localhost (127.0.0.1) ports listening", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            portsMenu.addItem(empty)
        } else {
            let hint = NSMenuItem(title: "Click a Linux 127.0.0.1 port to forward to macOS localhost / stop:", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            portsMenu.addItem(hint)
            portsMenu.addItem(.separator())
            for p in linuxPorts {
                let hostLabel = p.hostBindAddress == "0.0.0.0" ? "0.0.0.0:\(p.hostPort)" : "localhost:\(p.hostPort)"
                let suffix = p.isForwarded
                    ? " → \(hostLabel)\(p.isAutoForwarded ? " (Auto)" : "")"
                    : " (\(p.listenAddress))"
                let item = NSMenuItem(
                    title: ":\(p.port) — \(p.displayProcess)\(suffix)",
                    action: #selector(togglePortItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = p
                item.state = p.isForwarded ? .on : .off
                portsMenu.addItem(item)
            }
        }
        if forwardedCount > 0 {
            portsMenu.addItem(.separator())
            let stopAll = NSMenuItem(title: "Stop All Port Forwards", action: #selector(stopAllPorts), keyEquivalent: "")
            stopAll.target = self
            portsMenu.addItem(stopAll)
        }
        portsMenu.addItem(.separator())
        let managePorts = NSMenuItem(
            title: autoFwd ? "Port & NAT Settings… (Auto-Forward ON)" : "Port & NAT Settings…",
            action: #selector(openPortSettings),
            keyEquivalent: ""
        )
        managePorts.target = self
        portsMenu.addItem(managePorts)

        let portsTitle: String
        if forwardedCount > 0 {
            portsTitle = autoFwd
                ? "Forwarded Ports (\(forwardedCount) active — Auto)"
                : "Forwarded Ports (\(forwardedCount) active / \(linuxPorts.count))"
        } else if !linuxPorts.isEmpty {
            portsTitle = "Forwarded Ports (0 / \(linuxPorts.count) listening)"
        } else {
            portsTitle = autoFwd ? "Forwarded Ports (Auto)" : "Forwarded Ports (0)"
        }
        let portsRoot = NSMenuItem(title: portsTitle, action: nil, keyEquivalent: "")
        portsRoot.submenu = portsMenu
        menu.addItem(portsRoot)

        menu.addItem(.separator())

        // Power Saving Mode Selector (Modes 1–3)
        let powerMenu = NSMenu()
        for mode in MLTPowerMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(selectPowerMode(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.state = (snap.powerMode == mode) ? .on : .off
            powerMenu.addItem(item)
        }
        let powerRoot = NSMenuItem(title: "Power Mode: \(snap.powerMode.name.capitalized) (\(snap.powerMode.rawValue))", action: nil, keyEquivalent: "")
        powerRoot.submenu = powerMenu
        menu.addItem(powerRoot)

        // Manual VM Controls
        if snap.vmState == .running {
            let pauseItem = NSMenuItem(title: "Pause VM Now (0% CPU)", action: #selector(pauseVM), keyEquivalent: "")
            pauseItem.target = self
            menu.addItem(pauseItem)
        } else if snap.vmState == .paused || snap.vmState == .stopped {
            let resumeItem = NSMenuItem(title: snap.vmState == .paused ? "Resume VM" : "Start VM", action: #selector(resumeVM), keyEquivalent: "")
            resumeItem.target = self
            menu.addItem(resumeItem)
        }
        if snap.vmState == .running || snap.vmState == .paused {
            let stopItem = NSMenuItem(title: "Stop VM (Free RAM)", action: #selector(stopVM), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let loginItem = NSMenuItem(
            title: "Start at macOS Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = delegate.isLaunchAtLoginEnabledForMenu() ? .on : .off
        menu.addItem(loginItem)

        let sameFolderItem = NSMenuItem(
            title: "iTerm2: New Tab in Same Folder (Linux & macOS)",
            action: #selector(toggleITermSameFolder),
            keyEquivalent: ""
        )
        sameFolderItem.target = self
        sameFolderItem.state = delegate.isITermSameFolderTabEnabledForMenu() ? .on : .off
        menu.addItem(sameFolderItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit MacLinuxSubsystem", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func openSettings() { delegate?.didSelectOpenSettings() }
    @objc private func openARM64Terminal() { delegate?.didSelectOpenTerminal(arch: .arm64) }
    @objc private func openX86Terminal() { delegate?.didSelectOpenTerminal(arch: .x86_64) }

    @objc private func launchAppItem(_ sender: NSMenuItem) {
        if let app = sender.representedObject as? MLTDesktopApp {
            delegate?.didSelectLaunchApp(app)
        }
    }

    @objc private func toggleAppLinkItem(_ sender: NSMenuItem) {
        if let app = sender.representedObject as? MLTDesktopApp {
            delegate?.didToggleAppLink(app)
        }
    }

    @objc private func toggleUSBItem(_ sender: NSMenuItem) {
        if let dev = sender.representedObject as? MLTUSBDeviceInfo {
            delegate?.didToggleUSBDevice(dev)
        }
    }

    @objc private func detachAllUSB() { delegate?.didSelectDetachAllUSBDevices() }

    @objc private func togglePortItem(_ sender: NSMenuItem) {
        if let port = sender.representedObject as? MLTLinuxPortInfo {
            delegate?.didToggleLinuxPort(port)
        }
    }

    @objc private func stopAllPorts() { delegate?.didSelectStopAllPortForwards() }
    @objc private func openPortSettings() { delegate?.didSelectOpenPortSettings() }

    @objc private func selectPowerMode(_ sender: NSMenuItem) {
        if let mode = MLTPowerMode(rawValue: sender.tag) {
            delegate?.didSelectPowerMode(mode)
        }
    }

    @objc private func pauseVM() { delegate?.didSelectPauseVM() }
    @objc private func resumeVM() { delegate?.didSelectResumeVM() }
    @objc private func stopVM() { delegate?.didSelectStopVM() }
    @objc private func toggleLaunchAtLogin() { delegate?.didToggleLaunchAtLogin() }
    @objc private func toggleITermSameFolder() { delegate?.didToggleITermSameFolderTab() }
    @objc private func quitApp() { delegate?.didSelectQuit() }

    @objc private func openAppsFolder() {
        try? FileManager.default.createDirectory(at: MLTPaths.linuxAppsDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(MLTPaths.linuxAppsDir)
    }
}
