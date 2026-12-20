import Foundation
import Virtualization
import MLTShared

public enum VMManagerError: Error, LocalizedError {
    case notProvisioned
    case notRunning
    case invalidState(MLTVMState)
    case vsockUnavailable
    case timeout(String)
    case underlying(Error)

    public var errorDescription: String? {
        switch self {
        case .notProvisioned: return "Linux VM is not provisioned yet. Run `mlt init` first."
        case .notRunning: return "Linux VM is not running."
        case .invalidState(let s): return "Invalid VM state for operation: \(s.rawValue)"
        case .vsockUnavailable: return "Virtio-VSOCK device unavailable."
        case .timeout(let msg): return "VM operation timed out: \(msg)"
        case .underlying(let e): return e.localizedDescription
        }
    }
}

public protocol VMManagerDelegate: AnyObject {
    func vmManager(_ manager: VMManager, didChangeState state: MLTVMState)
    func vmManager(_ manager: VMManager, didReceiveDesktopApps apps: [MLTDesktopApp])
    func vmManager(_ manager: VMManager, didAcceptWaylandConnection connection: VZVirtioSocketConnection)
}

/// Manages the headless Apple Virtualization.framework Linux VM, Virtio-VSOCK channels,
/// Rosetta for Linux share, VirtioFS home mount, Memory Ballooning, and pause/suspend/resume lifecycle.
public final class VMManager: NSObject, VZVirtualMachineDelegate, VZVirtioSocketListenerDelegate, @unchecked Sendable {
    public weak var delegate: VMManagerDelegate?
    public let networkProxy = HostNetworkProxy()
    public let portForwardManager = HostPortForwardManager()
    public let usbManager = HostUSBManager()
    public let zshSyncManager = ZshSyncManager()

    private let vmQueue = DispatchQueue(label: "dev.maclinuxterminal.vm-queue")
    private let stateLock = NSLock()

    private var config: MLTConfig
    private var vm: VZVirtualMachine?
    private var consoleLogHandle: FileHandle?
    private var consolePipe: Pipe?
    private var waylandListener: VZVirtioSocketListener?
    private var dnsListener: VZVirtioSocketListener?
    private var tcpTunnelListener: VZVirtioSocketListener?
    private var usbIPListener: VZVirtioSocketListener?
    private var controlConnection: VZVirtioSocketConnection?
    private let controlWriteLock = NSLock()

    private var _state: MLTVMState = .stopped
    private var _rosettaAttached: Bool = false
    private var _rosettaGuestActive: Bool = false
    private var _x86BackendActive: String = "none"
    private var _guestReady: Bool = false
    private var _lastError: String?

    private var readyWaiters: [(Result<Void, Error>) -> Void] = []
    private var stopWaiters: [(Result<Void, Error>) -> Void] = []
    private var resizeFSWaiters: [(Result<String, Error>) -> Void] = []
    private let resizeFSLock = NSLock()
    private var usbAttachWaiters: [UInt32: (Result<Int, Error>) -> Void] = [:]
    private let usbAttachLock = NSLock()
    private var portScanWaiters: [([MLTLinuxPortInfo]) -> Void] = []
    private let portScanLock = NSLock()
    private var isBootInProgress: Bool = false

    public var state: MLTVMState {
        stateLock.withLock { _state }
    }

    public var rosettaActive: Bool {
        stateLock.withLock { _rosettaGuestActive || _rosettaAttached }
    }

    public var x86BackendActive: String {
        stateLock.withLock { _x86BackendActive }
    }

    public var guestReady: Bool {
        stateLock.withLock { _guestReady }
    }

    public var lastError: String? {
        stateLock.withLock { _lastError }
    }

    public init(config: MLTConfig) {
        self.config = config
        super.init()
        if !Provisioner.isProvisioned() {
            setState(.notProvisioned)
        } else {
            setState(.stopped)
        }
        networkProxy.onNetworkChanged = { [weak self] _ in
            guard let self else { return }
            if self.state == .running && self.guestReady {
                self.syncGuestNetwork()
            }
            DispatchQueue.main.async {
                self.delegate?.vmManager(self, didChangeState: self.state)
            }
        }
        networkProxy.startMonitoring()

        usbManager.onDevicesChanged = { [weak self] _ in
            guard let self else { return }
            DispatchQueue.main.async {
                self.delegate?.vmManager(self, didChangeState: self.state)
            }
        }
        usbManager.startMonitoring()

        portForwardManager.dialGuestVSOCK = { [weak self] in
            guard let self else { throw VMManagerError.vsockUnavailable }
            return try self.connectVSOCKSync(port: MLTVSOCKPort.portForward)
        }
        portForwardManager.onPortsChanged = { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async {
                self.delegate?.vmManager(self, didChangeState: self.state)
            }
        }
        portForwardManager.onWatchNeedChanged = { [weak self] needed in
            guard let self else { return }
            if self.state == .running && self.guestReady {
                self.sendControlMessage(MLTGuestControlMsg(type: "set_port_watch", autoForwardPorts: needed))
            }
        }
        portForwardManager.updateConfig(
            autoForward: config.autoForwardLocalhostPorts,
            customRules: config.customPortForwards,
            vmProvisioned: Provisioner.isProvisioned()
        )
    }

    public func updateConfig(_ newConfig: MLTConfig) {
        let (vpnChanged, sharesChanged, zshChanged, portsChanged): (Bool, Bool, Bool, Bool) = stateLock.withLock {
            let v = self.config.vpnHostNetworking != newConfig.vpnHostNetworking
            let s = self.config.shareMacHome != newConfig.shareMacHome
                || self.config.shareMacHomeReadOnly != newConfig.shareMacHomeReadOnly
                || self.config.sharedFolders != newConfig.sharedFolders
            let z = self.config.defaultShell != newConfig.defaultShell
                || self.config.syncZshFromMac != newConfig.syncZshFromMac
            let p = self.config.autoForwardLocalhostPorts != newConfig.autoForwardLocalhostPorts
                || self.config.customPortForwards != newConfig.customPortForwards
            self.config = newConfig
            return (v, s, z, p)
        }
        if sharesChanged {
            updateDirectorySharesLive(for: newConfig)
        }
        if portsChanged {
            portForwardManager.updateConfig(
                autoForward: newConfig.autoForwardLocalhostPorts,
                customRules: newConfig.customPortForwards,
                vmProvisioned: Provisioner.isProvisioned()
            )
        }
        if (vpnChanged || portsChanged) && state == .running && guestReady {
            syncGuestNetwork()
        }
        if zshChanged && state == .running && guestReady {
            syncGuestZsh(force: false)
        }
    }

    public func setProvisioningState(_ active: Bool) {
        if active {
            setState(.provisioning)
        } else {
            setState(Provisioner.isProvisioned() ? .stopped : .notProvisioned)
        }
    }

    public func refreshProvisionedState() {
        let provisioned = Provisioner.isProvisioned()
        let cur = state
        if provisioned && cur == .notProvisioned {
            setState(.stopped)
        } else if !provisioned && (cur == .stopped || cur == .error) {
            setState(.notProvisioned)
        }
    }

    private func setState(_ newState: MLTVMState, error: String? = nil) {
        stateLock.withLock {
            _state = newState
            if let error { _lastError = error }
            if newState == .stopped || newState == .notProvisioned {
                _guestReady = false
            }
        }
        MLTLogger.shared.log("VM state -> \(newState.rawValue)\(error.map { " (\($0))" } ?? "")")
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.vmManager(self, didChangeState: newState)
        }
    }

    // MARK: - Build VZVirtualMachineConfiguration

    private func buildConfiguration() throws -> (VZVirtualMachineConfiguration, Bool) {
        try MLTPaths.ensureDirectories()
        try? Provisioner.syncRuntimeGuestBinary()

        guard Provisioner.isProvisioned() else {
            throw VMManagerError.notProvisioned
        }

        let cfg = stateLock.withLock { self.config }
        let vmConfig = VZVirtualMachineConfiguration()

        // Persist a stable VZGenericMachineIdentifier so Mode 1 Suspend-to-Disk restore succeeds!
        let platform = VZGenericPlatformConfiguration()
        if let idData = try? Data(contentsOf: MLTPaths.vmMachineID),
           let savedID = VZGenericMachineIdentifier(dataRepresentation: idData) {
            platform.machineIdentifier = savedID
        } else {
            let newID = VZGenericMachineIdentifier()
            try? newID.dataRepresentation.write(to: MLTPaths.vmMachineID, options: .atomic)
            platform.machineIdentifier = newID
        }
        vmConfig.platform = platform

        vmConfig.cpuCount = max(
            VZVirtualMachineConfiguration.minimumAllowedCPUCount,
            min(cfg.cpuCount, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
        )
        let ramBytes = UInt64(cfg.memoryMB) * 1024 * 1024
        vmConfig.memorySize = max(
            VZVirtualMachineConfiguration.minimumAllowedMemorySize,
            min(ramBytes, VZVirtualMachineConfiguration.maximumAllowedMemorySize)
        )

        let bootLoader = VZLinuxBootLoader(kernelURL: MLTPaths.vmKernel)
        bootLoader.initialRamdiskURL = MLTPaths.vmInitrd
        // Tickless idle (nohz=on) for macOS battery friendliness
        bootLoader.commandLine = "console=hvc0 root=/dev/vda rw nohz=on quiet"
        vmConfig.bootLoader = bootLoader

        // Disk (64 GB APFS sparse ext4)
        let diskAttachment = try VZDiskImageStorageDeviceAttachment(url: MLTPaths.vmDisk, readOnly: false)
        vmConfig.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: diskAttachment)]

        // NAT networking
        let netConfig = VZVirtioNetworkDeviceConfiguration()
        netConfig.attachment = VZNATNetworkDeviceAttachment()
        vmConfig.networkDevices = [netConfig]

        // VirtioFS shares: macOS Home, Custom Shared Folders (live-updatable!), Runtime (mlt-guestd + zsh-sync), and Rosetta
        var shares: [VZDirectorySharingDeviceConfiguration] = []

        let homeFS = VZVirtioFileSystemDeviceConfiguration(tag: "mlt_mac_home")
        homeFS.share = Self.buildHomeDirectoryShare(cfg: cfg)
        shares.append(homeFS)

        let customFS = VZVirtioFileSystemDeviceConfiguration(tag: "mlt_shares")
        customFS.share = Self.buildCustomDirectoryShare(cfg: cfg)
        shares.append(customFS)

        let runtimeFS = VZVirtioFileSystemDeviceConfiguration(tag: "mlt_runtime")
        runtimeFS.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: MLTPaths.runtimeDir, readOnly: true))
        shares.append(runtimeFS)

        var rosettaAttached = false
        if cfg.x86Backend != .qemu && VZLinuxRosettaDirectoryShare.availability == .installed {
            do {
                let rosettaShare = try VZLinuxRosettaDirectoryShare()
                // Enable ahead-of-time translation caching for snappy x86_64 performance & less CPU work
                try? rosettaShare.setCachingOptions(.abstractSocket("rosetta"))
                let rosettaFS = VZVirtioFileSystemDeviceConfiguration(tag: "mlt_rosetta")
                rosettaFS.share = rosettaShare
                shares.append(rosettaFS)
                rosettaAttached = true
            } catch {
                MLTLogger.shared.log("Rosetta share unavailable, will use QEMU fallback: \(error)", level: "WARN")
            }
        }
        vmConfig.directorySharingDevices = shares

        // Virtio-VSOCK for zero-overhead Control, PTY, and native Wayland streams
        vmConfig.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        // Virtio Memory Balloon for dynamic RAM reclamation
        vmConfig.memoryBalloonDevices = [VZVirtioTraditionalMemoryBalloonDeviceConfiguration()]

        // Virtio Entropy
        vmConfig.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        // Console log pipe
        let pipe = Pipe()
        self.consolePipe = pipe
        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        serial.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil,
            fileHandleForWriting: pipe.fileHandleForWriting
        )
        vmConfig.serialPorts = [serial]

        try vmConfig.validate()
        return (vmConfig, rosettaAttached)
    }

    private func attachConsoleLogger() {
        guard let pipe = self.consolePipe else { return }
        if !FileManager.default.fileExists(atPath: MLTPaths.consoleLogFile.path) {
            FileManager.default.createFile(atPath: MLTPaths.consoleLogFile.path, contents: nil)
        }
        let fh = try? FileHandle(forWritingTo: MLTPaths.consoleLogFile)
        fh?.seekToEndOfFile()
        self.consoleLogHandle = fh
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            self?.consoleLogHandle?.write(data)
        }
    }

    private func setupVSOCKListeners(on vm: VZVirtualMachine) {
        guard let socketDevice = vm.socketDevices.first as? VZVirtioSocketDevice else { return }

        let wl = VZVirtioSocketListener()
        wl.delegate = self
        self.waylandListener = wl
        socketDevice.setSocketListener(wl, forPort: MLTVSOCKPort.wayland)

        let dns = VZVirtioSocketListener()
        dns.delegate = self
        self.dnsListener = dns
        socketDevice.setSocketListener(dns, forPort: MLTVSOCKPort.dns)

        let tcp = VZVirtioSocketListener()
        tcp.delegate = self
        self.tcpTunnelListener = tcp
        socketDevice.setSocketListener(tcp, forPort: MLTVSOCKPort.tcpTunnel)

        let usb = VZVirtioSocketListener()
        usb.delegate = self
        self.usbIPListener = usb
        socketDevice.setSocketListener(usb, forPort: MLTVSOCKPort.usbIP)
    }

    // MARK: - Live-Updatable VirtioFS Directory Shares

    private static func buildHomeDirectoryShare(cfg: MLTConfig) -> VZDirectoryShare {
        if cfg.shareMacHome {
            return VZSingleDirectoryShare(directory: VZSharedDirectory(url: MLTPaths.homeDirectory, readOnly: cfg.shareMacHomeReadOnly))
        }
        return VZMultipleDirectoryShare()
    }

    private static func buildCustomDirectoryShare(cfg: MLTConfig) -> VZMultipleDirectoryShare {
        var dirs: [String: VZSharedDirectory] = [:]
        let fm = FileManager.default
        for folder in cfg.sharedFolders where folder.enabled {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.hostPath, isDirectory: &isDir), isDir.boolValue else { continue }
            guard let clean = VZMultipleDirectoryShare.canonicalizedName(from: folder.name), !clean.isEmpty else { continue }
            dirs[clean] = VZSharedDirectory(url: URL(fileURLWithPath: folder.hostPath), readOnly: folder.readOnly)
        }
        return VZMultipleDirectoryShare(directories: dirs)
    }

    public func updateDirectorySharesLive(for cfg: MLTConfig) {
        vmQueue.async { [weak self] in
            guard let self, let vm = self.vm else { return }
            for dev in vm.directorySharingDevices {
                guard let fs = dev as? VZVirtioFileSystemDevice else { continue }
                if fs.tag == "mlt_mac_home" {
                    fs.share = Self.buildHomeDirectoryShare(cfg: cfg)
                } else if fs.tag == "mlt_shares" {
                    fs.share = Self.buildCustomDirectoryShare(cfg: cfg)
                }
            }
            if self.state == .running && self.guestReady {
                self.sendControlMessage(MLTGuestControlMsg(type: "set_shares", shareMacHome: cfg.shareMacHome))
            }
            MLTLogger.shared.log("Updated VirtioFS file shares live (macHome=\(cfg.shareMacHome) ro=\(cfg.shareMacHomeReadOnly), customFolders=\(cfg.sharedFolders.filter { $0.enabled }.count))")
        }
    }

    // MARK: - Lifecycle: Start / Wake / Pause / Suspend / Stop

    /// Ensures the VM is running and guest daemon is reachable over VSOCK.
    /// Safe to call concurrently from multiple terminals/apps; wakes a paused VM in <100ms.
    public func ensureRunning(timeoutSeconds: TimeInterval = 45, completion: @escaping (Result<Void, Error>) -> Void) {
        vmQueue.async { [weak self] in
            guard let self else { return }

            let cur = self.state
            if cur == .provisioning {
                completion(.failure(VMManagerError.invalidState(.provisioning)))
                return
            }
            if cur == .notProvisioned {
                if Provisioner.isProvisioned() {
                    self.setState(.stopped)
                } else {
                    completion(.failure(VMManagerError.notProvisioned))
                    return
                }
            }

            // Already running and guest daemon ready!
            if self.state == .running && self.guestReady {
                self.setBalloonTargetMemoryMB(self.config.memoryMB)
                completion(.success(()))
                return
            }

            // Paused -> fast resume (<100ms)
            if self.state == .paused, let vm = self.vm, vm.canResume {
                self.setState(.starting)
                vm.resume { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success:
                        self.setState(.running)
                        self.setBalloonTargetMemoryMB(self.config.memoryMB)
                        self.syncGuestClock()
                        self.syncGuestNetwork()
                        self.syncGuestZsh(force: false)
                        self.finishReadyWaiters(.success(()))
                        completion(.success(()))
                    case .failure(let err):
                        self.setState(.error, error: err.localizedDescription)
                        completion(.failure(VMManagerError.underlying(err)))
                    }
                }
                return
            }

            // Boot already in flight -> coalesce waiter
            if self.isBootInProgress || self.state == .starting {
                self.readyWaiters.append(completion)
                return
            }

            // Cold start (or restore from saved state)
            self.isBootInProgress = true
            self.readyWaiters.append(completion)
            self.setState(.starting)

            do {
                let (vmConfig, rosettaAttached) = try self.buildConfiguration()
                self.stateLock.withLock {
                    self._rosettaAttached = rosettaAttached
                    self._guestReady = false
                }
                let newVM = VZVirtualMachine(configuration: vmConfig, queue: self.vmQueue)
                newVM.delegate = self
                self.vm = newVM
                self.attachConsoleLogger()
                self.setupVSOCKListeners(on: newVM)

                let savedStateURL = MLTPaths.vmSavedState
                let hasSavedState = FileManager.default.fileExists(atPath: savedStateURL.path)

                let startNormal = { [weak self] in
                    guard let self, let vm = self.vm else { return }
                    vm.start { result in
                        switch result {
                        case .success:
                            self.setState(.running)
                            self.waitForGuestControlReady(timeoutSeconds: timeoutSeconds)
                        case .failure(let err):
                            self.isBootInProgress = false
                            self.setState(.error, error: err.localizedDescription)
                            self.finishReadyWaiters(.failure(VMManagerError.underlying(err)))
                        }
                    }
                }

                if hasSavedState {
                    MLTLogger.shared.log("Attempting fast restore from saved VM state...")
                    newVM.restoreMachineStateFrom(url: savedStateURL) { [weak self] restoreErr in
                        guard let self else { return }
                        try? FileManager.default.removeItem(at: savedStateURL)
                        if let restoreErr {
                            MLTLogger.shared.log("Restore failed (\(restoreErr.localizedDescription)), falling back to clean boot", level: "WARN")
                            startNormal()
                            return
                        }
                        newVM.resume { resumeResult in
                            switch resumeResult {
                            case .success:
                                self.setState(.running)
                                self.waitForGuestControlReady(timeoutSeconds: 15)
                            case .failure(let err):
                                MLTLogger.shared.log("Resume after restore failed (\(err)), falling back to clean boot", level: "WARN")
                                startNormal()
                            }
                        }
                    }
                } else {
                    startNormal()
                }
            } catch {
                self.isBootInProgress = false
                self.setState(.error, error: error.localizedDescription)
                self.finishReadyWaiters(.failure(error))
            }
        }
    }

    private func finishReadyWaiters(_ result: Result<Void, Error>) {
        let waiters = readyWaiters
        readyWaiters.removeAll()
        isBootInProgress = false
        for w in waiters {
            w(result)
        }
    }

    /// Synchronous convenience wrapper for IPC handlers on background queues.
    public func ensureRunningSync(timeoutSeconds: TimeInterval = 45) throws {
        let sem = DispatchSemaphore(value: 0)
        var out: Result<Void, Error> = .failure(VMManagerError.timeout("ensureRunningSync"))
        ensureRunning(timeoutSeconds: timeoutSeconds) { res in
            out = res
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeoutSeconds + 5) == .timedOut {
            throw VMManagerError.timeout("VM boot exceeded \(Int(timeoutSeconds))s")
        }
        try out.get()
    }

    /// Freezes VM execution immediately -> 0.0% CPU usage on macOS!
    public func pauseVM(reason: String, completion: ((Result<Void, Error>) -> Void)? = nil) {
        vmQueue.async { [weak self] in
            guard let self else { return }
            guard self.state == .running, let vm = self.vm, vm.canPause else {
                completion?(.success(()))
                return
            }
            MLTLogger.shared.log("Pausing VM (\(reason)) -> 0% CPU")
            self.setState(.pausing)
            // Hint guest balloon to give back unused memory before pausing
            self.setBalloonTargetMemoryMB(self.config.minBalloonMemoryMB)
            vm.pause { result in
                switch result {
                case .success:
                    self.setState(.paused)
                    completion?(.success(()))
                case .failure(let err):
                    MLTLogger.shared.log("Pause failed: \(err)", level: "WARN")
                    self.setState(.running)
                    completion?(.failure(err))
                }
            }
        }
    }

    /// Saves paused VM state to disk (if enabled) and stops VM to release 100% of RAM back to macOS.
    public func suspendOrStopToReclaimRAM(reason: String, completion: ((Result<Void, Error>) -> Void)? = nil) {
        vmQueue.async { [weak self] in
            guard let self else { return }
            self.detachAllUSBDevices()
            let useSaveState = self.stateLock.withLock { self.config.suspendToDiskOnStop }
            guard let vm = self.vm else {
                self.setState(.stopped)
                completion?(.success(()))
                return
            }

            if !useSaveState {
                self.gracefulStopInternal(reason: reason, completion: completion)
                return
            }

            let saveAndStop = { [weak self] in
                guard let self, let vm = self.vm else { return }
                self.setState(.suspending)
                let saveURL = MLTPaths.vmSavedState
                try? FileManager.default.removeItem(at: saveURL)
                MLTLogger.shared.log("Saving VM state to disk (\(reason)) to release RAM...")
                vm.saveMachineStateTo(url: saveURL) { err in
                    if let err {
                        MLTLogger.shared.log("saveMachineState failed (\(err.localizedDescription)), doing clean shutdown instead", level: "WARN")
                        try? FileManager.default.removeItem(at: saveURL)
                        vm.resume { _ in
                            self.gracefulStopInternal(reason: reason, completion: completion)
                        }
                        return
                    }
                    self.teardownControlConnection()
                    vm.stop { _ in
                        self.cleanupStoppedVM()
                        self.setState(.stopped)
                        MLTLogger.shared.log("VM suspended to disk and stopped (0% CPU, 0 MB RAM).")
                        completion?(.success(()))
                    }
                }
            }

            if self.state == .paused {
                saveAndStop()
            } else if self.state == .running && vm.canPause {
                self.setState(.pausing)
                vm.pause { result in
                    switch result {
                    case .success:
                        self.setState(.paused)
                        saveAndStop()
                    case .failure:
                        self.gracefulStopInternal(reason: reason, completion: completion)
                    }
                }
            } else {
                completion?(.success(()))
            }
        }
    }

    public func gracefulStop(reason: String, completion: ((Result<Void, Error>) -> Void)? = nil) {
        vmQueue.async { [weak self] in
            self?.gracefulStopInternal(reason: reason, completion: completion)
        }
    }

    public func stopSync(reason: String, timeoutSeconds: TimeInterval = 10) {
        let sem = DispatchSemaphore(value: 0)
        gracefulStop(reason: reason) { _ in
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + timeoutSeconds)
    }

    private func finishStopWaiters(_ result: Result<Void, Error>) {
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for w in waiters {
            w(result)
        }
    }

    private func gracefulStopInternal(reason: String, completion: ((Result<Void, Error>) -> Void)? = nil) {
        try? FileManager.default.removeItem(at: MLTPaths.vmSavedState)
        guard let vm = self.vm else {
            self.setState(Provisioner.isProvisioned() ? .stopped : .notProvisioned)
            completion?(.success(()))
            self.finishStopWaiters(.success(()))
            return
        }
        let cur = self.state
        if cur == .stopped || cur == .notProvisioned {
            completion?(.success(()))
            self.finishStopWaiters(.success(()))
            return
        }

        if let completion {
            stopWaiters.append(completion)
        }
        if cur == .stopping {
            return
        }

        MLTLogger.shared.log("Shutting down VM cleanly (\(reason))...")
        self.setState(.stopping)

        let doStop = { [weak self] in
            guard let self, let vm = self.vm else {
                self?.finishStopWaiters(.success(()))
                return
            }
            // Ask guest daemon to sync & poweroff, plus send ACPI power button via requestStop
            self.sendControlMessage(MLTGuestControlMsg(type: "shutdown"))
            try? vm.requestStop()

            // Wait up to 6 seconds for clean exit, then force stop
            self.vmQueue.asyncAfter(deadline: .now() + 6.0) { [weak self] in
                guard let self, let activeVM = self.vm, activeVM === vm, self.state == .stopping else { return }
                MLTLogger.shared.log("Guest did not stop within 6s, forcing stop", level: "WARN")
                activeVM.stop { _ in
                    self.cleanupStoppedVM()
                    self.setState(Provisioner.isProvisioned() ? .stopped : .notProvisioned)
                    self.finishStopWaiters(.success(()))
                }
            }
        }

        if cur == .paused && vm.canResume {
            vm.resume { _ in
                doStop()
            }
        } else {
            doStop()
        }
    }

    private func cleanupStoppedVM() {
        teardownControlConnection()
        consolePipe?.fileHandleForReading.readabilityHandler = nil
        try? consoleLogHandle?.close()
        consoleLogHandle = nil
        consolePipe = nil
        waylandListener = nil
        dnsListener = nil
        tcpTunnelListener = nil
        usbIPListener = nil
        vm = nil
        usbManager.detachAllLocalSessions()
        portForwardManager.handleVMStopped()
    }

    public func setBalloonTargetMemoryMB(_ mb: Int) {
        vmQueue.async { [weak self] in
            guard let self, let vm = self.vm else { return }
            guard let balloon = vm.memoryBalloonDevices.first as? VZVirtioTraditionalMemoryBalloonDevice else { return }
            let clamped = max(256, min(mb, self.config.memoryMB))
            balloon.targetVirtualMachineMemorySize = UInt64(clamped) * 1024 * 1024
        }
    }

    // MARK: - Control VSOCK Channel (Port 5000)

    private func waitForGuestControlReady(timeoutSeconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        attemptControlConnect(deadline: deadline)
    }

    private func attemptControlConnect(deadline: Date) {
        guard let vm = self.vm, self.state == .running else {
            finishReadyWaiters(.failure(VMManagerError.notRunning))
            return
        }
        guard let sockDev = vm.socketDevices.first as? VZVirtioSocketDevice else {
            finishReadyWaiters(.failure(VMManagerError.vsockUnavailable))
            return
        }

        sockDev.connect(toPort: MLTVSOCKPort.control) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let conn):
                MLTLogger.shared.log("Connected to guest control VSOCK (port \(MLTVSOCKPort.control))")
                self.controlConnection = conn
                self.startControlReadLoop(connection: conn)
                self.syncGuestClock()
                self.syncGuestNetwork()
                let shareHome = self.stateLock.withLock { self.config.shareMacHome }
                self.sendControlMessage(MLTGuestControlMsg(type: "set_shares", shareMacHome: shareHome))
                self.sendControlMessage(MLTGuestControlMsg(type: "hello"))
                self.sendControlMessage(MLTGuestControlMsg(type: "sync_apps"))
            case .failure:
                if Date() < deadline && self.state == .running {
                    self.vmQueue.asyncAfter(deadline: .now() + 0.25) {
                        self.attemptControlConnect(deadline: deadline)
                    }
                } else {
                    MLTLogger.shared.log("Timed out waiting for mlt-guestd on VSOCK port \(MLTVSOCKPort.control)", level: "ERROR")
                    let failedVM = self.vm
                    self.cleanupStoppedVM()
                    let finishFailure = {
                        self.setState(.stopped, error: "Guest daemon timed out on VSOCK port 5000")
                        self.finishReadyWaiters(.failure(VMManagerError.timeout("Guest daemon did not respond on VSOCK port 5000")))
                    }
                    if let failedVM {
                        failedVM.stop { _ in finishFailure() }
                    } else {
                        finishFailure()
                    }
                }
            }
        }
    }

    private func teardownControlConnection() {
        controlWriteLock.withLock {
            controlConnection?.close()
            controlConnection = nil
        }
        stateLock.withLock { _guestReady = false }
    }

    private func startControlReadLoop(connection: VZVirtioSocketConnection) {
        let fd = connection.fileDescriptor
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Keep `connection` retained for the duration of the loop!
            withExtendedLifetime(connection) {
                while true {
                    do {
                        let msg = try MLTFraming.readJSON(fd: fd, as: MLTGuestControlMsg.self)
                        self?.handleGuestControlMessage(msg)
                    } catch {
                        MLTLogger.shared.log("Guest control stream closed: \(error.localizedDescription)")
                        self?.stateLock.withLock { self?._guestReady = false }
                        break
                    }
                }
            }
        }
    }

    private func handleGuestControlMessage(_ msg: MLTGuestControlMsg) {
        switch msg.type {
        case "hello_ack":
            stateLock.withLock {
                _guestReady = true
                if let r = msg.rosettaActive { _rosettaGuestActive = r }
                if let b = msg.x86Backend { _x86BackendActive = b }
            }
            portForwardManager.updateNetworkAddresses(guestIP: msg.guestIP, hostGatewayIP: msg.hostGatewayIP)
            MLTLogger.shared.log("Guest ready: x86_backend=\(msg.x86Backend ?? "?"), rosetta=\(msg.rosettaActive ?? false), ip=\(msg.guestIP ?? "pending")")
            self.syncGuestZsh(force: false)
            if (msg.guestIP ?? "").isEmpty {
                vmQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                    guard let self, self.state == .running && self.guestReady else { return }
                    self.sendControlMessage(MLTGuestControlMsg(type: "ports_scan"))
                }
            }
            vmQueue.async { [weak self] in
                self?.finishReadyWaiters(.success(()))
            }
        case "ports_list":
            let rawPorts = msg.ports ?? []
            portForwardManager.updateDiscoveredPorts(rawPorts, guestIP: msg.guestIP, hostGatewayIP: msg.hostGatewayIP)
            let merged = portForwardManager.currentPorts()
            let waiters = portScanLock.withLock { () -> [([MLTLinuxPortInfo]) -> Void] in
                let w = portScanWaiters
                portScanWaiters.removeAll()
                return w
            }
            for w in waiters { w(merged) }
        case "apps_list":
            if let apps = msg.apps {
                MLTLogger.shared.log("Received \(apps.count) Linux desktop apps from guest")
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.delegate?.vmManager(self, didReceiveDesktopApps: apps)
                }
            }
        case "resize_fs_ack":
            let ok = msg.ok ?? false
            let text = msg.message ?? (ok ? "Resized guest filesystem" : "Guest filesystem resize failed")
            let result: Result<String, Error> = ok
                ? .success(text)
                : .failure(NSError(domain: "mlt", code: 5, userInfo: [NSLocalizedDescriptionKey: text]))
            let waiters: [(Result<String, Error>) -> Void] = resizeFSLock.withLock {
                let w = resizeFSWaiters
                resizeFSWaiters.removeAll()
                return w
            }
            for w in waiters { w(result) }
        case "usb_attach_ack":
            if let devID = msg.usbDevID {
                let ok = msg.ok ?? false
                let port = msg.usbPort ?? -1
                let text = msg.message ?? (ok ? "Attached USB device" : "Failed to attach USB device")
                let result: Result<Int, Error> = (ok && port >= 0)
                    ? .success(port)
                    : .failure(NSError(domain: "mlt.usb", code: 6, userInfo: [NSLocalizedDescriptionKey: text]))
                let waiter = usbAttachLock.withLock { usbAttachWaiters.removeValue(forKey: devID) }
                waiter?(result)
            }
        case "sync_zsh_ack":
            if let text = msg.message {
                MLTLogger.shared.log("Guest Zsh sync: \(text)")
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.delegate?.vmManager(self, didChangeState: self.state)
            }
        case "log":
            if let text = msg.message {
                MLTLogger.shared.log("[guest] \(text)")
            }
        default:
            break
        }
    }

    public func sendControlMessage(_ msg: MLTGuestControlMsg) {
        controlWriteLock.withLock {
            guard let conn = controlConnection else { return }
            try? MLTFraming.writeJSON(fd: conn.fileDescriptor, value: msg)
        }
    }

    public func syncGuestClock() {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        sendControlMessage(MLTGuestControlMsg(
            type: "set_clock",
            unixTimeSec: Int64(ts.tv_sec),
            unixTimeNsec: Int64(ts.tv_nsec)
        ))
    }

    /// Pushes macOS active network/VPN state (DNS servers, search domains, VPN host-socket tunnel flag,
    /// auto-forward port watcher flag, and MTU) into Linux (ARM64 + x86_64).
    public func syncGuestNetwork() {
        let snap = networkProxy.refreshNetworkState(notify: false)
        let vpnHostNet: Bool = stateLock.withLock { self.config.vpnHostNetworking }
        let watchPorts = portForwardManager.needsActivePortWatch
        sendControlMessage(MLTGuestControlMsg(
            type: "set_network",
            dnsServers: Array(snap.dnsServers.prefix(4)),
            dnsSearchDomains: Array(snap.searchDomains.prefix(6)),
            vpnHostNetworking: vpnHostNet,
            autoForwardPorts: watchPorts,
            mtu: snap.optimalMTU
        ))
    }

    /// Scans Linux listening localhost (`127.0.0.1` / `0.0.0.0` / `::1` / `::`) TCP ports on demand
    /// without waking a stopped or paused VM (zero idle overhead).
    public func scanGuestPortsSync(timeoutSeconds: TimeInterval = 0.6) -> [MLTLinuxPortInfo] {
        guard state == .running && guestReady else {
            return portForwardManager.currentPorts()
        }
        let sem = DispatchSemaphore(value: 0)
        var result: [MLTLinuxPortInfo]?
        portScanLock.withLock {
            portScanWaiters.append { ports in
                result = ports
                sem.signal()
            }
        }
        sendControlMessage(MLTGuestControlMsg(type: "ports_scan"))
        _ = sem.wait(timeout: .now() + timeoutSeconds)
        return result ?? portForwardManager.currentPorts()
    }

    /// Stages macOS `~/.zshrc` & `~/.oh-my-zsh` (one-way) into the read-only runtime share
    /// and notifies Linux to apply default shell & sync if enabled.
    public func syncGuestZsh(force: Bool = false) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let cfg = self.stateLock.withLock { self.config }
            if cfg.syncZshFromMac {
                _ = self.zshSyncManager.stageSnapshotFromMac(force: force)
            }
            if self.state == .running && self.guestReady {
                self.sendControlMessage(MLTGuestControlMsg(
                    type: "sync_zsh",
                    defaultShell: cfg.defaultShell.rawValue,
                    syncZsh: cfg.syncZshFromMac
                ))
            }
        }
    }

    // MARK: - USB Device Attach / Detach (Host IOKit -> VSOCK 5005 -> Linux vhci-hcd)

    public func attachUSBDeviceSync(locationID: UInt32, timeoutSeconds: TimeInterval = 15) throws -> String {
        try ensureRunningSync()
        let (devID, speed, displayName) = try usbManager.prepareAttach(locationID: locationID)

        let sem = DispatchSemaphore(value: 0)
        var out: Result<Int, Error> = .failure(VMManagerError.timeout("USB attach timed out"))
        usbAttachLock.withLock {
            usbAttachWaiters[devID] = { res in
                out = res
                sem.signal()
            }
        }
        sendControlMessage(MLTGuestControlMsg(type: "usb_attach", usbDevID: devID, usbSpeed: speed))

        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            usbAttachLock.withLock { _ = usbAttachWaiters.removeValue(forKey: devID) }
            _ = usbManager.cancelOrDetachLocal(locationID: locationID)
            throw VMManagerError.timeout("Guest did not acknowledge USB attach within \(Int(timeoutSeconds))s")
        }

        do {
            let port = try out.get()
            usbManager.markAttachSucceeded(locationID: locationID, port: port)
            return "Shared \(displayName) into Linux (USB port \(port))"
        } catch {
            _ = usbManager.cancelOrDetachLocal(locationID: locationID)
            throw error
        }
    }

    public func detachUSBDevice(locationID: UInt32) -> String {
        let (port, name) = usbManager.cancelOrDetachLocal(locationID: locationID)
        if let port, state == .running && guestReady {
            sendControlMessage(MLTGuestControlMsg(type: "usb_detach", usbPort: port))
        }
        return "Detached \(name) from Linux"
    }

    public func detachAllUSBDevices() {
        let attached = usbManager.currentDevices().filter { $0.isAttached }
        for dev in attached {
            _ = detachUSBDevice(locationID: dev.locationID)
        }
        usbManager.detachAllLocalSessions()
    }

    public func requestAppsSync() {
        sendControlMessage(MLTGuestControlMsg(type: "sync_apps"))
    }

    public func launchDesktopApp(arch: MLTArch, desktopID: String) throws {
        try ensureRunningSync()
        sendControlMessage(MLTGuestControlMsg(type: "launch_app", arch: arch, desktopID: desktopID))
    }

    public func launchCommandDetached(arch: MLTArch, command: [String], cwd: String?) throws {
        try ensureRunningSync()
        sendControlMessage(MLTGuestControlMsg(type: "launch_cmd", arch: arch, command: command, cwd: cwd))
    }

    /// Asks the running guest daemon to run `resize2fs /dev/vda` (online expansion + fstrim) and waits for completion.
    public func resizeGuestFilesystemSync(timeoutSeconds: TimeInterval = 60) throws -> String {
        try ensureRunningSync()
        let sem = DispatchSemaphore(value: 0)
        var out: Result<String, Error> = .failure(VMManagerError.timeout("resize_fs timed out"))
        resizeFSLock.withLock {
            resizeFSWaiters.append { res in
                out = res
                sem.signal()
            }
        }
        sendControlMessage(MLTGuestControlMsg(type: "resize_fs"))
        if sem.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            resizeFSLock.withLock { resizeFSWaiters.removeAll() }
            throw VMManagerError.timeout("Guest filesystem resize timed out after \(Int(timeoutSeconds))s")
        }
        return try out.get()
    }

    // MARK: - VSOCK Dial (Port 5001 PTY)

    /// Connects to a guest VSOCK port (ensuring VM is running/resumed first).
    /// Caller MUST retain the returned `VZVirtioSocketConnection` while using `.fileDescriptor`!
    public func connectVSOCKSync(port: UInt32) throws -> VZVirtioSocketConnection {
        try ensureRunningSync()
        let sem = DispatchSemaphore(value: 0)
        var out: Result<VZVirtioSocketConnection, Error> = .failure(VMManagerError.vsockUnavailable)

        vmQueue.async { [weak self] in
            guard let self, let vm = self.vm,
                  let sockDev = vm.socketDevices.first as? VZVirtioSocketDevice else {
                out = .failure(VMManagerError.vsockUnavailable)
                sem.signal()
                return
            }
            sockDev.connect(toPort: port) { result in
                switch result {
                case .success(let conn): out = .success(conn)
                case .failure(let err): out = .failure(VMManagerError.underlying(err))
                }
                sem.signal()
            }
        }

        if sem.wait(timeout: .now() + 15) == .timedOut {
            throw VMManagerError.timeout("VSOCK connect to port \(port)")
        }
        return try out.get()
    }

    // MARK: - VZVirtualMachineDelegate

    public func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        MLTLogger.shared.log("Guest stopped cleanly")
        cleanupStoppedVM()
        setState(Provisioner.isProvisioned() ? .stopped : .notProvisioned)
        if isBootInProgress {
            finishReadyWaiters(.failure(VMManagerError.notRunning))
        }
        finishStopWaiters(.success(()))
    }

    public func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        MLTLogger.shared.log("VM stopped with error: \(error.localizedDescription)", level: "ERROR")
        cleanupStoppedVM()
        setState(.error, error: error.localizedDescription)
        if isBootInProgress {
            finishReadyWaiters(.failure(error))
        }
        finishStopWaiters(.success(()))
    }

    // MARK: - VZVirtioSocketListenerDelegate (Wayland 5002, DNS 5003, TCP Tunnel 5004)

    public func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        switch connection.destinationPort {
        case MLTVSOCKPort.wayland:
            MLTLogger.shared.log("Accepted Wayland client VSOCK connection (src port \(connection.sourcePort))")
            delegate?.vmManager(self, didAcceptWaylandConnection: connection)
            return true
        case MLTVSOCKPort.dns:
            networkProxy.handleDNSConnection(connection)
            return true
        case MLTVSOCKPort.tcpTunnel:
            networkProxy.handleTCPTunnelConnection(connection)
            return true
        case MLTVSOCKPort.usbIP:
            usbManager.handleUSBVSOCKConnection(connection)
            return true
        default:
            return false
        }
    }
}
