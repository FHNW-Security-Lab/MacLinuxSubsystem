//go:build linux

package main

import (
	"bufio"
	"log"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"unsafe"
)

type guestControlMsg struct {
	Type              string       `json:"type"`
	UnixTimeSec       *int64       `json:"unixTimeSec,omitempty"`
	UnixTimeNsec      *int64       `json:"unixTimeNsec,omitempty"`
	DNSServers        []string        `json:"dnsServers,omitempty"`
	DNSSearchDomains  []string        `json:"dnsSearchDomains,omitempty"`
	VPNHostNetworking *bool           `json:"vpnHostNetworking,omitempty"`
	AutoForwardPorts  *bool           `json:"autoForwardPorts,omitempty"`
	MTU               *int            `json:"mtu,omitempty"`
	USBDevID          *uint32         `json:"usbDevID,omitempty"`
	USBSpeed          *int            `json:"usbSpeed,omitempty"`
	USBPort           *int            `json:"usbPort,omitempty"`
	ShareMacHome      *bool           `json:"shareMacHome,omitempty"`
	DefaultShell      string          `json:"defaultShell,omitempty"`
	SyncZsh           *bool           `json:"syncZsh,omitempty"`
	Arch              string          `json:"arch,omitempty"`
	DesktopID         string          `json:"desktopID,omitempty"`
	Command           []string        `json:"command,omitempty"`
	Cwd               string          `json:"cwd,omitempty"`
	RosettaActive     *bool           `json:"rosettaActive,omitempty"`
	X86Backend        string          `json:"x86Backend,omitempty"`
	Apps              []desktopApp    `json:"apps,omitempty"`
	Ports             []guestPortInfo `json:"ports,omitempty"`
	GuestIP           string          `json:"guestIP,omitempty"`
	HostGatewayIP     string          `json:"hostGatewayIP,omitempty"`
	OK                *bool           `json:"ok,omitempty"`
	Message           string          `json:"message,omitempty"`
}

func loadEnvFile(path string) map[string]string {
	m := make(map[string]string)
	f, err := os.Open(path)
	if err != nil {
		return m
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if idx := strings.IndexByte(line, '='); idx > 0 {
			m[strings.TrimSpace(line[:idx])] = strings.TrimSpace(line[idx+1:])
		}
	}
	return m
}

func setLinuxClock(sec, nsec int64) {
	// SYS_CLOCK_SETTIME on linux/arm64 = 112, CLOCK_REALTIME = 0
	const sysClockSettime = 112
	ts := syscall.Timespec{Sec: sec, Nsec: nsec}
	_, _, errno := syscall.Syscall(sysClockSettime, 0, uintptr(unsafe.Pointer(&ts)), 0)
	if errno != 0 {
		log.Printf("clock_settime failed: %v", errno)
	}
}

func resizeGuestRootFS() (bool, string) {
	resizeBin := "/usr/sbin/resize2fs"
	if p, err := exec.LookPath("resize2fs"); err == nil {
		resizeBin = p
	}
	out, err := exec.Command(resizeBin, "/dev/vda").CombinedOutput()
	trimmed := strings.TrimSpace(string(out))
	if err != nil {
		log.Printf("resize2fs /dev/vda failed: %v (%s)", err, trimmed)
		return false, "resize2fs failed: " + trimmed
	}
	// Best-effort trim so APFS sparse disk reclaims unused blocks
	if trimBin, err := exec.LookPath("fstrim"); err == nil {
		_ = exec.Command(trimBin, "/").Run()
	}
	dfOut, _ := exec.Command("/usr/bin/df", "-h", "--output=size,used,avail", "/").Output()
	lines := strings.Split(strings.TrimSpace(string(dfOut)), "\n")
	summary := trimmed
	if len(lines) >= 2 {
		summary = "Guest ext4 resized (" + strings.Join(strings.Fields(lines[len(lines)-1]), " / ") + " — size/used/avail)"
	}
	log.Printf("Online ext4 resize complete: %s", summary)
	return true, summary
}

func main() {
	log.SetPrefix("[mlt-guestd] ")
	log.SetFlags(log.LstdFlags)

	envCfg := loadEnvFile("/etc/mlt-guest.env")
	defaultUser := envCfg["MLT_USER"]
	if defaultUser == "" {
		defaultUser = "linux"
	}
	macHome := envCfg["MLT_MAC_HOME"]
	preferredX86 := envCfg["MLT_X86_BACKEND"]
	if preferredX86 == "" {
		preferredX86 = "auto"
	}

	// Ensure VSOCK kernel modules are loaded (handle compressed or renamed module paths cleanly)
	for _, mod := range []string{"vsock", "vmw_vsock_virtio_transport_common", "vmw_vsock_virtio_transport"} {
		out, err := exec.Command("/sbin/modprobe", "-v", mod).CombinedOutput()
		if err != nil {
			log.Printf("modprobe %s failed: %v (%s)", mod, err, strings.TrimSpace(string(out)))
		} else if len(out) > 0 {
			log.Printf("modprobe %s: %s", mod, strings.TrimSpace(string(out)))
		}
	}

	// Setup Rosetta / QEMU binfmt_misc and x86_64 rootfs bind mounts
	x86Res := setupX86Environment(preferredX86, macHome)
	ensureSharedMountsAndSymlinks(defaultUser, true)
	ensureZshProfileScript()

	// Start Wayland bridge (Zero X11!), PTY server, Host->Guest Port Forwarder, and Host/VPN network proxy services
	go serveWaylandBridge(defaultUser)
	go servePTYServer(defaultUser)
	go servePortForwardVSOCK()
	startVPNNetworkServices()

	// Track active host control connection so desktop watcher can push app updates immediately
	var ctrlMu sync.Mutex
	activeCtrlFD := -1

	pushPorts := func(ports []guestPortInfo, gIP, gwIP string) {
		ctrlMu.Lock()
		fd := activeCtrlFD
		if fd >= 0 {
			_ = writeJSONFrame(fd, guestControlMsg{
				Type:          "ports_list",
				Ports:         ports,
				GuestIP:       gIP,
				HostGatewayIP: gwIP,
			})
		}
		ctrlMu.Unlock()
	}

	pushApps := func() {
		apps := scanAllDesktopApps(defaultUser)
		ctrlMu.Lock()
		fd := activeCtrlFD
		if fd >= 0 {
			_ = writeJSONFrame(fd, guestControlMsg{
				Type: "apps_list",
				Apps: apps,
			})
		}
		ctrlMu.Unlock()
	}

	go watchDesktopDirs(defaultUser, func() {
		log.Printf("Detected .desktop change, resyncing Linux apps to macOS")
		pushApps()
	})

	// Listen on VSOCK control port 5000
	ln, err := listenVSOCK(portControl)
	if err != nil {
		log.Fatalf("Failed to listen on control VSOCK port %d: %v", portControl, err)
	}
	defer ln.Close()
	log.Printf("Control VSOCK server listening on port %d (user=%s, x86=%s)", portControl, defaultUser, x86Res.Backend)

	for {
		fd, err := ln.Accept()
		if err != nil {
			log.Printf("Control accept error: %v", err)
			continue
		}
		log.Printf("Host connected to control VSOCK")

		ctrlMu.Lock()
		activeCtrlFD = fd
		ctrlMu.Unlock()

		for {
			var msg guestControlMsg
			if err := readJSONFrame(fd, &msg); err != nil {
				log.Printf("Control connection closed: %v", err)
				break
			}
			switch msg.Type {
			case "hello":
				ro := x86Res.RosettaActive
				gIP, gwIP := detectGuestNATNetwork()
				ctrlMu.Lock()
				_ = writeJSONFrame(fd, guestControlMsg{
					Type:          "hello_ack",
					RosettaActive: &ro,
					X86Backend:    x86Res.Backend,
					GuestIP:       gIP,
					HostGatewayIP: gwIP,
				})
				ctrlMu.Unlock()

			case "set_clock":
				if msg.UnixTimeSec != nil {
					var ns int64
					if msg.UnixTimeNsec != nil {
						ns = *msg.UnixTimeNsec
					}
					setLinuxClock(*msg.UnixTimeSec, ns)
				}

			case "set_dns":
				if len(msg.DNSServers) > 0 {
					writeGuestResolvConf(msg.DNSServers)
				}

			case "set_network":
				vpnNet := true
				if msg.VPNHostNetworking != nil {
					vpnNet = *msg.VPNHostNetworking
				}
				mtu := 1500
				if msg.MTU != nil {
					mtu = *msg.MTU
				}
				applyHostNetworkConfig(vpnNet, msg.DNSServers, msg.DNSSearchDomains, mtu)
				if msg.AutoForwardPorts != nil {
					setAutoWatchPorts(*msg.AutoForwardPorts, pushPorts)
				}

			case "ports_scan":
				ports := scanAllListeningPorts()
				gIP, gwIP := detectGuestNATNetwork()
				pushPorts(ports, gIP, gwIP)

			case "set_port_watch":
				enabled := false
				if msg.AutoForwardPorts != nil {
					enabled = *msg.AutoForwardPorts
				}
				setAutoWatchPorts(enabled, pushPorts)

			case "sync_apps":
				go pushApps()

			case "launch_app":
				arch := msg.Arch
				if arch == "" {
					arch = "arm64"
				}
				if execLine, ok := findDesktopExec(arch, msg.DesktopID, defaultUser); ok {
					log.Printf("Launching desktop app %s (%s): %s", msg.DesktopID, arch, execLine)
					_ = launchDetachedCommand(arch, []string{"/bin/bash", "-lc", execLine}, "", defaultUser)
				} else {
					log.Printf("Desktop app not found: %s (%s)", msg.DesktopID, arch)
				}

			case "launch_cmd":
				arch := msg.Arch
				if arch == "" {
					arch = "arm64"
				}
				if len(msg.Command) > 0 {
					_ = launchDetachedCommand(arch, msg.Command, msg.Cwd, defaultUser)
				}

			case "resize_fs":
				okVal, resMsg := resizeGuestRootFS()
				ctrlMu.Lock()
				_ = writeJSONFrame(fd, guestControlMsg{
					Type:    "resize_fs_ack",
					OK:      &okVal,
					Message: resMsg,
				})
				ctrlMu.Unlock()

			case "set_shares":
				shareHome := true
				if msg.ShareMacHome != nil {
					shareHome = *msg.ShareMacHome
				}
				ensureSharedMountsAndSymlinks(defaultUser, shareHome)

			case "sync_zsh":
				shellName := msg.DefaultShell
				if shellName == "" {
					shellName = "zsh"
				}
				syncFlag := true
				if msg.SyncZsh != nil {
					syncFlag = *msg.SyncZsh
				}
				go func(sh string, doSync bool) {
					okVal, resMsg := applyZshConfigAndSync(defaultUser, sh, doSync)
					ctrlMu.Lock()
					if activeCtrlFD >= 0 {
						_ = writeJSONFrame(activeCtrlFD, guestControlMsg{
							Type:    "sync_zsh_ack",
							OK:      &okVal,
							Message: resMsg,
						})
					}
					ctrlMu.Unlock()
				}(shellName, syncFlag)

			case "usb_attach":
				var devID uint32
				if msg.USBDevID != nil {
					devID = *msg.USBDevID
				}
				speed := 3
				if msg.USBSpeed != nil {
					speed = *msg.USBSpeed
				}
				go func(id uint32, spd int) {
					port, err := attachUSBDevice(id, spd)
					okVal := (err == nil)
					resMsg := "Attached USB device"
					if err != nil {
						resMsg = err.Error()
					}
					ctrlMu.Lock()
					if activeCtrlFD >= 0 {
						pCopy := port
						idCopy := id
						_ = writeJSONFrame(activeCtrlFD, guestControlMsg{
							Type:     "usb_attach_ack",
							USBDevID: &idCopy,
							USBPort:  &pCopy,
							OK:       &okVal,
							Message:  resMsg,
						})
					}
					ctrlMu.Unlock()
				}(devID, speed)

			case "usb_detach":
				if msg.USBPort != nil {
					_ = detachUSBPort(*msg.USBPort)
				}

			case "shutdown":
				log.Printf("Received shutdown command from macOS host; syncing & powering off")
				syscall.Sync()
				go func() {
					_ = exec.Command("/sbin/poweroff").Run()
				}()
			}
		}

		ctrlMu.Lock()
		if activeCtrlFD == fd {
			activeCtrlFD = -1
		}
		ctrlMu.Unlock()
		setAutoWatchPorts(false, nil)
		syscall.Close(fd)
	}
}
