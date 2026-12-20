import Foundation
import Virtualization
import MLTShared

public protocol HostIPCDelegate: AnyObject {
    func currentStatusSnapshot() -> MLTStatusSnapshot
    func currentConfig() -> MLTConfig
    func updateConfigKey(_ key: String, value: String) throws -> MLTConfig
    func syncedDesktopApps() -> [MLTDesktopApp]
    func linkedAppKeys() -> [String]
    func setAppLinked(query: String, arch: MLTArch?, linked: Bool) throws -> String
    func unlinkAllApps() throws -> String
    func syncDesktopAppsNow()
    func setPowerMode(_ mode: MLTPowerMode) throws
    func openSettingsWindow()
    func deleteAllLinuxData() throws -> String
    func resetAndReinstallLinuxSync(distro: MLTDistro?, diskSizeGB: Int?) throws -> String
    func resizeLinuxDiskSync(toGB: Int) throws -> String
    func listUSBDevices(refresh: Bool) -> [MLTUSBDeviceInfo]
    func attachUSBDeviceSync(locationID: UInt32) throws -> String
    func detachUSBDevice(locationID: UInt32) -> String
    func detachAllUSBDevices() -> String
    func syncZshNowSync() throws -> String
    func reloadSharedFoldersFromDisk() -> String
    func listLinuxPorts(refresh: Bool) -> [MLTLinuxPortInfo]
    func forwardLinuxPort(guestPort: UInt16, hostPort: UInt16?, hostBind: String, autoOffset: Bool) throws -> String
    func unforwardLinuxPort(guestPort: UInt16) -> String
    func stopAllLinuxPortForwards() -> String
    func reloadCustomPortForwardsFromDisk() -> String
}

/// Exposes local user-only Unix sockets for the `mlt` CLI:
/// 1. Control socket (`/tmp/mlt-<uid>.sock`): JSON request/response for status, power, config, apps, launch.
/// 2. PTY socket (`/tmp/mlt-<uid>-pty.sock`): Full-duplex binary frame relay to Guest VSOCK Port 5001.
public final class HostIPCServer: @unchecked Sendable {
    public weak var delegate: HostIPCDelegate?

    private let vmManager: VMManager
    private let powerManager: PowerManager
    private var controlListenFD: Int32 = -1
    private var ptyListenFD: Int32 = -1
    private var running = false

    public init(vmManager: VMManager, powerManager: PowerManager) {
        self.vmManager = vmManager
        self.powerManager = powerManager
    }

    public func start() throws {
        controlListenFD = try MLTFraming.listenUnixSocket(path: MLTPaths.controlSocket.path)
        ptyListenFD = try MLTFraming.listenUnixSocket(path: MLTPaths.ptySocket.path)
        running = true

        MLTLogger.shared.log("Control IPC listening at \(MLTPaths.controlSocket.path)")
        MLTLogger.shared.log("PTY IPC listening at \(MLTPaths.ptySocket.path)")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptControlLoop()
        }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.acceptPTYLoop()
        }
    }

    public func stop() {
        running = false
        if controlListenFD >= 0 {
            Darwin.close(controlListenFD)
            controlListenFD = -1
        }
        if ptyListenFD >= 0 {
            Darwin.close(ptyListenFD)
            ptyListenFD = -1
        }
        unlink(MLTPaths.controlSocket.path)
        unlink(MLTPaths.ptySocket.path)
    }

    // MARK: - Control Socket

    private func acceptControlLoop() {
        while running {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(controlListenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !running { break }
                usleep(50_000)
                continue
            }
            var nosigpipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleControlClient(fd: clientFD)
            }
        }
    }

    private func handleControlClient(fd: Int32) {
        defer { Darwin.close(fd) }
        do {
            let req = try MLTFraming.readJSON(fd: fd, as: MLTControlRequest.self)
            let resp = dispatchControl(req)
            try MLTFraming.writeJSON(fd: fd, value: resp)
        } catch {
            MLTLogger.shared.log("Control IPC error: \(error.localizedDescription)", level: "WARN")
        }
    }

    private func dispatchControl(_ req: MLTControlRequest) -> MLTControlResponse {
        guard let delegate else {
            return MLTControlResponse(ok: false, message: "Host delegate unavailable")
        }
        switch req.action {
        case "ping", "status":
            vmManager.refreshProvisionedState()
            return MLTControlResponse(ok: true, status: delegate.currentStatusSnapshot())

        case "start", "resume":
            do {
                try vmManager.ensureRunningSync()
                return MLTControlResponse(ok: true, message: "VM running", status: delegate.currentStatusSnapshot())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription, status: delegate.currentStatusSnapshot())
            }

        case "pause":
            let sem = DispatchSemaphore(value: 0)
            var errMsg: String?
            vmManager.pauseVM(reason: "manual CLI pause") { res in
                if case .failure(let e) = res { errMsg = e.localizedDescription }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10)
            if let errMsg {
                return MLTControlResponse(ok: false, message: errMsg, status: delegate.currentStatusSnapshot())
            }
            return MLTControlResponse(ok: true, message: "VM paused (0% CPU)", status: delegate.currentStatusSnapshot())

        case "stop":
            let sem = DispatchSemaphore(value: 0)
            vmManager.gracefulStop(reason: "manual CLI stop") { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 12)
            return MLTControlResponse(ok: true, message: "VM stopped", status: delegate.currentStatusSnapshot())

        case "power_mode":
            guard let raw = req.powerMode, let mode = MLTPowerMode(rawValue: raw) else {
                return MLTControlResponse(ok: false, message: "Invalid power mode (expected 1, 2, or 3)")
            }
            do {
                try delegate.setPowerMode(mode)
                return MLTControlResponse(ok: true, message: "Power mode set to \(mode.displayName)", status: delegate.currentStatusSnapshot())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "config_get":
            return MLTControlResponse(ok: true, config: delegate.currentConfig())

        case "config_set":
            guard let key = req.configKey, let val = req.configValue else {
                return MLTControlResponse(ok: false, message: "Missing key or value")
            }
            do {
                let updated = try delegate.updateConfigKey(key, value: val)
                return MLTControlResponse(ok: true, message: "Updated \(key) = \(val)", config: updated)
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "list_apps":
            return MLTControlResponse(ok: true, apps: delegate.syncedDesktopApps(), linkedApps: delegate.linkedAppKeys())

        case "sync_apps":
            do {
                try vmManager.ensureRunningSync()
                delegate.syncDesktopAppsNow()
                return MLTControlResponse(ok: true, message: "Requested Linux apps scan", apps: delegate.syncedDesktopApps(), linkedApps: delegate.linkedAppKeys())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "link_app":
            guard let target = req.desktopID, !target.isEmpty else {
                return MLTControlResponse(ok: false, message: "Missing app name or desktop ID")
            }
            do {
                let msg = try delegate.setAppLinked(query: target, arch: req.arch, linked: true)
                return MLTControlResponse(ok: true, message: msg, apps: delegate.syncedDesktopApps(), linkedApps: delegate.linkedAppKeys())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "unlink_app":
            guard let target = req.desktopID, !target.isEmpty else {
                return MLTControlResponse(ok: false, message: "Missing app name or desktop ID")
            }
            do {
                let msg = try delegate.setAppLinked(query: target, arch: req.arch, linked: false)
                return MLTControlResponse(ok: true, message: msg, apps: delegate.syncedDesktopApps(), linkedApps: delegate.linkedAppKeys())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "unlink_all_apps":
            do {
                let msg = try delegate.unlinkAllApps()
                return MLTControlResponse(ok: true, message: msg, apps: delegate.syncedDesktopApps(), linkedApps: delegate.linkedAppKeys())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "open_settings":
            delegate.openSettingsWindow()
            return MLTControlResponse(ok: true, message: "Opened MacLinuxSubsystem Settings")

        case "delete_all_data":
            do {
                let msg = try delegate.deleteAllLinuxData()
                return MLTControlResponse(ok: true, message: msg, status: delegate.currentStatusSnapshot())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "reset_linux":
            do {
                let msg = try delegate.resetAndReinstallLinuxSync(distro: req.distro, diskSizeGB: req.diskSizeGB)
                return MLTControlResponse(ok: true, message: msg, status: delegate.currentStatusSnapshot())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "resize_disk":
            guard let targetGB = req.diskSizeGB else {
                return MLTControlResponse(ok: false, message: "Missing diskSizeGB")
            }
            do {
                let msg = try delegate.resizeLinuxDiskSync(toGB: targetGB)
                return MLTControlResponse(ok: true, message: msg, status: delegate.currentStatusSnapshot())
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "usb_list":
            let devs = delegate.listUSBDevices(refresh: true)
            return MLTControlResponse(ok: true, usbDevices: devs)

        case "usb_attach":
            guard let loc = req.usbLocationID else {
                return MLTControlResponse(ok: false, message: "Missing usbLocationID")
            }
            do {
                let msg = try delegate.attachUSBDeviceSync(locationID: loc)
                return MLTControlResponse(ok: true, message: msg, usbDevices: delegate.listUSBDevices(refresh: false))
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription, usbDevices: delegate.listUSBDevices(refresh: false))
            }

        case "usb_detach":
            guard let loc = req.usbLocationID else {
                return MLTControlResponse(ok: false, message: "Missing usbLocationID")
            }
            let msg = delegate.detachUSBDevice(locationID: loc)
            return MLTControlResponse(ok: true, message: msg, usbDevices: delegate.listUSBDevices(refresh: false))

        case "usb_detach_all":
            let msg = delegate.detachAllUSBDevices()
            return MLTControlResponse(ok: true, message: msg, usbDevices: delegate.listUSBDevices(refresh: false))

        case "sync_zsh":
            do {
                let msg = try delegate.syncZshNowSync()
                return MLTControlResponse(ok: true, message: msg)
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "reload_shares":
            let msg = delegate.reloadSharedFoldersFromDisk()
            return MLTControlResponse(ok: true, message: msg, config: delegate.currentConfig())

        case "ports_list":
            let list = delegate.listLinuxPorts(refresh: true)
            return MLTControlResponse(ok: true, status: delegate.currentStatusSnapshot(), config: delegate.currentConfig(), ports: list)

        case "port_forward":
            guard let gPort = req.guestPort, gPort > 0 else {
                return MLTControlResponse(ok: false, message: "Missing guestPort")
            }
            do {
                let msg = try delegate.forwardLinuxPort(
                    guestPort: gPort,
                    hostPort: req.hostPort,
                    hostBind: req.hostBindAddress ?? "127.0.0.1",
                    autoOffset: req.autoOffset ?? false
                )
                return MLTControlResponse(ok: true, message: msg, ports: delegate.listLinuxPorts(refresh: false))
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription, ports: delegate.listLinuxPorts(refresh: false))
            }

        case "port_unforward":
            guard let gPort = req.guestPort, gPort > 0 else {
                return MLTControlResponse(ok: false, message: "Missing guestPort")
            }
            let msg = delegate.unforwardLinuxPort(guestPort: gPort)
            return MLTControlResponse(ok: true, message: msg, ports: delegate.listLinuxPorts(refresh: false))

        case "port_unforward_all":
            let msg = delegate.stopAllLinuxPortForwards()
            return MLTControlResponse(ok: true, message: msg, ports: delegate.listLinuxPorts(refresh: false))

        case "reload_ports":
            let msg = delegate.reloadCustomPortForwardsFromDisk()
            return MLTControlResponse(ok: true, message: msg, config: delegate.currentConfig(), ports: delegate.listLinuxPorts(refresh: false))

        case "launch_app":
            guard let desktopID = req.desktopID else {
                return MLTControlResponse(ok: false, message: "Missing desktopID")
            }
            let arch = req.arch ?? .arm64
            do {
                try vmManager.launchDesktopApp(arch: arch, desktopID: desktopID)
                return MLTControlResponse(ok: true, message: "Launched \(desktopID) (\(arch.rawValue))")
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        case "launch_cmd":
            guard let cmd = req.command, !cmd.isEmpty else {
                return MLTControlResponse(ok: false, message: "Missing command")
            }
            let arch = req.arch ?? .arm64
            do {
                try vmManager.launchCommandDetached(arch: arch, command: cmd, cwd: req.cwd)
                return MLTControlResponse(ok: true, message: "Launched command (\(arch.rawValue))")
            } catch {
                return MLTControlResponse(ok: false, message: error.localizedDescription)
            }

        default:
            return MLTControlResponse(ok: false, message: "Unknown action: \(req.action)")
        }
    }

    // MARK: - PTY Relay Socket

    private func acceptPTYLoop() {
        while running {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(ptyListenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if !running { break }
                usleep(50_000)
                continue
            }
            var nosigpipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                self?.handlePTYRelay(clientFD: clientFD)
            }
        }
    }

    private func handlePTYRelay(clientFD: Int32) {
        powerManager.ptySessionBegan()
        defer {
            Darwin.close(clientFD)
            powerManager.ptySessionEnded()
        }

        // Read initial start frame before waking VM so we fail fast on bad requests
        let firstType: UInt8
        let firstPayload: Data
        do {
            (firstType, firstPayload) = try MLTFraming.readTypedFrame(fd: clientFD)
        } catch {
            return
        }

        // Wake or boot VM on-demand and dial Guest VSOCK Port 5001
        let vsockConn: VZVirtioSocketConnection
        do {
            vsockConn = try vmManager.connectVSOCKSync(port: MLTVSOCKPort.pty)
        } catch {
            try? MLTFraming.writeTypedFrame(
                fd: clientFD,
                type: MLTPTYFrameType.error.rawValue,
                payload: Data(error.localizedDescription.utf8)
            )
            return
        }

        // Retain `vsockConn` for the entire lifetime of the bidirectional relay!
        withExtendedLifetime(vsockConn) {
            let guestFD = vsockConn.fileDescriptor
            var nosigpipe: Int32 = 1
            setsockopt(guestFD, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

            do {
                try MLTFraming.writeTypedFrame(fd: guestFD, type: firstType, payload: firstPayload)
            } catch {
                try? MLTFraming.writeTypedFrame(
                    fd: clientFD,
                    type: MLTPTYFrameType.error.rawValue,
                    payload: Data("Failed to send start frame to guest: \(error.localizedDescription)".utf8)
                )
                return
            }

            let group = DispatchGroup()

            // CLI -> Guest
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer {
                    group.leave()
                    Darwin.shutdown(guestFD, SHUT_WR)
                }
                while true {
                    do {
                        let (ft, pl) = try MLTFraming.readTypedFrame(fd: clientFD)
                        try MLTFraming.writeTypedFrame(fd: guestFD, type: ft, payload: pl)
                    } catch {
                        break
                    }
                }
            }

            // Guest -> CLI
            group.enter()
            DispatchQueue.global(qos: .userInteractive).async {
                defer {
                    group.leave()
                    Darwin.shutdown(clientFD, SHUT_WR)
                }
                while true {
                    do {
                        let (ft, pl) = try MLTFraming.readTypedFrame(fd: guestFD)
                        try MLTFraming.writeTypedFrame(fd: clientFD, type: ft, payload: pl)
                        if ft == MLTPTYFrameType.exit.rawValue || ft == MLTPTYFrameType.error.rawValue {
                            break
                        }
                    } catch {
                        break
                    }
                }
            }

            group.wait()
            vsockConn.close()
        }
    }
}
