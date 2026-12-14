//go:build linux

package main

import (
	"fmt"
	"log"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const (
	x86RootDir     = "/var/lib/mlt/roots/x86_64"
	binfmtMiscDir  = "/proc/sys/fs/binfmt_misc"
	rosettaBinPath = "/mnt/rosetta/rosetta"
	qemuX86BinPath = "/usr/bin/qemu-x86_64-static"
)

type x86SetupResult struct {
	RosettaActive bool
	Backend       string
}

func setupX86Environment(preferredBackend string, macHome string) x86SetupResult {
	res := x86SetupResult{Backend: "none"}

	// 1. Mount binfmt_misc if not already mounted
	if _, err := os.Stat(filepath.Join(binfmtMiscDir, "register")); err != nil {
		_ = syscall.Mount("binfmt_misc", binfmtMiscDir, "binfmt_misc", 0, "")
	}

	// Unregister any stale entries we own before registering cleanly
	for _, name := range []string{"rosetta", "mlt-qemu-x86_64"} {
		p := filepath.Join(binfmtMiscDir, name)
		if _, err := os.Stat(p); err == nil {
			_ = os.WriteFile(p, []byte("-1"), 0o644)
		}
	}

	useRosetta := false
	if preferredBackend != "qemu" {
		if st, err := os.Stat(rosettaBinPath); err == nil && !st.IsDir() {
			useRosetta = true
		}
	}

	if useRosetta {
		// Standard x86_64 ELF binfmt_misc registration with OCF flags:
		// O = open-binary, C = credentials, F = fix-binary (works inside chroot automatically!)
		reg := `:rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:` + rosettaBinPath + `:OCF`
		if err := os.WriteFile(filepath.Join(binfmtMiscDir, "register"), []byte(reg), 0o644); err != nil {
			log.Printf("binfmt_misc rosetta registration failed: %v", err)
		} else {
			res.RosettaActive = true
			res.Backend = "rosetta"
			log.Printf("Registered Apple Rosetta for Linux x86_64 binaries (flags=OCF)")
		}
	}

	if !res.RosettaActive {
		// Fallback to qemu-x86_64-static if available
		for _, candidate := range []string{qemuX86BinPath, "/usr/bin/qemu-x86_64"} {
			if st, err := os.Stat(candidate); err == nil && !st.IsDir() {
				reg := `:mlt-qemu-x86_64:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:` + candidate + `:OCF`
				if err := os.WriteFile(filepath.Join(binfmtMiscDir, "register"), []byte(reg), 0o644); err != nil {
					log.Printf("binfmt_misc qemu registration failed: %v", err)
				} else {
					res.Backend = "qemu"
					log.Printf("Registered QEMU user fallback (%s) for x86_64 binaries", candidate)
					break
				}
			}
		}
	}

	// 2. Prepare shared bind mounts into the x86_64 rootfs so arm64 & x86_64 share
	//    /home, /mnt/mac, /run/mlt (Wayland socket!), /tmp, /dev, /proc, /sys seamlessly.
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		prepareX86BindMounts(macHome)
	}

	return res
}

func isMountPoint(path string) bool {
	data, err := os.ReadFile("/proc/mounts")
	if err != nil {
		return false
	}
	clean := filepath.Clean(path)
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[1] == clean {
			return true
		}
	}
	return false
}

func bindMount(src, dst string, recursive bool) {
	if _, err := os.Stat(src); err != nil {
		return
	}
	if err := os.MkdirAll(dst, 0o755); err != nil {
		return
	}
	if isMountPoint(dst) {
		return
	}
	flags := uintptr(syscall.MS_BIND)
	if recursive {
		flags |= syscall.MS_REC
	}
	if err := syscall.Mount(src, dst, "", flags, ""); err != nil {
		log.Printf("bind mount %s -> %s failed: %v", src, dst, err)
	}
}

func prepareX86BindMounts(macHome string) {
	bindMount("/dev", filepath.Join(x86RootDir, "dev"), true)
	bindMount("/proc", filepath.Join(x86RootDir, "proc"), false)
	bindMount("/sys", filepath.Join(x86RootDir, "sys"), false)
	bindMount("/tmp", filepath.Join(x86RootDir, "tmp"), false)
	bindMount("/home", filepath.Join(x86RootDir, "home"), false)
	bindMount("/mnt/mac", filepath.Join(x86RootDir, "mnt/mac"), false)
	bindMount("/run/mlt", filepath.Join(x86RootDir, "run/mlt"), false)

	// Keep DNS in sync (prefer Apple vmnet gateway DNS forwarder so VPNs & corporate firewalls work!)
	syncGuestDNS()

	// Mirror macOS home symlink inside x86_64 rootfs so host paths work identically
	if macHome != "" {
		inRoot := filepath.Join(x86RootDir, strings.TrimPrefix(macHome, "/"))
		_ = os.MkdirAll(filepath.Dir(inRoot), 0o755)
		_ = os.Remove(inRoot)
		_ = os.Symlink("/mnt/mac", inRoot)
	}
	log.Printf("Prepared x86_64 rootfs bind mounts at %s (%s)", x86RootDir, fmt.Sprintf("macHome=%s", macHome))
}

func syncGuestDNS() {
	// Parse default gateway from /proc/net/route if available; default to vmnet 192.168.64.1
	gw := "192.168.64.1"
	if data, err := os.ReadFile("/proc/net/route"); err == nil {
		for _, line := range strings.Split(string(data), "\n")[1:] {
			fields := strings.Fields(line)
			if len(fields) >= 3 && fields[1] == "00000000" {
				// Hex little-endian IPv4
				var ip uint32
				if _, err := fmt.Sscanf(fields[2], "%X", &ip); err == nil && ip != 0 {
					gw = fmt.Sprintf("%d.%d.%d.%d", ip&0xFF, (ip>>8)&0xFF, (ip>>16)&0xFF, (ip>>24)&0xFF)
					break
				}
			}
		}
	}
	writeGuestResolvConf([]string{gw, "1.1.1.1"})
}

func writeGuestResolvConf(servers []string) {
	var sb strings.Builder
	for _, s := range servers {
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
	log.Printf("Synced DNS nameservers from macOS host: %v", servers)
}
