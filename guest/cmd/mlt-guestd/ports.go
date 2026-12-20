//go:build linux

package main

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"log"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

type guestPortInfo struct {
	Port          uint16 `json:"port"`
	ListenAddress string `json:"listenAddress"`
	IPv4          bool   `json:"ipv4"`
	IPv6          bool   `json:"ipv6"`
	ProcessName   string `json:"processName"`
	PID           int    `json:"pid"`
}

var (
	portWatchMu     sync.Mutex
	portWatchStopCh chan struct{}
)

// setAutoWatchPorts starts or stops the lightweight 2-second `/proc/net/tcp{,6}` change watcher.
// Runs ONLY when auto-forward is enabled OR at least one dynamic port forward is active
// (so freed Linux ports immediately close their macOS forward), and stays 0% CPU when idle.
func setAutoWatchPorts(enabled bool, onChange func([]guestPortInfo, string, string)) {
	portWatchMu.Lock()
	defer portWatchMu.Unlock()

	if !enabled {
		if portWatchStopCh != nil {
			close(portWatchStopCh)
			portWatchStopCh = nil
		}
		return
	}

	if portWatchStopCh != nil {
		return // already watching
	}
	stopCh := make(chan struct{})
	portWatchStopCh = stopCh

	go func() {
		var lastSig string
		// Immediate initial push
		ports := scanAllListeningPorts()
		gIP, gwIP := detectGuestNATNetwork()
		lastSig = portListSignature(ports, gIP, gwIP)
		onChange(ports, gIP, gwIP)

		ticker := time.NewTicker(2 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-stopCh:
				return
			case <-ticker.C:
				cur := scanAllListeningPorts()
				curIP, curGW := detectGuestNATNetwork()
				sig := portListSignature(cur, curIP, curGW)
				if sig != lastSig {
					lastSig = sig
					onChange(cur, curIP, curGW)
				}
			}
		}
	}()
}

func portListSignature(ports []guestPortInfo, guestIP, gwIP string) string {
	var sb strings.Builder
	sb.WriteString(guestIP)
	sb.WriteByte('|')
	sb.WriteString(gwIP)
	for _, p := range ports {
		sb.WriteString(fmt.Sprintf(";%d:%s:%t:%t:%s:%d", p.Port, p.ListenAddress, p.IPv4, p.IPv6, p.ProcessName, p.PID))
	}
	return sb.String()
}

// scanAllListeningPorts reads `/proc/net/tcp` and `/proc/net/tcp6` and returns EVERY TCP
// listening port in Linux (regardless of bind IP: 127.0.0.1, 0.0.0.0, NAT IP, LAN/Docker IP, ::1, ::, etc.),
// excluding only `mlt-guestd`'s own internal sockets and systemd-resolved's fixed stub resolvers (`127.0.0.53`/`127.0.0.54`).
func scanAllListeningPorts() []guestPortInfo {
	type rawEntry struct {
		port   uint16
		addr   string
		isIPv6 bool
		inode  string
	}

	var entries []rawEntry
	neededInodes := make(map[string]bool)

	parseFile := func(path string, isIPv6 bool) {
		f, err := os.Open(path)
		if err != nil {
			return
		}
		defer f.Close()
		sc := bufio.NewScanner(f)
		first := true
		for sc.Scan() {
			if first {
				first = false
				continue
			}
			fields := strings.Fields(sc.Text())
			if len(fields) < 10 {
				continue
			}
			// State 0A = TCP_LISTEN
			if fields[3] != "0A" {
				continue
			}
			localParts := strings.SplitN(fields[1], ":", 2)
			if len(localParts) != 2 {
				continue
			}
			portVal, err := strconv.ParseUint(localParts[1], 16, 16)
			if err != nil || portVal == 0 {
				continue
			}
			addrLabel, ok := decodeProcAddr(localParts[0], isIPv6)
			if !ok {
				continue
			}
			// Skip Ubuntu/systemd internal DNS stub listeners (127.0.0.53 / 127.0.0.54)
			if addrLabel == "127.0.0.53" || addrLabel == "127.0.0.54" {
				continue
			}
			inode := fields[9]
			entries = append(entries, rawEntry{
				port:   uint16(portVal),
				addr:   addrLabel,
				isIPv6: isIPv6,
				inode:  inode,
			})
			if inode != "" && inode != "0" {
				neededInodes[inode] = true
			}
		}
	}

	parseFile("/proc/net/tcp", false)
	parseFile("/proc/net/tcp6", true)

	if len(entries) == 0 {
		return []guestPortInfo{}
	}

	inodeOwners := resolveSocketInodes(neededInodes)
	selfPID := os.Getpid()

	byPort := make(map[uint16]*guestPortInfo)
	for _, e := range entries {
		owner := inodeOwners[e.inode]
		// Always hide mlt-guestd's own internal plumbing sockets (e.g., :15080 VPN proxy & 127.0.53.1:53 DNS)
		if owner.pid == selfPID {
			continue
		}

		existing, found := byPort[e.port]
		if !found {
			info := &guestPortInfo{
				Port:          e.port,
				ListenAddress: e.addr,
				IPv4:          !e.isIPv6 || e.addr == "::",
				IPv6:          e.isIPv6,
				ProcessName:   owner.comm,
				PID:           owner.pid,
			}
			byPort[e.port] = info
		} else {
			if !e.isIPv6 {
				existing.IPv4 = true
				if existing.ListenAddress == "::" || existing.ListenAddress == "::1" || e.addr == "127.0.0.1" {
					existing.ListenAddress = e.addr
				}
			} else {
				existing.IPv6 = true
			}
			if existing.ProcessName == "" && owner.comm != "" {
				existing.ProcessName = owner.comm
				existing.PID = owner.pid
			}
		}
	}

	out := make([]guestPortInfo, 0, len(byPort))
	for _, info := range byPort {
		out = append(out, *info)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Port < out[j].Port })
	return out
}

// decodeProcAddr decodes ANY IPv4 or IPv6 hex address from `/proc/net/tcp{,6}` into canonical string form.
func decodeProcAddr(hexAddr string, isIPv6 bool) (string, bool) {
	if !isIPv6 {
		if len(hexAddr) != 8 {
			return "", false
		}
		word, err := strconv.ParseUint(hexAddr, 16, 32)
		if err != nil {
			return "", false
		}
		var ip [4]byte
		binary.LittleEndian.PutUint32(ip[:], uint32(word))
		return net.IP(ip[:]).String(), true
	}

	if len(hexAddr) != 32 {
		return "", false
	}
	var ip [16]byte
	for i := 0; i < 4; i++ {
		word, err := strconv.ParseUint(hexAddr[i*8:(i+1)*8], 16, 32)
		if err != nil {
			return "", false
		}
		binary.LittleEndian.PutUint32(ip[i*4:(i+1)*4], uint32(word))
	}
	nip := net.IP(ip[:])
	if v4 := nip.To4(); v4 != nil {
		return v4.String(), true
	}
	return nip.String(), true
}

type socketOwner struct {
	pid  int
	comm string
}

func resolveSocketInodes(needed map[string]bool) map[string]socketOwner {
	res := make(map[string]socketOwner, len(needed))
	if len(needed) == 0 {
		return res
	}
	procEntries, err := os.ReadDir("/proc")
	if err != nil {
		return res
	}
	for _, pe := range procEntries {
		if !pe.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(pe.Name())
		if err != nil || pid <= 0 {
			continue
		}
		fdDir := filepath.Join("/proc", pe.Name(), "fd")
		fds, err := os.ReadDir(fdDir)
		if err != nil {
			continue
		}
		var comm string
		commLoaded := false
		for _, fd := range fds {
			target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
			if err != nil {
				continue
			}
			if !strings.HasPrefix(target, "socket:[") || !strings.HasSuffix(target, "]") {
				continue
			}
			inode := target[len("socket:[") : len(target)-1]
			if !needed[inode] {
				continue
			}
			if !commLoaded {
				commLoaded = true
				if raw, err := os.ReadFile(filepath.Join("/proc", pe.Name(), "comm")); err == nil {
					comm = strings.TrimSpace(string(raw))
				}
			}
			res[inode] = socketOwner{pid: pid, comm: comm}
			if len(res) >= len(needed) {
				return res
			}
		}
	}
	return res
}

// detectGuestNATNetwork returns the guest's primary non-loopback IPv4 address (e.g. 192.168.64.2)
// and default gateway IP (e.g. 192.168.64.1) from Go net interfaces and `/proc/net/route`.
func detectGuestNATNetwork() (guestIP string, gatewayIP string) {
	var defaultIface string
	if f, err := os.Open("/proc/net/route"); err == nil {
		sc := bufio.NewScanner(f)
		first := true
		for sc.Scan() {
			if first {
				first = false
				continue
			}
			fields := strings.Fields(sc.Text())
			if len(fields) >= 3 && fields[1] == "00000000" {
				defaultIface = fields[0]
				if gwWord, err := strconv.ParseUint(fields[2], 16, 32); err == nil && gwWord != 0 {
					var b [4]byte
					binary.LittleEndian.PutUint32(b[:], uint32(gwWord))
					gatewayIP = net.IP(b[:]).String()
				}
				break
			}
		}
		f.Close()
	}

	ifaces, err := net.Interfaces()
	if err != nil {
		return guestIP, gatewayIP
	}
	for _, iface := range ifaces {
		if (iface.Flags&net.FlagUp) == 0 || (iface.Flags&net.FlagLoopback) != 0 {
			continue
		}
		if defaultIface != "" && iface.Name != defaultIface {
			continue
		}
		addrs, err := iface.Addrs()
		if err != nil {
			continue
		}
		for _, a := range addrs {
			if ipnet, ok := a.(*net.IPNet); ok {
				if v4 := ipnet.IP.To4(); v4 != nil && !v4.IsLoopback() {
					guestIP = v4.String()
					return guestIP, gatewayIP
				}
			}
		}
	}
	for _, iface := range ifaces {
		if (iface.Flags&net.FlagUp) == 0 || (iface.Flags&net.FlagLoopback) != 0 {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, a := range addrs {
			if ipnet, ok := a.(*net.IPNet); ok {
				if v4 := ipnet.IP.To4(); v4 != nil && !v4.IsLoopback() {
					guestIP = v4.String()
					return guestIP, gatewayIP
				}
			}
		}
	}
	return guestIP, gatewayIP
}

// MARK: - VSOCK Port 5006: Host -> Guest Port Forwarding Server

func servePortForwardVSOCK() {
	ln, err := listenVSOCK(portForward)
	if err != nil {
		log.Printf("Failed to listen on port-forward VSOCK port %d: %v", portForward, err)
		return
	}
	defer ln.Close()
	log.Printf("Host -> Guest port forwarding VSOCK server listening on port %d", portForward)

	for {
		fd, err := ln.Accept()
		if err != nil {
			log.Printf("Port-forward VSOCK accept error: %v", err)
			continue
		}
		go handlePortForwardClient(fd)
	}
}

func handlePortForwardClient(vsockFD int) {
	defer syscall.Close(vsockFD)

	// Protocol:
	//   addrType == 1: [0x01 | portHi | portLo] -> dial 127.0.0.1:<port> (fallback ::1, guestIP)
	//   addrType == 4: [0x04 | portHi | portLo] -> dial [::1]:<port> (fallback 127.0.0.1, guestIP)
	//   addrType == 5: [0x05 | ipLen(1) | ipASCII(ipLen) | portHi | portLo] -> dial exact bound IP first!
	var typeBuf [1]byte
	if err := fdReadExact(vsockFD, typeBuf[:]); err != nil {
		return
	}
	addrType := typeBuf[0]

	var explicitIP string
	if addrType == 5 {
		var lenBuf [1]byte
		if err := fdReadExact(vsockFD, lenBuf[:]); err != nil {
			return
		}
		ipLen := int(lenBuf[0])
		if ipLen > 0 && ipLen <= 64 {
			ipBytes := make([]byte, ipLen)
			if err := fdReadExact(vsockFD, ipBytes); err != nil {
				return
			}
			explicitIP = string(ipBytes)
		}
	} else if addrType != 1 && addrType != 4 {
		_ = fdWriteAll(vsockFD, []byte{0x01})
		return
	}

	var portBuf [2]byte
	if err := fdReadExact(vsockFD, portBuf[:]); err != nil {
		return
	}
	port := binary.BigEndian.Uint16(portBuf[:])
	if port == 0 {
		_ = fdWriteAll(vsockFD, []byte{0x01})
		return
	}

	portStr := strconv.Itoa(int(port))
	var targets []string
	addTarget := func(host string) {
		if host == "" || host == "0.0.0.0" || host == "::" {
			return
		}
		addr := net.JoinHostPort(host, portStr)
		for _, t := range targets {
			if t == addr {
				return
			}
		}
		targets = append(targets, addr)
	}

	if explicitIP != "" {
		addTarget(explicitIP)
	}
	if addrType == 4 {
		addTarget("::1")
		addTarget("127.0.0.1")
	} else {
		addTarget("127.0.0.1")
		addTarget("::1")
	}
	if gIP, _ := detectGuestNATNetwork(); gIP != "" {
		addTarget(gIP)
	}

	var conn net.Conn
	var dialErr error
	dialer := net.Dialer{Timeout: 5 * time.Second}
	for _, target := range targets {
		conn, dialErr = dialer.Dial("tcp", target)
		if dialErr == nil {
			break
		}
	}
	if dialErr != nil || conn == nil {
		_ = fdWriteAll(vsockFD, []byte{0x01})
		return
	}
	defer conn.Close()

	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}

	// Reply 0x00 (connected)
	if err := fdWriteAll(vsockFD, []byte{0x00}); err != nil {
		return
	}

	// Full-duplex bidirectional splice with clean half-close
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		buf := make([]byte, 65536)
		for {
			n, rerr := conn.Read(buf)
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
			if _, werr := conn.Write(buf[:n]); werr != nil {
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
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.CloseWrite()
	}
	wg.Wait()
}
