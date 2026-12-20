import Foundation
import Darwin
import Virtualization
import MLTShared

public enum HostPortForwardError: Error, LocalizedError, Equatable {
    case portInUseOnMacOS(requestedPort: UInt16, suggestedPort: UInt16?)
    case privilegedPortOnMacOS(requestedPort: UInt16, suggestedPort: UInt16?)
    case bindFailed(port: UInt16, reason: String)

    public var suggestedPort: UInt16? {
        switch self {
        case .portInUseOnMacOS(_, let s), .privilegedPortOnMacOS(_, let s):
            return s
        case .bindFailed:
            return nil
        }
    }

    public var requestedPort: UInt16 {
        switch self {
        case .portInUseOnMacOS(let p, _), .privilegedPortOnMacOS(let p, _), .bindFailed(let p, _):
            return p
        }
    }

    public var errorDescription: String? {
        switch self {
        case .portInUseOnMacOS(let req, let sug):
            if let sug {
                return "Port \(req) is already in use on macOS. Try +\(Int(sug) - Int(req)): localhost:\(sug) (e.g., `mls ports forward \(req) --host-port \(sug)` or `--auto-offset`)."
            }
            return "Port \(req) is already in use on macOS."
        case .privilegedPortOnMacOS(let req, let sug):
            if let sug {
                return "Port \(req) is privileged (< 1024) on macOS. Try localhost:\(sug) instead (e.g., `mls ports forward \(req) --host-port \(sug)`)."
            }
            return "Port \(req) is privileged (< 1024) on macOS."
        case .bindFailed(let p, let reason):
            return "Could not bind macOS port \(p): \(reason)"
        }
    }
}

/// Manages Host (macOS) -> Guest (Linux) TCP port forwarding over Virtio-VSOCK (Port 5006):
/// - Zero idle CPU (event-driven `DispatchSourceRead` / kqueue listeners).
/// - VPN-proof (traffic traverses Virtio-VSOCK directly, never blocked by macOS VPN routes or firewall).
/// - Works for ANY Linux listening port & bind IP (127.0.0.1, 0.0.0.0, NAT IP, Docker/LAN IP, ::1, ::).
/// - Detects macOS port conflicts (including 0.0.0.0 / [::] listeners) and offers `+1` automatically.
/// - Automatically removes forwarding as soon as the Linux process frees the port.
public final class HostPortForwardManager: @unchecked Sendable {
    public var onPortsChanged: (() -> Void)?
    public var onTrafficActivity: (() -> Void)?
    public var onWatchNeedChanged: ((Bool) -> Void)?
    public var dialGuestVSOCK: (() throws -> VZVirtioSocketConnection)?

    private final class BoundListener {
        let key: String
        let hostBind: String
        let hostPort: UInt16
        let guestPort: UInt16
        let guestTargetIP: String?
        let preferIPv6Guest: Bool
        let isAuto: Bool
        let isCustomRule: Bool
        var sources: [DispatchSourceRead] = []
        private var cancelled = false

        init(
            key: String,
            hostBind: String,
            hostPort: UInt16,
            guestPort: UInt16,
            guestTargetIP: String?,
            preferIPv6Guest: Bool,
            isAuto: Bool,
            isCustomRule: Bool
        ) {
            self.key = key
            self.hostBind = hostBind
            self.hostPort = hostPort
            self.guestPort = guestPort
            self.guestTargetIP = guestTargetIP
            self.preferIPv6Guest = preferIPv6Guest
            self.isAuto = isAuto
            self.isCustomRule = isCustomRule
        }

        func stop() {
            guard !cancelled else { return }
            cancelled = true
            for src in sources {
                src.cancel()
            }
            sources.removeAll()
        }
    }

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "dev.maclinuxsubsystem.portfwd.accept", attributes: .concurrent)
    private let ioQueue = DispatchQueue(label: "dev.maclinuxsubsystem.portfwd.io", attributes: .concurrent)

    private var discoveredPorts: [MLTLinuxPortInfo] = []
    private var activeListeners: [String: BoundListener] = [:]
    private var manualForwardedPorts: [UInt16: (hostPort: UInt16, hostBind: String)] = [:]
    private var suppressedAutoPorts: Set<UInt16> = []
    private var portErrors: [UInt16: String] = [:]
    private var ruleErrors: [String: String] = [:]

    private var autoForwardEnabled: Bool = false
    private var customRules: [MLTCustomPortForward] = []
    private var guestIP: String?
    private var hostGatewayIP: String?
    private var lastActivityNote: TimeInterval = 0
    private var lastReportedWatchNeed: Bool = false

    public init() {}

    deinit {
        stopAllListeners()
    }

    // MARK: - Snapshots & Status

    public var needsActivePortWatch: Bool {
        lock.withLock { computeWatchNeedLocked() }
    }

    private func computeWatchNeedLocked() -> Bool {
        if autoForwardEnabled { return true }
        return activeListeners.values.contains { !$0.isCustomRule }
    }

    private func emitWatchNeedIfChanged(_ needed: Bool) {
        let shouldFire: Bool = lock.withLock {
            if lastReportedWatchNeed != needed {
                lastReportedWatchNeed = needed
                return true
            }
            return false
        }
        if shouldFire {
            onWatchNeedChanged?(needed)
        }
    }

    public func networkAddresses() -> (guestIP: String?, hostGatewayIP: String?) {
        lock.withLock { (guestIP, hostGatewayIP) }
    }

    public func updateNetworkAddresses(guestIP: String?, hostGatewayIP: String?) {
        let changed: Bool = lock.withLock {
            let g = (guestIP?.isEmpty == false) ? guestIP : nil
            let gw = (hostGatewayIP?.isEmpty == false) ? hostGatewayIP : nil
            let diff = (self.guestIP != g) || (self.hostGatewayIP != gw)
            if g != nil { self.guestIP = g }
            if gw != nil { self.hostGatewayIP = gw }
            return diff
        }
        if changed {
            onPortsChanged?()
        }
    }

    public func currentPorts() -> [MLTLinuxPortInfo] {
        lock.withLock { buildMergedPortsLocked() }
    }

    public func counts() -> (forwarded: Int, listening: Int) {
        lock.withLock {
            (activeListeners.count, discoveredPorts.count)
        }
    }

    public func customRuleError(for ruleID: String) -> String? {
        lock.withLock { ruleErrors[ruleID] }
    }

    public func isCustomRuleActive(_ ruleID: String) -> Bool {
        lock.withLock { activeListeners["rule:\(ruleID)"] != nil }
    }

    // MARK: - Config & Guest Updates

    public func updateConfig(autoForward: Bool, customRules: [MLTCustomPortForward], vmProvisioned: Bool) {
        let watchNeed: Bool = lock.withLock {
            let wasAuto = self.autoForwardEnabled
            self.autoForwardEnabled = autoForward
            self.customRules = customRules
            if !autoForward && wasAuto {
                let toStop = activeListeners.values.filter { $0.isAuto && !manualForwardedPorts.keys.contains($0.guestPort) }
                for l in toStop {
                    l.stop()
                    activeListeners.removeValue(forKey: l.key)
                }
                suppressedAutoPorts.removeAll()
            }
            reconcileCustomRulesLocked(vmProvisioned: vmProvisioned)
            if autoForward {
                reconcileDynamicPortsLocked()
            }
            return computeWatchNeedLocked()
        }
        emitWatchNeedIfChanged(watchNeed)
        onPortsChanged?()
    }

    public func updateDiscoveredPorts(_ rawPorts: [MLTLinuxPortInfo], guestIP: String?, hostGatewayIP: String?) {
        let watchNeed: Bool = lock.withLock {
            if let g = guestIP, !g.isEmpty { self.guestIP = g }
            if let gw = hostGatewayIP, !gw.isEmpty { self.hostGatewayIP = gw }
            self.discoveredPorts = rawPorts.sorted { $0.port < $1.port }
            reconcileDynamicPortsLocked()
            return computeWatchNeedLocked()
        }
        emitWatchNeedIfChanged(watchNeed)
        onPortsChanged?()
    }

    public func handleVMStopped() {
        let watchNeed: Bool = lock.withLock {
            self.discoveredPorts = []
            self.guestIP = nil
            self.hostGatewayIP = nil
            self.suppressedAutoPorts.removeAll()
            self.portErrors.removeAll()
            let dynamicKeys = activeListeners.values.filter { !$0.isCustomRule }.map { $0.key }
            for k in dynamicKeys {
                activeListeners[k]?.stop()
                activeListeners.removeValue(forKey: k)
            }
            manualForwardedPorts.removeAll()
            lastReportedWatchNeed = false
            return false
        }
        _ = watchNeed
        onPortsChanged?()
    }

    public func stopAllListeners() {
        lock.withLock {
            for (_, listener) in activeListeners {
                listener.stop()
            }
            activeListeners.removeAll()
            manualForwardedPorts.removeAll()
            suppressedAutoPorts.removeAll()
            portErrors.removeAll()
            ruleErrors.removeAll()
            lastReportedWatchNeed = false
        }
        onPortsChanged?()
    }

    // MARK: - macOS Port Availability & +1 Suggestion

    private enum PortAvailability: Equatable {
        case free
        case inUse
        case privileged
        case otherError(Int32)
    }

    /// Probes macOS TCP port availability with `SO_REUSEADDR` across 0.0.0.0, 127.0.0.1, [::], and [::1].
    /// Catches active listeners on ANY interface (including wildcard 0.0.0.0 / [::]) without false positives
    /// from `TIME_WAIT` sockets and without opening any TCP connection to existing servers.
    private static func probeMacOSPortAvailability(_ port: UInt16) -> PortAvailability {
        if port == 0 { return .otherError(EINVAL) }

        func tryBindV4(_ ip: String) -> Int32 {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return errno }
            defer { Darwin.close(fd) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            if ip == "0.0.0.0" {
                sin.sin_addr.s_addr = INADDR_ANY.bigEndian
            } else {
                inet_pton(AF_INET, ip, &sin.sin_addr)
            }
            let rc = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            return rc == 0 ? 0 : errno
        }

        func tryBindV6(_ ip: String) -> Int32 {
            let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
            guard fd >= 0 else { return 0 } // IPv6 unavailable -> ignore
            defer { Darwin.close(fd) }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            if ip == "::" {
                sin6.sin6_addr = in6addr_any
            } else {
                inet_pton(AF_INET6, ip, &sin6.sin6_addr)
            }
            let rc = withUnsafePointer(to: &sin6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            return rc == 0 ? 0 : errno
        }

        for err in [tryBindV4("0.0.0.0"), tryBindV4("127.0.0.1"), tryBindV6("::"), tryBindV6("::1")] {
            if err == 0 { continue }
            if err == EADDRINUSE { return .inUse }
            if err == EACCES { return .privileged }
            if err == EAFNOSUPPORT || err == EADDRNOTAVAIL { continue }
            return .otherError(err)
        }
        return .free
    }

    private func findNextAvailablePortLocked(forRequested requestedPort: UInt16, privileged: Bool) -> UInt16? {
        let usedByUs = Set(activeListeners.values.map { $0.hostPort })
        let startPort: Int
        if privileged || requestedPort < 1024 {
            startPort = Int(requestedPort) + 8000
        } else {
            startPort = Int(requestedPort) + 1
        }
        for offset in 0..<200 {
            let candInt = startPort + offset
            if candInt > 65535 { break }
            let cand = UInt16(candInt)
            if usedByUs.contains(cand) { continue }
            if Self.probeMacOSPortAvailability(cand) == .free {
                return cand
            }
        }
        return nil
    }

    // MARK: - User Actions (Forward / Unforward / Stop All)

    @discardableResult
    public func forwardPort(
        guestPort: UInt16,
        hostPort: UInt16? = nil,
        hostBind: String = "127.0.0.1",
        autoOffsetIfBusy: Bool = false
    ) throws -> String {
        let requestedHostPort = hostPort ?? guestPort
        let cleanBind = (hostBind == "0.0.0.0") ? "0.0.0.0" : "127.0.0.1"
        let key = "dyn:\(guestPort)"

        let (resultMsg, watchNeed): (String, Bool) = try lock.withLock {
            suppressedAutoPorts.remove(guestPort)
            portErrors.removeValue(forKey: guestPort)

            if let existing = activeListeners[key],
               existing.hostPort == requestedHostPort && existing.hostBind == cleanBind {
                manualForwardedPorts[guestPort] = (requestedHostPort, cleanBind)
                return ("Port :\(guestPort) already forwarded to \(cleanBind):\(requestedHostPort)", computeWatchNeedLocked())
            }
            if let existing = activeListeners[key] {
                existing.stop()
                activeListeners.removeValue(forKey: key)
            }

            let targetHostPort = try resolveHostPortLocked(
                requested: requestedHostPort,
                autoOffsetIfBusy: autoOffsetIfBusy
            )

            let info = discoveredPorts.first(where: { $0.port == guestPort })
            let preferIPv6 = info.map { !$0.ipv4 && $0.ipv6 } ?? false
            let explicitTargetIP = Self.explicitGuestTargetIP(from: info)

            do {
                let listener = try createAndStartListener(
                    key: key,
                    hostBind: cleanBind,
                    hostPort: targetHostPort,
                    guestPort: guestPort,
                    guestTargetIP: explicitTargetIP,
                    preferIPv6Guest: preferIPv6,
                    isAuto: false,
                    isCustomRule: false
                )
                activeListeners[key] = listener
                manualForwardedPorts[guestPort] = (targetHostPort, cleanBind)
                MLTLogger.shared.log("Port forward active: macOS \(cleanBind):\(targetHostPort) -> Linux \(explicitTargetIP ?? "127.0.0.1"):\(guestPort)")
                let hostLabel = cleanBind == "127.0.0.1" ? "localhost" : cleanBind
                let msg = targetHostPort != guestPort
                    ? "Forwarding macOS \(hostLabel):\(targetHostPort) → Linux :\(guestPort)"
                    : "Forwarding macOS \(hostLabel):\(targetHostPort) → Linux :\(guestPort)"
                return (msg, computeWatchNeedLocked())
            } catch {
                portErrors[guestPort] = error.localizedDescription
                throw error
            }
        }
        emitWatchNeedIfChanged(watchNeed)
        onPortsChanged?()
        return resultMsg
    }

    private func resolveHostPortLocked(requested: UInt16, autoOffsetIfBusy: Bool) throws -> UInt16 {
        let alreadyOwnedByUs = activeListeners.values.contains { $0.hostPort == requested }
        let avail: PortAvailability = alreadyOwnedByUs ? .inUse : Self.probeMacOSPortAvailability(requested)

        switch avail {
        case .free:
            return requested
        case .inUse:
            let suggested = findNextAvailablePortLocked(forRequested: requested, privileged: false)
            if autoOffsetIfBusy, let suggested {
                return suggested
            }
            throw HostPortForwardError.portInUseOnMacOS(requestedPort: requested, suggestedPort: suggested)
        case .privileged:
            let suggested = findNextAvailablePortLocked(forRequested: requested, privileged: true)
            if autoOffsetIfBusy, let suggested {
                return suggested
            }
            throw HostPortForwardError.privilegedPortOnMacOS(requestedPort: requested, suggestedPort: suggested)
        case .otherError(let err):
            throw HostPortForwardError.bindFailed(port: requested, reason: String(cString: strerror(err)))
        }
    }

    private static func explicitGuestTargetIP(from info: MLTLinuxPortInfo?) -> String? {
        guard let addr = info?.listenAddress, !addr.isEmpty else { return nil }
        if addr == "127.0.0.1" || addr == "0.0.0.0" || addr == "::1" || addr == "::" {
            return nil
        }
        return addr
    }

    @discardableResult
    public func unforwardPort(guestPort: UInt16) -> String {
        let (msg, watchNeed): (String, Bool) = lock.withLock {
            manualForwardedPorts.removeValue(forKey: guestPort)
            portErrors.removeValue(forKey: guestPort)
            if autoForwardEnabled {
                suppressedAutoPorts.insert(guestPort)
            }
            let key = "dyn:\(guestPort)"
            if let existing = activeListeners.removeValue(forKey: key) {
                existing.stop()
                MLTLogger.shared.log("Stopped port forward: macOS \(existing.hostBind):\(existing.hostPort) -> Linux :\(guestPort)")
                return ("Stopped forwarding Linux port :\(guestPort)", computeWatchNeedLocked())
            }
            return ("Port :\(guestPort) is not dynamically forwarded", computeWatchNeedLocked())
        }
        emitWatchNeedIfChanged(watchNeed)
        onPortsChanged?()
        return msg
    }

    @discardableResult
    public func togglePort(_ info: MLTLinuxPortInfo) throws -> String {
        let state: (isDyn: Bool, customHostPort: UInt16?) = lock.withLock {
            let dyn = activeListeners["dyn:\(info.port)"] != nil
            let custom = activeListeners.values.first(where: { $0.isCustomRule && $0.guestPort == info.port })?.hostPort
            return (dyn, custom)
        }
        if state.isDyn {
            return unforwardPort(guestPort: info.port)
        }
        if let customHost = state.customHostPort {
            return "Linux :\(info.port) is already forwarded via custom NAT rule (:\(customHost)) — manage it under Persistent Custom NAT Rules in Settings."
        }
        return try forwardPort(guestPort: info.port, hostPort: info.port, hostBind: "127.0.0.1", autoOffsetIfBusy: false)
    }

    @discardableResult
    public func stopAllDynamicForwards() -> String {
        let (count, watchNeed): (Int, Bool) = lock.withLock {
            let dyn = activeListeners.values.filter { !$0.isCustomRule }
            for l in dyn {
                l.stop()
                activeListeners.removeValue(forKey: l.key)
                if autoForwardEnabled {
                    suppressedAutoPorts.insert(l.guestPort)
                }
            }
            manualForwardedPorts.removeAll()
            portErrors.removeAll()
            return (dyn.count, computeWatchNeedLocked())
        }
        emitWatchNeedIfChanged(watchNeed)
        onPortsChanged?()
        return count == 0
            ? "No active dynamic port forwards to stop"
            : "Stopped \(count) forwarded port(s)"
    }

    // MARK: - Internal Reconciliation (Caller holds `lock`)

    private func buildMergedPortsLocked() -> [MLTLinuxPortInfo] {
        var result: [MLTLinuxPortInfo] = []
        var seenGuestPorts = Set<UInt16>()

        for raw in discoveredPorts {
            var item = raw
            seenGuestPorts.insert(raw.port)
            if let dyn = activeListeners["dyn:\(raw.port)"] {
                item.isForwarded = true
                item.hostPort = dyn.hostPort
                item.hostBindAddress = dyn.hostBind
                item.isAutoForwarded = dyn.isAuto
                item.lastError = nil
            } else if let ruleListener = activeListeners.values.first(where: { $0.isCustomRule && $0.guestPort == raw.port }) {
                item.isForwarded = true
                item.hostPort = ruleListener.hostPort
                item.hostBindAddress = ruleListener.hostBind
                item.isAutoForwarded = false
                item.lastError = nil
            } else {
                item.isForwarded = false
                item.hostPort = raw.port
                item.hostBindAddress = "127.0.0.1"
                item.isAutoForwarded = false
                item.lastError = portErrors[raw.port]
            }
            result.append(item)
        }

        return result.sorted { $0.port < $1.port }
    }

    private func reconcileDynamicPortsLocked() {
        let listeningSet = Set(discoveredPorts.map { $0.port })

        // Clean up suppressed entries for ports that are no longer listening
        suppressedAutoPorts = suppressedAutoPorts.intersection(listeningSet)

        // IMPORTANT: When ANY Linux listening port is freed (whether manually forwarded OR auto-forwarded),
        // immediately remove its dynamic macOS port forward and free the macOS port!
        for (key, listener) in Array(activeListeners) where !listener.isCustomRule {
            if !listeningSet.contains(listener.guestPort) {
                listener.stop()
                activeListeners.removeValue(forKey: key)
                manualForwardedPorts.removeValue(forKey: listener.guestPort)
                portErrors.removeValue(forKey: listener.guestPort)
                MLTLogger.shared.log("Removed port forward for freed Linux port :\(listener.guestPort) (freed macOS :\(listener.hostPort))")
            }
        }

        // Clean up stale errors for ports no longer listening
        for p in Array(portErrors.keys) where !listeningSet.contains(p) {
            portErrors.removeValue(forKey: p)
        }

        guard autoForwardEnabled else { return }

        for info in discoveredPorts {
            let p = info.port
            if p < 1024 { continue } // Don't auto-grab privileged system ports like :22 unless manually toggled
            if suppressedAutoPorts.contains(p) { continue }
            if activeListeners["dyn:\(p)"] != nil { continue }
            if activeListeners.values.contains(where: { $0.guestPort == p }) { continue }

            let preferIPv6 = !info.ipv4 && info.ipv6
            let explicitTargetIP = Self.explicitGuestTargetIP(from: info)
            do {
                let targetHostPort = try resolveHostPortLocked(requested: p, autoOffsetIfBusy: true)
                let listener = try createAndStartListener(
                    key: "dyn:\(p)",
                    hostBind: "127.0.0.1",
                    hostPort: targetHostPort,
                    guestPort: p,
                    guestTargetIP: explicitTargetIP,
                    preferIPv6Guest: preferIPv6,
                    isAuto: true,
                    isCustomRule: false
                )
                activeListeners[listener.key] = listener
                portErrors.removeValue(forKey: p)
                MLTLogger.shared.log("Auto-forwarded Linux :\(p) (\(info.displayProcess)) -> macOS localhost:\(targetHostPort)")
            } catch {
                portErrors[p] = error.localizedDescription
            }
        }
    }

    private func reconcileCustomRulesLocked(vmProvisioned: Bool) {
        let desired = vmProvisioned ? customRules.filter { $0.enabled && $0.hostPort > 0 && $0.guestPort > 0 } : []
        let desiredByKey = Dictionary(uniqueKeysWithValues: desired.map { ("rule:\($0.id)", $0) })

        for (key, listener) in Array(activeListeners) where listener.isCustomRule {
            guard let rule = desiredByKey[key],
                  rule.hostPort == listener.hostPort,
                  rule.guestPort == listener.guestPort,
                  ((rule.hostBind == "0.0.0.0") ? "0.0.0.0" : "127.0.0.1") == listener.hostBind else {
                listener.stop()
                activeListeners.removeValue(forKey: key)
                continue
            }
        }

        ruleErrors.removeAll()

        for (key, rule) in desiredByKey {
            if activeListeners[key] != nil { continue }
            let cleanBind = (rule.hostBind == "0.0.0.0") ? "0.0.0.0" : "127.0.0.1"
            do {
                _ = try resolveHostPortLocked(requested: rule.hostPort, autoOffsetIfBusy: false)
                let listener = try createAndStartListener(
                    key: key,
                    hostBind: cleanBind,
                    hostPort: rule.hostPort,
                    guestPort: rule.guestPort,
                    guestTargetIP: nil,
                    preferIPv6Guest: false,
                    isAuto: false,
                    isCustomRule: true
                )
                activeListeners[key] = listener
                MLTLogger.shared.log("Custom NAT forward active: macOS \(cleanBind):\(rule.hostPort) -> Linux :\(rule.guestPort)")
            } catch {
                ruleErrors[rule.id] = error.localizedDescription
                MLTLogger.shared.log("Custom NAT forward failed (\(cleanBind):\(rule.hostPort) -> :\(rule.guestPort)): \(error.localizedDescription)", level: "WARN")
            }
        }
    }

    // MARK: - Darwin TCP Listener Creation & Connection Relay

    private func createAndStartListener(
        key: String,
        hostBind: String,
        hostPort: UInt16,
        guestPort: UInt16,
        guestTargetIP: String?,
        preferIPv6Guest: Bool,
        isAuto: Bool,
        isCustomRule: Bool
    ) throws -> BoundListener {
        let v4FD = try bindTCPv4(host: hostBind, port: hostPort)
        let v6Bind = (hostBind == "0.0.0.0") ? "::" : "::1"
        let v6FD = try? bindTCPv6(host: v6Bind, port: hostPort)

        let listener = BoundListener(
            key: key,
            hostBind: hostBind,
            hostPort: hostPort,
            guestPort: guestPort,
            guestTargetIP: guestTargetIP,
            preferIPv6Guest: preferIPv6Guest,
            isAuto: isAuto,
            isCustomRule: isCustomRule
        )

        var fds = [v4FD]
        if let v6FD { fds.append(v6FD) }

        for listenFD in fds {
            let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: acceptQueue)
            src.setEventHandler { [weak self] in
                guard let self else { return }
                while true {
                    var storage = sockaddr_storage()
                    var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    let clientFD = withUnsafeMutablePointer(to: &storage) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            Darwin.accept(listenFD, sa, &len)
                        }
                    }
                    if clientFD < 0 {
                        if errno == EINTR { continue }
                        break
                    }
                    self.handleAcceptedClient(
                        clientFD: clientFD,
                        guestPort: guestPort,
                        guestTargetIP: guestTargetIP,
                        preferIPv6Guest: preferIPv6Guest
                    )
                }
            }
            src.setCancelHandler {
                Darwin.close(listenFD)
            }
            listener.sources.append(src)
            src.resume()
        }

        return listener
    }

    private func bindTCPv4(host: String, port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(errno)))
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        if host == "0.0.0.0" {
            sin.sin_addr.s_addr = INADDR_ANY.bigEndian
        } else {
            inet_pton(AF_INET, host, &sin.sin_addr)
        }

        let bindRC = withUnsafePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRC != 0 {
            let err = errno
            Darwin.close(fd)
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(err)))
        }
        if Darwin.listen(fd, 128) != 0 {
            let err = errno
            Darwin.close(fd)
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(err)))
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        return fd
    }

    private func bindTCPv6(host: String, port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(errno)))
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var sin6 = sockaddr_in6()
        sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sin6.sin6_family = sa_family_t(AF_INET6)
        sin6.sin6_port = port.bigEndian
        if host == "::" {
            sin6.sin6_addr = in6addr_any
        } else {
            inet_pton(AF_INET6, host, &sin6.sin6_addr)
        }

        let bindRC = withUnsafePointer(to: &sin6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if bindRC != 0 {
            let err = errno
            Darwin.close(fd)
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(err)))
        }
        if Darwin.listen(fd, 128) != 0 {
            let err = errno
            Darwin.close(fd)
            throw HostPortForwardError.bindFailed(port: port, reason: String(cString: strerror(err)))
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        return fd
    }

    private func noteActivityThrottled() {
        let now = Date().timeIntervalSinceReferenceDate
        let shouldNotify: Bool = lock.withLock {
            if now - lastActivityNote >= 4.0 {
                lastActivityNote = now
                return true
            }
            return false
        }
        if shouldNotify {
            onTrafficActivity?()
        }
    }

    private func handleAcceptedClient(
        clientFD: Int32,
        guestPort: UInt16,
        guestTargetIP: String?,
        preferIPv6Guest: Bool
    ) {
        var one: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(clientFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(clientFD, F_GETFL, 0)
        _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)

        ioQueue.async { [weak self] in
            defer { Darwin.close(clientFD) }
            guard let self, let dial = self.dialGuestVSOCK else { return }

            self.noteActivityThrottled()

            let vsockConn: VZVirtioSocketConnection
            do {
                vsockConn = try dial()
            } catch {
                return
            }

            withExtendedLifetime(vsockConn) {
                defer { vsockConn.close() }
                let vsockFD = vsockConn.fileDescriptor
                var nosig: Int32 = 1
                setsockopt(vsockFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

                var hdr = Data()
                if let ip = guestTargetIP, let ipData = ip.data(using: .utf8), ipData.count <= 64 {
                    // Explicit bound IP header: [0x05 | ipLen | ipASCII | portHi | portLo]
                    hdr.append(0x05)
                    hdr.append(UInt8(ipData.count))
                    hdr.append(ipData)
                } else {
                    hdr.append(preferIPv6Guest ? 0x04 : 0x01)
                }
                hdr.append(UInt8((guestPort >> 8) & 0xFF))
                hdr.append(UInt8(guestPort & 0xFF))

                guard Self.writeAll(fd: vsockFD, data: hdr) else { return }

                guard let status = Self.readExact(fd: vsockFD, count: 1), status[0] == 0x00 else {
                    return
                }

                let group = DispatchGroup()
                group.enter()
                self.ioQueue.async {
                    defer { group.leave() }
                    self.splice(from: clientFD, to: vsockFD)
                    Darwin.shutdown(vsockFD, SHUT_WR)
                }

                self.splice(from: vsockFD, to: clientFD)
                Darwin.shutdown(clientFD, SHUT_WR)
                group.wait()
            }
        }
    }

    private func splice(from srcFD: Int32, to dstFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(srcFD, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            noteActivityThrottled()
            var written = 0
            while written < n {
                let w = buf.withUnsafeBytes { raw -> Int in
                    Darwin.write(dstFD, raw.baseAddress!.advanced(by: written), n - written)
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    return
                }
                if w == 0 { return }
                written += w
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) -> Data? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        while off < count {
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                Darwin.read(fd, raw.baseAddress!.advanced(by: off), count - off)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { return nil }
            off += n
        }
        return Data(buf)
    }

    private static func writeAll(fd: Int32, data: Data) -> Bool {
        var off = 0
        let total = data.count
        while off < total {
            let w = data.withUnsafeBytes { raw -> Int in
                Darwin.write(fd, raw.baseAddress!.advanced(by: off), total - off)
            }
            if w < 0 {
                if errno == EINTR { continue }
                return false
            }
            if w == 0 { return false }
            off += w
        }
        return true
    }
}
