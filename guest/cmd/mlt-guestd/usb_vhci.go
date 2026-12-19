//go:build linux

package main

import (
	"encoding/binary"
	"fmt"
	"log"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"syscall"
)

type activeUSBRelay struct {
	port       int
	devID      uint32
	serverConn *net.TCPConn
	vsockFD    int
	closeOnce  sync.Once
}

func (r *activeUSBRelay) close() {
	r.closeOnce.Do(func() {
		if r.serverConn != nil {
			_ = r.serverConn.Close()
		}
		if r.vsockFD >= 0 {
			_ = syscall.Shutdown(r.vsockFD, syscall.SHUT_RDWR)
			_ = syscall.Close(r.vsockFD)
		}
	})
}

var (
	usbMu     sync.Mutex
	usbRelays = map[int]*activeUSBRelay{}
)

func ensureVHCIModule() error {
	if _, err := os.Stat("/sys/devices/platform/vhci_hcd.0/attach"); err == nil {
		return nil
	}
	out, err := exec.Command("/sbin/modprobe", "vhci-hcd").CombinedOutput()
	if err != nil {
		return fmt.Errorf("modprobe vhci-hcd failed: %v (%s)", err, strings.TrimSpace(string(out)))
	}
	if _, err := os.Stat("/sys/devices/platform/vhci_hcd.0/attach"); err != nil {
		return fmt.Errorf("vhci_hcd sysfs unavailable after modprobe")
	}
	return nil
}

func findFreeVHCIPort(wantSuperSpeed bool) (int, error) {
	data, err := os.ReadFile("/sys/devices/platform/vhci_hcd.0/status")
	if err != nil {
		return -1, err
	}
	wantHub := "hs"
	if wantSuperSpeed {
		wantHub = "ss"
	}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		// hub port sta spd ...  (sta 004 = VDEV_ST_NULL = free)
		if fields[0] == wantHub && fields[2] == "004" {
			port, err := strconv.Atoi(fields[1])
			if err == nil {
				return port, nil
			}
		}
	}
	return -1, fmt.Errorf("no free vhci_hcd %s port available", wantHub)
}

func attachUSBDevice(devID uint32, speed int) (int, error) {
	if err := ensureVHCIModule(); err != nil {
		return -1, err
	}

	usbMu.Lock()
	defer usbMu.Unlock()

	// vhci_hcd requires SuperSpeed (speed >= 5) devices on "ss" ports and <= HighSpeed on "hs" ports
	port, err := findFreeVHCIPort(speed >= 5)
	if err != nil {
		return -1, err
	}

	// Open VSOCK tunnel to macOS HostUSBManager (port 5005) and send 4-byte devID preamble
	vsockFD, err := dialVSOCK(vmAddrCIDHost, portUSBIP)
	if err != nil {
		return -1, fmt.Errorf("dial VSOCK USB port %d: %w", portUSBIP, err)
	}
	var idHdr [4]byte
	binary.BigEndian.PutUint32(idHdr[:], devID)
	if err := fdWriteAll(vsockFD, idHdr[:]); err != nil {
		syscall.Close(vsockFD)
		return -1, fmt.Errorf("write USB devID preamble: %w", err)
	}

	// Linux vhci-hcd requires a real AF_INET TCP socket FD; create a loopback TCP pair
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		syscall.Close(vsockFD)
		return -1, fmt.Errorf("listen local USB/IP bridge: %w", err)
	}
	defer ln.Close()

	type acceptRes struct {
		conn *net.TCPConn
		err  error
	}
	accCh := make(chan acceptRes, 1)
	go func() {
		c, aerr := ln.AcceptTCP()
		accCh <- acceptRes{conn: c, err: aerr}
	}()

	clientConn, err := net.DialTCP("tcp4", nil, ln.Addr().(*net.TCPAddr))
	if err != nil {
		syscall.Close(vsockFD)
		return -1, fmt.Errorf("dial local USB/IP bridge: %w", err)
	}
	_ = clientConn.SetNoDelay(true)

	acc := <-accCh
	if acc.err != nil {
		clientConn.Close()
		syscall.Close(vsockFD)
		return -1, fmt.Errorf("accept local USB/IP bridge: %w", acc.err)
	}
	serverConn := acc.conn
	_ = serverConn.SetNoDelay(true)

	// Extract raw FD for vhci_hcd sysfs attach
	clientFile, err := clientConn.File()
	if err != nil {
		clientConn.Close()
		serverConn.Close()
		syscall.Close(vsockFD)
		return -1, fmt.Errorf("get client TCP fd: %w", err)
	}
	// Close original Go net.Conn; clientFile holds a dup'd blocking FD for kernel handoff
	_ = clientConn.Close()

	relay := &activeUSBRelay{
		port:       port,
		devID:      devID,
		serverConn: serverConn,
		vsockFD:    vsockFD,
	}
	usbRelays[port] = relay

	// Start bidirectional splice between kernel TCP socket and host VSOCK before writing attach
	go func() {
		defer func() {
			relay.close()
			usbMu.Lock()
			if usbRelays[port] == relay {
				delete(usbRelays, port)
			}
			usbMu.Unlock()
		}()

		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			buf := make([]byte, 65536)
			for {
				n, rerr := serverConn.Read(buf)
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
				if _, werr := serverConn.Write(buf[:n]); werr != nil {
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
		_ = serverConn.CloseWrite()
		wg.Wait()
	}()

	attachCmd := fmt.Sprintf("%d %d %d %d\n", port, clientFile.Fd(), devID, speed)
	writeErr := os.WriteFile("/sys/devices/platform/vhci_hcd.0/attach", []byte(attachCmd), 0o200)
	_ = clientFile.Close()
	if writeErr != nil {
		relay.close()
		delete(usbRelays, port)
		return -1, fmt.Errorf("vhci_hcd attach failed (%s): %w", strings.TrimSpace(attachCmd), writeErr)
	}

	log.Printf("Attached macOS USB device devid=0x%x (speed=%d) to vhci_hcd port %d", devID, speed, port)
	return port, nil
}

func detachUSBPort(port int) error {
	usbMu.Lock()
	relay := usbRelays[port]
	delete(usbRelays, port)
	usbMu.Unlock()

	if relay != nil {
		relay.close()
	}
	if _, err := os.Stat("/sys/devices/platform/vhci_hcd.0/detach"); err == nil {
		_ = os.WriteFile("/sys/devices/platform/vhci_hcd.0/detach", []byte(fmt.Sprintf("%d\n", port)), 0o200)
	}
	log.Printf("Detached USB vhci_hcd port %d", port)
	return nil
}
