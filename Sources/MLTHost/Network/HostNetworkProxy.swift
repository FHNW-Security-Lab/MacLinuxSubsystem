import Foundation
import Darwin
import SystemConfiguration
import Virtualization
import MLTShared

public struct MLTHostNetworkSnapshot: Equatable, Sendable {
    public var vpnActive: Bool
    public var vpnInterfaces: [String]
    public var primaryInterface: String
    public var optimalMTU: Int
    public var dnsServers: [String]
    public var searchDomains: [String]

    public var summary: String {
        if vpnActive {
            let ifaces = vpnInterfaces.joined(separator: ", ")
            return "VPN active (\(ifaces), MTU \(optimalMTU))"
        }
        return "Direct macOS network (\(primaryInterface), MTU \(optimalMTU))"
    }
}

/// Provides native macOS VPN-compatible networking to the Linux VM over Virtio-VSOCK:
/// 1. Event-driven `SCDynamicStore` VPN / DNS / MTU monitor (zero polling, 0% idle battery drain).
/// 2. Native macOS DNS resolver over VSOCK Port 5003 (`getaddrinfo` via `mDNSResponder` for A/AAAA
///    so VPN split-DNS, Cisco AnyConnect, GlobalProtect, Tailscale MagicDNS, WireGuard, and `/etc/hosts`
///    work natively, plus domain-scoped raw UDP DNS forwarding for SRV/TXT/MX/PTR/etc.).
/// 3. Transparent host-socket TCP tunnel over VSOCK Port 5004 so outbound Linux TCP connections
///    originate from macOS userspace sockets and traverse any macOS VPN tunnel seamlessly.
public final class HostNetworkProxy: @unchecked Sendable {
    public var onNetworkChanged: ((MLTHostNetworkSnapshot) -> Void)?

    private let lock = NSLock()
    private var currentSnapshot: MLTHostNetworkSnapshot
    private var scopedResolvers: [(domain: String, servers: [String])] = []
    private var dynamicStore: SCDynamicStore?
    private var runLoopSource: CFRunLoopSource?

    private let ioQueue = DispatchQueue(label: "dev.maclinuxsubsystem.netproxy", attributes: .concurrent)

    public init() {
        self.currentSnapshot = MLTHostNetworkSnapshot(
            vpnActive: false,
            vpnInterfaces: [],
            primaryInterface: "en0",
            optimalMTU: 1500,
            dnsServers: ["192.168.64.1", "1.1.1.1"],
            searchDomains: []
        )
        refreshNetworkState(notify: false)
    }

    public func snapshot() -> MLTHostNetworkSnapshot {
        lock.withLock { currentSnapshot }
    }

    // MARK: - Event-Driven macOS Network / VPN Monitor (Zero Polling)

    public func startMonitoring() {
        var ctx = SCDynamicStoreContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: SCDynamicStoreCallBack = { _, _, info in
            guard let info else { return }
            let proxy = Unmanaged<HostNetworkProxy>.fromOpaque(info).takeUnretainedValue()
            proxy.ioQueue.async {
                proxy.refreshNetworkState(notify: true)
            }
        }
        guard let store = SCDynamicStoreCreate(nil, "MacLinuxSubsystem.NetworkMonitor" as CFString, callback, &ctx) else {
            return
        }
        let keys = [
            "State:/Network/Global/IPv4",
            "State:/Network/Global/IPv6",
            "State:/Network/Global/DNS"
        ] as CFArray
        let patterns = [
            "State:/Network/Service/[^/]+/IPv4",
            "State:/Network/Service/[^/]+/DNS"
        ] as CFArray
        SCDynamicStoreSetNotificationKeys(store, keys, patterns)

        if let src = SCDynamicStoreCreateRunLoopSource(nil, store, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            self.dynamicStore = store
            self.runLoopSource = src
        }
        refreshNetworkState(notify: false)
    }

    public func stopMonitoring() {
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
            runLoopSource = nil
        }
        dynamicStore = nil
    }

    @discardableResult
    public func refreshNetworkState(notify: Bool) -> MLTHostNetworkSnapshot {
        let store = SCDynamicStoreCreate(nil, "MacLinuxSubsystem.NetProbe" as CFString, nil, nil)

        var primaryIface = "en0"
        if let store,
           let ipv4Dict = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
           let p = ipv4Dict["PrimaryInterface"] as? String, !p.isEmpty {
            primaryIface = p
        }

        // Collect global DNS servers & search domains from SystemConfiguration
        var dnsServers: [String] = []
        var searchDomains: [String] = []
        if let store,
           let dnsDict = SCDynamicStoreCopyValue(store, "State:/Network/Global/DNS" as CFString) as? [String: Any] {
            if let addrs = dnsDict["ServerAddresses"] as? [String] {
                for ip in addrs where !ip.isEmpty && !ip.contains("%") && !dnsServers.contains(ip) {
                    dnsServers.append(ip)
                }
            }
            if let domains = dnsDict["SearchDomains"] as? [String] {
                for d in domains where !d.isEmpty && !searchDomains.contains(d) {
                    searchDomains.append(d)
                }
            }
            if let domain = dnsDict["DomainName"] as? String, !domain.isEmpty, !searchDomains.contains(domain) {
                searchDomains.append(domain)
            }
        }

        // Also parse scoped resolvers from `scutil --dns` (critical for split-DNS VPNs!)
        let parsedScoped = Self.parseScutilDNS()
        for ip in parsedScoped.globalServers where !ip.isEmpty && !ip.contains("%") && !dnsServers.contains(ip) {
            dnsServers.append(ip)
        }
        for d in parsedScoped.searchDomains where !d.isEmpty && !searchDomains.contains(d) {
            searchDomains.append(d)
        }
        if dnsServers.isEmpty {
            dnsServers = ["192.168.64.1", "1.1.1.1"]
        }

        // Inspect interfaces for active VPN tunnels (utun*, ipsec*, ppp*, feth*) with non-link-local IPs
        let (vpnIfaces, minVpnMTU, primaryMTU) = Self.detectVPNInterfaces(primaryInterface: primaryIface)
        let vpnActive = !vpnIfaces.isEmpty || primaryIface.hasPrefix("utun") || primaryIface.hasPrefix("ipsec") || primaryIface.hasPrefix("ppp")

        let optimalMTU: Int
        if vpnActive {
            let base = minVpnMTU ?? primaryMTU ?? 1380
            optimalMTU = max(1280, min(base, 1420))
        } else {
            optimalMTU = max(1280, min(primaryMTU ?? 1500, 1500))
        }

        let snap = MLTHostNetworkSnapshot(
            vpnActive: vpnActive,
            vpnInterfaces: vpnIfaces,
            primaryInterface: primaryIface,
            optimalMTU: optimalMTU,
            dnsServers: dnsServers,
            searchDomains: searchDomains
        )

        let changed: Bool = lock.withLock {
            let diff = self.currentSnapshot != snap
            self.currentSnapshot = snap
            self.scopedResolvers = parsedScoped.scoped
            return diff
        }

        if notify && changed {
            MLTLogger.shared.log("macOS network changed: \(snap.summary), DNS=\(snap.dnsServers.prefix(4).joined(separator: ","))")
            onNetworkChanged?(snap)
        }
        return snap
    }

    private static func detectVPNInterfaces(primaryInterface: String) -> (vpnIfaces: [String], minVpnMTU: Int?, primaryMTU: Int?) {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return ([], nil, nil)
        }
        defer { freeifaddrs(ifaddrPtr) }

        var vpnSet = Set<String>()
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let ifa = cur.pointee
            let name = String(cString: ifa.ifa_name)
            let flags = Int32(ifa.ifa_flags)
            let isUpRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)

            if isUpRunning,
               (name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp")),
               let sa = ifa.ifa_addr {
                let family = Int32(sa.pointee.sa_family)
                if family == AF_INET {
                    var sin = sockaddr_in()
                    memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                    let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
                    let firstOctet = (ip >> 24) & 0xFF
                    // Ignore loopback 127.x and link-local 169.254.x
                    if firstOctet != 127 && !((ip >> 16) == 0xA9FE) && ip != 0 {
                        vpnSet.insert(name)
                    }
                } else if family == AF_INET6 {
                    var sin6 = sockaddr_in6()
                    memcpy(&sin6, sa, MemoryLayout<sockaddr_in6>.size)
                    let bytes = withUnsafeBytes(of: sin6.sin6_addr) { Array($0) }
                    // Ignore link-local fe80::/10 and loopback ::1 (macOS creates fe80:: utun interfaces for Back to My Mac / iCloud Private Relay)
                    let isLinkLocal = (bytes[0] == 0xFE) && ((bytes[1] & 0xC0) == 0x80)
                    let isLoopback = bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1
                    let isZero = bytes.allSatisfy({ $0 == 0 })
                    if !isLinkLocal && !isLoopback && !isZero {
                        vpnSet.insert(name)
                    }
                }
            }
            ptr = ifa.ifa_next
        }

        let sortedVPNs = vpnSet.sorted()
        var minMTU: Int?
        for iface in sortedVPNs {
            if let mtu = interfaceMTU(iface), mtu >= 576 {
                minMTU = minMTU.map { min($0, mtu) } ?? mtu
            }
        }
        let pMTU = interfaceMTU(primaryInterface)
        return (sortedVPNs, minMTU, pMTU)
    }

    private static func interfaceMTU(_ name: String) -> Int? {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var ifr = ifreq()
        let nameBytes = Array(name.utf8)
        guard nameBytes.count < MemoryLayout.size(ofValue: ifr.ifr_name) else { return nil }
        withUnsafeMutableBytes(of: &ifr.ifr_name) { dst in
            for i in 0..<nameBytes.count {
                dst[i] = nameBytes[i]
            }
        }
        // SIOCGIFMTU on macOS = 0xC0206933
        let SIOCGIFMTU: UInt = 0xC0206933
        guard Darwin.ioctl(fd, SIOCGIFMTU, &ifr) == 0 else { return nil }
        return Int(ifr.ifr_ifru.ifru_mtu)
    }

    private static func parseScutilDNS() -> (globalServers: [String], searchDomains: [String], scoped: [(domain: String, servers: [String])]) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/scutil")
        proc.arguments = ["--dns"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else {
            return ([], [], [])
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8) else {
            return ([], [], [])
        }

        var globalServers: [String] = []
        var searchDomains: [String] = []
        var scoped: [(domain: String, servers: [String])] = []

        var curDomain: String?
        var curServers: [String] = []
        var inScopedSection = false

        func flushResolver() {
            guard !curServers.isEmpty else { return }
            if let d = curDomain, !d.isEmpty {
                scoped.append((domain: d.lowercased(), servers: curServers))
            } else if !inScopedSection {
                for s in curServers where !globalServers.contains(s) {
                    globalServers.append(s)
                }
            }
            curDomain = nil
            curServers = []
        }

        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("DNS configuration (for scoped queries)") {
                flushResolver()
                inScopedSection = true
                continue
            }
            if line.hasPrefix("resolver #") {
                flushResolver()
                continue
            }
            if line.hasPrefix("domain   :") || line.hasPrefix("domain :") || line.hasPrefix("domain:") {
                if let colon = line.firstIndex(of: ":") {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty { curDomain = val }
                }
            } else if line.hasPrefix("search domain[") {
                if let colon = line.firstIndex(of: ":") {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty && !searchDomains.contains(val) {
                        searchDomains.append(val)
                    }
                }
            } else if line.hasPrefix("nameserver[") {
                if let colon = line.firstIndex(of: ":") {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty && !val.contains("%") && !curServers.contains(val) {
                        curServers.append(val)
                    }
                }
            }
        }
        flushResolver()

        return (globalServers, searchDomains, scoped)
    }

    // MARK: - VSOCK Port 5003: Host-Native DNS Proxy

    public func handleDNSConnection(_ connection: VZVirtioSocketConnection) {
        ioQueue.async { [weak self] in
            // Retain `connection` for the entire lifetime of the handler!
            defer { connection.close() }
            guard let self else { return }
            let fd = connection.fileDescriptor
            var nosig: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

            while true {
                guard let lenBytes = Self.readExact(fd: fd, count: 2) else { break }
                let msgLen = (Int(lenBytes[0]) << 8) | Int(lenBytes[1])
                if msgLen < 12 || msgLen > 65535 { break }
                guard let query = Self.readExact(fd: fd, count: msgLen) else { break }

                let response = self.resolveDNSQuery(query)
                let respLen = min(response.count, 65535)
                var out = Data(capacity: 2 + respLen)
                out.append(UInt8((respLen >> 8) & 0xFF))
                out.append(UInt8(respLen & 0xFF))
                out.append(response.prefix(respLen))
                if !Self.writeAll(fd: fd, data: out) { break }
            }
        }
    }

    private func resolveDNSQuery(_ query: Data) -> Data {
        guard let parsed = Self.parseDNSQuestion(query) else {
            return forwardRawDNS(query, qname: "") ?? Self.buildErrorResponse(query: query, rcode: 1)
        }

        // For standard IN A / AAAA lookups, resolve via macOS native `getaddrinfo` (mDNSResponder),
        // which honors ALL macOS VPN split-DNS, Tailscale MagicDNS, Cisco AnyConnect, GlobalProtect,
        // WireGuard DNS, mDNS `.local`, and macOS `/etc/hosts`!
        if parsed.qclass == 1 && (parsed.qtype == 1 || parsed.qtype == 28) {
            let family = parsed.qtype == 1 ? AF_INET : AF_INET6
            let addrs = Self.resolveViaMacOSGetAddrInfo(host: parsed.qname, family: family)
            if !addrs.isEmpty {
                return Self.buildAddressResponse(query: query, questionEndOffset: parsed.questionEndOffset, qtype: parsed.qtype, addresses: addrs)
            }
            // If AAAA returned empty, verify whether IPv4 A exists so we return NOERROR (0 answers) instead of NXDOMAIN!
            if parsed.qtype == 28 {
                let v4 = Self.resolveViaMacOSGetAddrInfo(host: parsed.qname, family: AF_INET)
                if !v4.isEmpty {
                    return Self.buildAddressResponse(query: query, questionEndOffset: parsed.questionEndOffset, qtype: 28, addresses: [])
                }
            } else {
                let v6 = Self.resolveViaMacOSGetAddrInfo(host: parsed.qname, family: AF_INET6)
                if !v6.isEmpty {
                    return Self.buildAddressResponse(query: query, questionEndOffset: parsed.questionEndOffset, qtype: 1, addresses: [])
                }
            }
            // Fall through to raw UDP forwarder to obtain authoritative NXDOMAIN / CNAME / SOA if reachable
            if let forwarded = forwardRawDNS(query, qname: parsed.qname) {
                return forwarded
            }
            return Self.buildErrorResponse(query: query, rcode: 3) // NXDOMAIN
        }

        // Non-A/AAAA record types (TXT, SRV, MX, PTR, NS, CNAME, HTTPS, etc.): forward raw UDP from macOS host
        if let forwarded = forwardRawDNS(query, qname: parsed.qname) {
            return forwarded
        }
        return Self.buildErrorResponse(query: query, rcode: 2) // SERVFAIL
    }

    private func upstreamServersFor(qname: String) -> [String] {
        let lower = qname.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let (scoped, global) = lock.withLock { (self.scopedResolvers, self.currentSnapshot.dnsServers) }

        var candidates: [String] = []
        if !lower.isEmpty {
            // Longest suffix match first for split-DNS VPN domains
            let matching = scoped
                .filter { lower == $0.domain || lower.hasSuffix(".\($0.domain)") }
                .sorted { $0.domain.count > $1.domain.count }
            for m in matching {
                for s in m.servers where !candidates.contains(s) {
                    candidates.append(s)
                }
            }
        }
        for s in global where !candidates.contains(s) {
            candidates.append(s)
        }
        for fallback in ["1.1.1.1", "8.8.8.8"] where !candidates.contains(fallback) {
            candidates.append(fallback)
        }
        return candidates
    }

    private func forwardRawDNS(_ query: Data, qname: String) -> Data? {
        let servers = upstreamServersFor(qname: qname)
        for server in servers.prefix(4) {
            if let resp = Self.udpDNSExchange(server: server, query: query, timeoutSeconds: 2) {
                return resp
            }
        }
        return nil
    }

    private static func udpDNSExchange(server: String, query: Data, timeoutSeconds: Int) -> Data? {
        let isIPv6 = server.contains(":")
        let fd = Darwin.socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let sent: Int
        if isIPv6 {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = UInt16(53).bigEndian
            guard inet_pton(AF_INET6, server, &sin6.sin6_addr) == 1 else { return nil }
            sent = query.withUnsafeBytes { raw in
                withUnsafePointer(to: &sin6) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
            }
        } else {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = UInt16(53).bigEndian
            guard inet_pton(AF_INET, server, &sin.sin_addr) == 1 else { return nil }
            sent = query.withUnsafeBytes { raw in
                withUnsafePointer(to: &sin) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.sendto(fd, raw.baseAddress, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        guard sent == query.count else { return nil }

        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n >= 12 else { return nil }
        return Data(buf[0..<n])
    }

    private static func resolveViaMacOSGetAddrInfo(host: String, family: Int32) -> [Data] {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else {
            return []
        }
        defer { freeaddrinfo(first) }

        var results: [Data] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let node = cur {
            let ai = node.pointee
            if ai.ai_family == AF_INET, let sa = ai.ai_addr {
                var sin = sockaddr_in()
                memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                let d = withUnsafeBytes(of: &sin.sin_addr) { Data($0) }
                if d.count == 4 && !results.contains(d) {
                    results.append(d)
                }
            } else if ai.ai_family == AF_INET6, let sa = ai.ai_addr {
                var sin6 = sockaddr_in6()
                memcpy(&sin6, sa, MemoryLayout<sockaddr_in6>.size)
                let d = withUnsafeBytes(of: &sin6.sin6_addr) { Data($0) }
                if d.count == 16 && !results.contains(d) {
                    results.append(d)
                }
            }
            cur = ai.ai_next
        }
        return results
    }

    private struct ParsedDNSQuestion {
        let qname: String
        let qtype: UInt16
        let qclass: UInt16
        let questionEndOffset: Int
    }

    private static func parseDNSQuestion(_ packet: Data) -> ParsedDNSQuestion? {
        guard packet.count >= 17 else { return nil }
        let qdCount = (UInt16(packet[4]) << 8) | UInt16(packet[5])
        guard qdCount >= 1 else { return nil }

        var idx = 12
        var labels: [String] = []
        while idx < packet.count {
            let len = Int(packet[idx])
            idx += 1
            if len == 0 { break }
            if (len & 0xC0) != 0 { return nil } // unsupported compression in question
            guard idx + len <= packet.count else { return nil }
            let labelData = packet[idx..<(idx + len)]
            guard let label = String(data: labelData, encoding: .utf8) else { return nil }
            labels.append(label)
            idx += len
        }
        guard idx + 4 <= packet.count else { return nil }
        let qtype = (UInt16(packet[idx]) << 8) | UInt16(packet[idx + 1])
        let qclass = (UInt16(packet[idx + 2]) << 8) | UInt16(packet[idx + 3])
        return ParsedDNSQuestion(
            qname: labels.joined(separator: "."),
            qtype: qtype,
            qclass: qclass,
            questionEndOffset: idx + 4
        )
    }

    private static func buildAddressResponse(query: Data, questionEndOffset: Int, qtype: UInt16, addresses: [Data]) -> Data {
        let ansCount = UInt16(min(addresses.count, 16))
        var out = Data(capacity: questionEndOffset + Int(ansCount) * 32)
        // Header (12 bytes)
        out.append(query[0])
        out.append(query[1])
        let rdBit: UInt8 = query[2] & 0x01
        out.append(0x80 | rdBit) // QR=1, Opcode=0, AA=0, TC=0, RD=copied
        out.append(0x80)         // RA=1, Z=0, RCODE=0 (NOERROR)
        out.append(0x00); out.append(0x01) // QDCOUNT = 1
        out.append(UInt8((ansCount >> 8) & 0xFF)); out.append(UInt8(ansCount & 0xFF))
        out.append(0x00); out.append(0x00) // NSCOUNT = 0
        out.append(0x00); out.append(0x00) // ARCOUNT = 0

        // Copy exact Question section
        out.append(query[12..<questionEndOffset])

        // Answer RRs
        for addr in addresses.prefix(Int(ansCount)) {
            out.append(0xC0); out.append(0x0C) // Pointer to QNAME at offset 12
            out.append(UInt8((qtype >> 8) & 0xFF)); out.append(UInt8(qtype & 0xFF))
            out.append(0x00); out.append(0x01) // CLASS = IN
            out.append(0x00); out.append(0x00); out.append(0x00); out.append(0x3C) // TTL = 60s
            let rdlen = UInt16(addr.count)
            out.append(UInt8((rdlen >> 8) & 0xFF)); out.append(UInt8(rdlen & 0xFF))
            out.append(addr)
        }
        return out
    }

    private static func buildErrorResponse(query: Data, rcode: UInt8) -> Data {
        guard query.count >= 12 else { return Data() }
        var out = Data(capacity: query.count)
        out.append(query[0])
        out.append(query[1])
        let rdBit: UInt8 = query[2] & 0x01
        out.append(0x80 | rdBit)
        out.append(0x80 | (rcode & 0x0F))
        // Copy QDCOUNT from query, zero answer/authority/additional
        out.append(query[4]); out.append(query[5])
        out.append(0x00); out.append(0x00)
        out.append(0x00); out.append(0x00)
        out.append(0x00); out.append(0x00)
        if let parsed = parseDNSQuestion(query) {
            out.append(query[12..<parsed.questionEndOffset])
        }
        return out
    }

    // MARK: - VSOCK Port 5004: Transparent Host-Socket TCP Tunnel

    public func handleTCPTunnelConnection(_ connection: VZVirtioSocketConnection) {
        ioQueue.async {
            // Retain `connection` for the entire lifetime of the TCP session!
            defer { connection.close() }
            let vsockFD = connection.fileDescriptor
            var nosig: Int32 = 1
            setsockopt(vsockFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

            // Read connect header: [addrType(1) | addr(4 or 16) | port(2 BE)]
            guard let typeByte = Self.readExact(fd: vsockFD, count: 1) else { return }
            let addrType = typeByte[0]
            let addrLen: Int
            if addrType == 1 {
                addrLen = 4
            } else if addrType == 4 {
                addrLen = 16
            } else {
                _ = Self.writeAll(fd: vsockFD, data: Data([0xFF]))
                return
            }

            guard let addrBytes = Self.readExact(fd: vsockFD, count: addrLen),
                  let portBytes = Self.readExact(fd: vsockFD, count: 2) else {
                return
            }
            let port = (UInt16(portBytes[0]) << 8) | UInt16(portBytes[1])

            // Open native macOS TCP socket (routes through active macOS VPN / utun / split-tunnel / firewall!)
            let (remoteFD, errStatus) = Self.connectNativeTCP(addrType: addrType, addrBytes: addrBytes, port: port, timeoutMS: 15000)
            guard remoteFD >= 0 else {
                _ = Self.writeAll(fd: vsockFD, data: Data([errStatus]))
                return
            }
            defer { Darwin.close(remoteFD) }

            // Reply OK (0x00)
            guard Self.writeAll(fd: vsockFD, data: Data([0x00])) else { return }

            // Full-duplex bidirectional splice with clean half-close propagation
            let group = DispatchGroup()

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                Self.splice(from: vsockFD, to: remoteFD)
                Darwin.shutdown(remoteFD, SHUT_WR)
            }

            Self.splice(from: remoteFD, to: vsockFD)
            Darwin.shutdown(vsockFD, SHUT_WR)

            group.wait()
        }
    }

    private static func connectNativeTCP(addrType: UInt8, addrBytes: Data, port: UInt16, timeoutMS: Int32) -> (Int32, UInt8) {
        let family = addrType == 1 ? AF_INET : AF_INET6
        let fd = Darwin.socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return (-1, 0xFF) }

        var nosig: Int32 = 1
        var nodelay: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &nodelay, socklen_t(MemoryLayout<Int32>.size))

        // Non-blocking connect with poll() timeout
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let rc: Int32
        if addrType == 1 {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = port.bigEndian
            addrBytes.withUnsafeBytes { raw in
                _ = memcpy(&sin.sin_addr, raw.baseAddress!, 4)
            }
            rc = withUnsafePointer(to: &sin) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        } else {
            var sin6 = sockaddr_in6()
            sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            sin6.sin6_family = sa_family_t(AF_INET6)
            sin6.sin6_port = port.bigEndian
            addrBytes.withUnsafeBytes { raw in
                _ = memcpy(&sin6.sin6_addr, raw.baseAddress!, 16)
            }
            rc = withUnsafePointer(to: &sin6) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }

        if rc != 0 {
            let err = errno
            if err != EINPROGRESS {
                Darwin.close(fd)
                return (-1, mapErrno(err))
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let prc = Darwin.poll(&pfd, 1, timeoutMS)
            if prc <= 0 {
                Darwin.close(fd)
                return (-1, prc == 0 ? 0x03 : 0xFF)
            }
            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
            if soErr != 0 {
                Darwin.close(fd)
                return (-1, mapErrno(soErr))
            }
        }

        // Restore blocking mode for clean splice
        _ = fcntl(fd, F_SETFL, origFlags)
        return (fd, 0x00)
    }

    private static func mapErrno(_ err: Int32) -> UInt8 {
        switch err {
        case ECONNREFUSED: return 0x01
        case ENETUNREACH, EHOSTUNREACH: return 0x02
        case ETIMEDOUT: return 0x03
        default: return 0xFF
        }
    }

    private static func splice(from srcFD: Int32, to dstFD: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.read(srcFD, &buf, buf.count)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            var written = 0
            while written < n {
                let w = buf.withUnsafeBytes { raw -> Int in
                    let base = raw.baseAddress!.advanced(by: written)
                    return Darwin.write(dstFD, base, n - written)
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
