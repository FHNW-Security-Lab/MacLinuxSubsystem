//go:build linux

package main

import (
	"encoding/binary"
	"fmt"
	"io"
	"log"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
	"unsafe"
)

const (
	guestDNSAddr  = "127.0.53.1:53"
	guestDNSIP    = "127.0.53.1"
	guestTCPPort  = 15080
	solIP         = 0
	solIPv6       = 41
	soOriginalDst = 80
)

var (
	vpnNetMu         sync.Mutex
	vpnServicesReady bool
	vpnProxyActive   bool
)

// startVPNNetworkServices starts the local DNS forwarder (127.0.0.54:53 -> VSOCK 5003)
// and transparent TCP redirect proxy (:15080 -> VSOCK 5004) in background goroutines.
func startVPNNetworkServices() {
	vpnNetMu.Lock()
	if vpnServicesReady {
		vpnNetMu.Unlock()
		return
	}
	vpnServicesReady = true
	vpnNetMu.Unlock()

	go serveLocalDNSUDP()
	go serveLocalDNSTCP()
	go serveTransparentTCP("tcp4", fmt.Sprintf("127.0.0.1:%d", guestTCPPort))
	go serveTransparentTCP("tcp6", fmt.Sprintf("[::1]:%d", guestTCPPort))
}

// applyHostNetworkConfig applies live network/VPN settings pushed from the macOS host:
// - Configures `/etc/resolv.conf` (and x86_64 root) with either local macOS DNS bridge (`127.0.0.54`) or direct nameservers
// - Enables/disables nftables/iptables transparent TCP redirection through macOS host sockets (VSOCK 5004)
// - Adjusts guest interface MTU & enables TCP MTU probing to prevent VPN path-MTU blackholes
func applyHostNetworkConfig(vpnHostNet bool, dnsServers []string, searchDomains []string, mtu int) {
	startVPNNetworkServices()

	if mtu >= 1280 && mtu <= 1500 {
		applyGuestMTU(mtu)
	}

	if vpnHostNet {
		if err := enableTransparentTCPRedirect(); err != nil {
			log.Printf("VPN transparent TCP redirect setup failed (%v); falling back to direct vmnet", err)
			vpnNetMu.Lock()
			vpnProxyActive = false
			vpnNetMu.Unlock()
			writeGuestResolvConfWithSearch(dnsServers, searchDomains)
			return
		}
		vpnNetMu.Lock()
		vpnProxyActive = true
		vpnNetMu.Unlock()
		// Point Linux DNS at our VSOCK host-DNS bridge so macOS mDNSResponder / split-DNS / VPN DNS work natively!
		writeGuestResolvConfWithSearch([]string{guestDNSIP}, searchDomains)
		log.Printf("Enabled macOS Host/VPN networking (DNS=%s -> VSOCK:%d, TCP -> VSOCK:%d, MTU=%d, search=%v)",
			guestDNSIP, portDNS, portTCPTunnel, mtu, searchDomains)
	} else {
		disableTransparentTCPRedirect()
		vpnNetMu.Lock()
		vpnProxyActive = false
		vpnNetMu.Unlock()
		writeGuestResolvConfWithSearch(dnsServers, searchDomains)
		log.Printf("Direct vmnet networking active (DNS=%v, MTU=%d, search=%v)", dnsServers, mtu, searchDomains)
	}
}

func writeGuestResolvConfWithSearch(servers []string, searchDomains []string) {
	var sb strings.Builder
	if len(searchDomains) > 0 {
		clean := make([]string, 0, len(searchDomains))
		for _, d := range searchDomains {
			d = strings.TrimSpace(d)
			if d != "" && !strings.ContainsAny(d, " \t\r\n") {
				clean = append(clean, d)
			}
		}
		if len(clean) > 0 {
			sb.WriteString("search ")
			sb.WriteString(strings.Join(clean, " "))
			sb.WriteByte('\n')
		}
	}
	for _, s := range servers {
		s = strings.TrimSpace(s)
		if s != "" {
			sb.WriteString("nameserver ")
			sb.WriteString(s)
			sb.WriteByte('\n')
		}
	}
	sb.WriteString("options timeout:2 attempts:2\n")
	content := []byte(sb.String())

	_ = os.Remove("/etc/resolv.conf")
	_ = os.WriteFile("/etc/resolv.conf", content, 0o644)
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		dst := filepath.Join(x86RootDir, "etc/resolv.conf")
		_ = os.Remove(dst)
		_ = os.WriteFile(dst, content, 0o644)
	}
}

func applyGuestMTU(mtu int) {
	// Enable TCP Path MTU probing to prevent stalls across VPN tunnels
	_ = os.WriteFile("/proc/sys/net/ipv4/tcp_mtu_probing", []byte("1\n"), 0o644)

	out, err := exec.Command("/usr/sbin/ip", "-o", "route", "show", "default").Output()
	if err != nil {
		out, err = exec.Command("/sbin/ip", "-o", "route", "show", "default").Output()
	}
	if err != nil {
		return
	}
	fields := strings.Fields(string(out))
	iface := ""
	for i := 0; i+1 < len(fields); i++ {
		if fields[i] == "dev" {
			iface = fields[i+1]
			break
		}
	}
	if iface == "" {
		return
	}
	_ = exec.Command("/usr/sbin/ip", "link", "set", "dev", iface, "mtu", fmt.Sprintf("%d", mtu)).Run()
}

// MARK: - nftables / iptables Transparent TCP Redirection

func enableTransparentTCPRedirect() error {
	// Try nftables first (clean isolated table, works on Ubuntu 26.04 & Debian 13)
	if nftPath, err := exec.LookPath("nft"); err == nil {
		// Load kernel modules best-effort
		for _, mod := range []string{"nf_nat", "nft_chain_nat", "nft_redir"} {
			_ = exec.Command("/sbin/modprobe", mod).Run()
		}
		_ = exec.Command(nftPath, "delete", "table", "ip", "mlt_vpn").Run()
		_ = exec.Command(nftPath, "delete", "table", "ip6", "mlt_vpn").Run()

		rulesV4 := fmt.Sprintf(`
table ip mlt_vpn {
	chain output {
		type nat hook output priority -100; policy accept;
		fib daddr type local return
		ip daddr 127.0.0.0/8 return
		ip daddr 169.254.0.0/16 return
		ip daddr 224.0.0.0/4 return
		ip daddr 255.255.255.255 return
		tcp dport 1-65535 redirect to :%d
	}
}
`, guestTCPPort)
		cmd := exec.Command(nftPath, "-f", "-")
		cmd.Stdin = strings.NewReader(rulesV4)
		if out, err := cmd.CombinedOutput(); err == nil {
			// Also configure IPv6 redirect best-effort
			rulesV6 := fmt.Sprintf(`
table ip6 mlt_vpn {
	chain output {
		type nat hook output priority -100; policy accept;
		fib daddr type local return
		ip6 daddr ::1/128 return
		ip6 daddr fe80::/10 return
		ip6 daddr ff00::/8 return
		tcp dport 1-65535 redirect to :%d
	}
}
`, guestTCPPort)
			cmd6 := exec.Command(nftPath, "-f", "-")
			cmd6.Stdin = strings.NewReader(rulesV6)
			_ = cmd6.Run()
			return nil
		} else {
			log.Printf("nft IPv4 NAT setup failed (%v: %s), trying iptables fallback", err, strings.TrimSpace(string(out)))
		}
	}

	// Fallback: iptables -t nat
	iptPath, err := exec.LookPath("iptables")
	if err != nil {
		return fmt.Errorf("neither nft nor iptables available")
	}
	_ = exec.Command(iptPath, "-t", "nat", "-D", "OUTPUT", "-p", "tcp", "-j", "MLT_VPN_OUT").Run()
	_ = exec.Command(iptPath, "-t", "nat", "-F", "MLT_VPN_OUT").Run()
	_ = exec.Command(iptPath, "-t", "nat", "-X", "MLT_VPN_OUT").Run()

	cmds := [][]string{
		{"-t", "nat", "-N", "MLT_VPN_OUT"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-d", "127.0.0.0/8", "-j", "RETURN"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-d", "169.254.0.0/16", "-j", "RETURN"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-d", "224.0.0.0/4", "-j", "RETURN"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-d", "255.255.255.255", "-j", "RETURN"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-m", "addrtype", "--dst-type", "LOCAL", "-j", "RETURN"},
		{"-t", "nat", "-A", "MLT_VPN_OUT", "-p", "tcp", "-j", "REDIRECT", "--to-ports", fmt.Sprintf("%d", guestTCPPort)},
		{"-t", "nat", "-A", "OUTPUT", "-p", "tcp", "-j", "MLT_VPN_OUT"},
	}
	for _, args := range cmds {
		if out, err := exec.Command(iptPath, args...).CombinedOutput(); err != nil {
			return fmt.Errorf("iptables %v: %v (%s)", args, err, strings.TrimSpace(string(out)))
		}
	}
	return nil
}

func disableTransparentTCPRedirect() {
	if nftPath, err := exec.LookPath("nft"); err == nil {
		_ = exec.Command(nftPath, "delete", "table", "ip", "mlt_vpn").Run()
		_ = exec.Command(nftPath, "delete", "table", "ip6", "mlt_vpn").Run()
	}
	if iptPath, err := exec.LookPath("iptables"); err == nil {
		_ = exec.Command(iptPath, "-t", "nat", "-D", "OUTPUT", "-p", "tcp", "-j", "MLT_VPN_OUT").Run()
		_ = exec.Command(iptPath, "-t", "nat", "-F", "MLT_VPN_OUT").Run()
		_ = exec.Command(iptPath, "-t", "nat", "-X", "MLT_VPN_OUT").Run()
	}
}

// MARK: - Local DNS Forwarder (127.0.0.54:53 UDP + TCP -> macOS Host VSOCK 5003)

func exchangeDNSWithHost(query []byte) ([]byte, error) {
	if len(query) < 12 || len(query) > 65535 {
		return nil, fmt.Errorf("invalid dns query size: %d", len(query))
	}
	vsockFD, err := dialVSOCK(vmAddrCIDHost, portDNS)
	if err != nil {
		return nil, err
	}
	defer syscall.Close(vsockFD)

	var hdr [2]byte
	binary.BigEndian.PutUint16(hdr[:], uint16(len(query)))
	if err := fdWriteAll(vsockFD, hdr[:]); err != nil {
		return nil, err
	}
	if err := fdWriteAll(vsockFD, query); err != nil {
		return nil, err
	}
	if err := fdReadExact(vsockFD, hdr[:]); err != nil {
		return nil, err
	}
	respLen := int(binary.BigEndian.Uint16(hdr[:]))
	if respLen < 12 || respLen > 65535 {
		return nil, fmt.Errorf("invalid dns response size: %d", respLen)
	}
	resp := make([]byte, respLen)
	if err := fdReadExact(vsockFD, resp); err != nil {
		return nil, err
	}
	return resp, nil
}

func serveLocalDNSUDP() {
	pc, err := net.ListenPacket("udp4", guestDNSAddr)
	if err != nil {
		log.Printf("Failed to listen UDP DNS on %s: %v", guestDNSAddr, err)
		return
	}
	defer pc.Close()
	log.Printf("Host-VPN DNS UDP bridge listening on %s -> VSOCK port %d", guestDNSAddr, portDNS)

	buf := make([]byte, 4096)
	for {
		n, addr, err := pc.ReadFrom(buf)
		if err != nil {
			continue
		}
		query := make([]byte, n)
		copy(query, buf[:n])
		go func(q []byte, client net.Addr) {
			resp, err := exchangeDNSWithHost(q)
			if err != nil {
				return
			}
			_, _ = pc.WriteTo(resp, client)
		}(query, addr)
	}
}

func serveLocalDNSTCP() {
	ln, err := net.Listen("tcp4", guestDNSAddr)
	if err != nil {
		log.Printf("Failed to listen TCP DNS on %s: %v", guestDNSAddr, err)
		return
	}
	defer ln.Close()

	for {
		conn, err := ln.Accept()
		if err != nil {
			continue
		}
		go func(c net.Conn) {
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(10 * time.Second))
			var hdr [2]byte
			for {
				if _, err := io.ReadFull(c, hdr[:]); err != nil {
					return
				}
				qlen := int(binary.BigEndian.Uint16(hdr[:]))
				if qlen < 12 || qlen > 65535 {
					return
				}
				q := make([]byte, qlen)
				if _, err := io.ReadFull(c, q); err != nil {
					return
				}
				resp, err := exchangeDNSWithHost(q)
				if err != nil {
					return
				}
				binary.BigEndian.PutUint16(hdr[:], uint16(len(resp)))
				if _, err := c.Write(hdr[:]); err != nil {
					return
				}
				if _, err := c.Write(resp); err != nil {
					return
				}
			}
		}(conn)
	}
}

// MARK: - Transparent TCP Proxy (:15080 -> macOS Host VSOCK 5004)

func serveTransparentTCP(network, listenAddr string) {
	ln, err := net.Listen(network, listenAddr)
	if err != nil {
		log.Printf("Transparent TCP proxy (%s %s) listen skipped: %v", network, listenAddr, err)
		return
	}
	defer ln.Close()
	log.Printf("Host-VPN transparent TCP proxy listening on %s -> VSOCK port %d", listenAddr, portTCPTunnel)

	for {
		conn, err := ln.Accept()
		if err != nil {
			continue
		}
		go handleTransparentTCPClient(conn.(*net.TCPConn), network == "tcp6")
	}
}

func getOriginalDst(tc *net.TCPConn, isIPv6 bool) (addrType byte, ipBytes []byte, port uint16, err error) {
	rawConn, err := tc.SyscallConn()
	if err != nil {
		return 0, nil, 0, err
	}

	var ctlErr error
	if err := rawConn.Control(func(fd uintptr) {
		if !isIPv6 {
			var sa syscall.RawSockaddrInet4
			saLen := uint32(unsafe.Sizeof(sa))
			_, _, errno := syscall.Syscall6(
				syscall.SYS_GETSOCKOPT,
				fd,
				uintptr(solIP),
				uintptr(soOriginalDst),
				uintptr(unsafe.Pointer(&sa)),
				uintptr(unsafe.Pointer(&saLen)),
				0,
			)
			if errno != 0 {
				ctlErr = errno
				return
			}
			addrType = 1
			ipBytes = make([]byte, 4)
			copy(ipBytes, sa.Addr[:])
			p := (*[2]byte)(unsafe.Pointer(&sa.Port))
			port = binary.BigEndian.Uint16(p[:])
		} else {
			var sa syscall.RawSockaddrInet6
			saLen := uint32(unsafe.Sizeof(sa))
			_, _, errno := syscall.Syscall6(
				syscall.SYS_GETSOCKOPT,
				fd,
				uintptr(solIPv6),
				uintptr(soOriginalDst),
				uintptr(unsafe.Pointer(&sa)),
				uintptr(unsafe.Pointer(&saLen)),
				0,
			)
			if errno != 0 {
				ctlErr = errno
				return
			}
			addrType = 4
			ipBytes = make([]byte, 16)
			copy(ipBytes, sa.Addr[:])
			p := (*[2]byte)(unsafe.Pointer(&sa.Port))
			port = binary.BigEndian.Uint16(p[:])
		}
	}); err != nil {
		return 0, nil, 0, err
	}
	if ctlErr != nil {
		return 0, nil, 0, ctlErr
	}
	return addrType, ipBytes, port, nil
}

func handleTransparentTCPClient(client *net.TCPConn, isIPv6 bool) {
	defer client.Close()
	_ = client.SetNoDelay(true)

	addrType, ipBytes, port, err := getOriginalDst(client, isIPv6)
	if err != nil || port == 0 {
		return
	}
	// Prevent accidental self-loop
	if port == guestTCPPort && net.IP(ipBytes).IsLoopback() {
		return
	}

	vsockFD, err := dialVSOCK(vmAddrCIDHost, portTCPTunnel)
	if err != nil {
		return
	}
	defer syscall.Close(vsockFD)

	// Send connect header: [addrType(1) | ip(4 or 16) | port(2 BE)]
	header := make([]byte, 1+len(ipBytes)+2)
	header[0] = addrType
	copy(header[1:], ipBytes)
	binary.BigEndian.PutUint16(header[1+len(ipBytes):], port)
	if err := fdWriteAll(vsockFD, header); err != nil {
		return
	}

	// Read 1-byte connect status from macOS host
	var status [1]byte
	if err := fdReadExact(vsockFD, status[:]); err != nil || status[0] != 0x00 {
		// Send RST on connect failure when possible so guest gets immediate connection refused/reset
		_ = client.SetLinger(0)
		return
	}

	// Bidirectional splice between client TCPConn and host VSOCK FD
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		buf := make([]byte, 65536)
		for {
			n, rerr := client.Read(buf)
			if n > 0 {
				if werr := fdWriteAll(vsockFD, buf[:n]); werr != nil {
					break
				}
			}
			if rerr != nil {
				break
			}
		}
		_ = syscall.Shutdown(vsockFD, syscall.SHUT_WR)
	}()

	buf := make([]byte, 65536)
	for {
		n, rerr := syscall.Read(vsockFD, buf)
		if n > 0 {
			if _, werr := client.Write(buf[:n]); werr != nil {
				break
			}
		}
		if rerr != nil {
			if rerr == syscall.EINTR {
				continue
			}
			break
		}
		if n == 0 {
			break
		}
	}
	_ = client.CloseWrite()
	wg.Wait()
}
