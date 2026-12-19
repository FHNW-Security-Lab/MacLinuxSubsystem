//go:build linux

package main

import (
	"bufio"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"unsafe"
)

const (
	ptyFrameStart  = 1
	ptyFrameData   = 2
	ptyFrameResize = 3
	ptyFrameExit   = 4
	ptyFrameError  = 5
	ptyFrameEOF    = 6
	ptyFrameSignal = 7

	tiocGPTN   = 0x80045430 // _IOR('T', 0x30, unsigned int)
	tiocSPTLCK = 0x40045431 // _IOW('T', 0x31, int)
	tiocSWINSZ = 0x5414
)

type ptyStartRequest struct {
	Arch    string            `json:"arch"`
	Command []string          `json:"command"`
	Cwd     string            `json:"cwd,omitempty"`
	Env     map[string]string `json:"env"`
	Cols    uint16            `json:"cols"`
	Rows    uint16            `json:"rows"`
	IsTTY   bool              `json:"isTTY"`
	Term    string            `json:"term"`
	AsRoot  bool              `json:"asRoot"`
	SameDir bool              `json:"sameDir"`
}

type winsize struct {
	Row    uint16
	Col    uint16
	Xpixel uint16
	Ypixel uint16
}

type userInfo struct {
	Name  string
	UID   uint32
	GID   uint32
	Home  string
	Shell string
}

func lookupUser(name string) userInfo {
	fallback := userInfo{Name: "root", UID: 0, GID: 0, Home: "/root", Shell: "/bin/bash"}
	if name == "" || name == "root" {
		return fallback
	}
	f, err := os.Open("/etc/passwd")
	if err != nil {
		return fallback
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		parts := strings.Split(sc.Text(), ":")
		if len(parts) >= 7 && parts[0] == name {
			uid, _ := strconv.Atoi(parts[2])
			gid, _ := strconv.Atoi(parts[3])
			shell := parts[6]
			if shell == "" {
				shell = "/bin/bash"
			}
			return userInfo{
				Name:  name,
				UID:   uint32(uid),
				GID:   uint32(gid),
				Home:  parts[5],
				Shell: shell,
			}
		}
	}
	return fallback
}

func openPTY(cols, rows uint16) (*os.File, *os.File, error) {
	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, fmt.Errorf("open /dev/ptmx: %w", err)
	}
	var ptn uint32
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), tiocGPTN, uintptr(unsafe.Pointer(&ptn))); errno != 0 {
		ptmx.Close()
		return nil, nil, fmt.Errorf("TIOCGPTN: %w", errno)
	}
	var unlock int32 = 0
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), tiocSPTLCK, uintptr(unsafe.Pointer(&unlock))); errno != 0 {
		ptmx.Close()
		return nil, nil, fmt.Errorf("TIOCSPTLCK: %w", errno)
	}
	ptsPath := fmt.Sprintf("/dev/pts/%d", ptn)
	pts, err := os.OpenFile(ptsPath, os.O_RDWR|syscall.O_NOCTTY|syscall.O_CLOEXEC, 0)
	if err != nil {
		ptmx.Close()
		return nil, nil, fmt.Errorf("open %s: %w", ptsPath, err)
	}
	setPTYSize(ptmx.Fd(), cols, rows)
	return ptmx, pts, nil
}

func setPTYSize(fd uintptr, cols, rows uint16) {
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	ws := winsize{Row: rows, Col: cols}
	syscall.Syscall(syscall.SYS_IOCTL, fd, tiocSWINSZ, uintptr(unsafe.Pointer(&ws)))
}

func buildLinuxEnv(user userInfo, arch, term string, extra map[string]string) []string {
	if term == "" {
		term = "xterm-256color"
	}
	envMap := map[string]string{
		"HOME":                         user.Home,
		"USER":                         user.Name,
		"LOGNAME":                      user.Name,
		"SHELL":                        user.Shell,
		"TERM":                         term,
		"PATH":                         "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"LANG":                         "C.UTF-8",
		"LC_ALL":                       "C.UTF-8",
		"WAYLAND_DISPLAY":              "wayland-0",
		"XDG_RUNTIME_DIR":              "/run/mlt",
		"GDK_BACKEND":                  "wayland",
		"QT_QPA_PLATFORM":              "wayland",
		"MOZ_ENABLE_WAYLAND":           "1",
		"ELECTRON_OZONE_PLATFORM_HINT": "wayland",
		"SDL_VIDEODRIVER":              "wayland",
		"WINIT_UNIX_BACKEND":           "wayland",
		"CLUTTER_BACKEND":              "wayland",
		"LIBGL_ALWAYS_SOFTWARE":        "1",
		"MLT_ARCH":                     arch,
	}
	for k, v := range extra {
		envMap[k] = v
	}
	out := make([]string, 0, len(envMap))
	for k, v := range envMap {
		out = append(out, k+"="+v)
	}
	return out
}

func resolveExecCommand(arch string, reqCmd []string, user userInfo) (string, []string) {
	rootPrefix := ""
	if arch == "x86_64" {
		rootPrefix = x86RootDir
	}
	if len(reqCmd) == 0 {
		candidates := []string{user.Shell, "/usr/bin/zsh", "/bin/zsh", "/bin/bash", "/bin/sh"}
		for _, sh := range candidates {
			if sh == "" {
				continue
			}
			if st, err := os.Stat(filepath.Join(rootPrefix, sh)); err == nil && !st.IsDir() {
				return sh, []string{sh, "-l"}
			}
		}
		return "/bin/bash", []string{"/bin/bash", "-l"}
	}
	// Resolve relative binary via /bin/bash -lc or direct path
	bin := reqCmd[0]
	if strings.HasPrefix(bin, "/") {
		return bin, reqCmd
	}
	// Search standard PATH inside target root
	for _, dir := range []string{"/usr/local/bin", "/usr/bin", "/bin", "/usr/local/sbin", "/usr/sbin", "/sbin"} {
		cand := filepath.Join(rootPrefix, dir, bin)
		if st, err := os.Stat(cand); err == nil && !st.IsDir() {
			return filepath.Join(dir, bin), reqCmd
		}
	}
	// Fallback through /bin/bash -c with args
	args := append([]string{"/bin/bash", "-lc", `exec "$@"`, "--"}, reqCmd...)
	return "/bin/bash", args
}

func servePTYServer(defaultUser string) {
	ln, err := listenVSOCK(portPTY)
	if err != nil {
		log.Printf("PTY VSOCK listen error: %v", err)
		return
	}
	defer ln.Close()
	log.Printf("PTY VSOCK server listening on port %d", portPTY)

	for {
		fd, err := ln.Accept()
		if err != nil {
			log.Printf("PTY accept error: %v", err)
			continue
		}
		go handlePTYConnection(fd, defaultUser)
	}
}

func handlePTYConnection(connFD int, defaultUser string) {
	defer syscall.Close(connFD)

	ftype, payload, err := readTypedFrame(connFD)
	if err != nil || ftype != ptyFrameStart {
		_ = writeTypedFrame(connFD, ptyFrameError, []byte("Expected PTY start frame"))
		return
	}
	var req ptyStartRequest
	if err := json.Unmarshal(payload, &req); err != nil {
		_ = writeTypedFrame(connFD, ptyFrameError, []byte("Invalid start request: "+err.Error()))
		return
	}
	if req.Arch == "" {
		req.Arch = "arm64"
	}

	user := lookupUser(defaultUser)
	if req.AsRoot {
		user = userInfo{Name: "root", UID: 0, GID: 0, Home: "/root", Shell: "/bin/bash"}
	}
	binPath, argv := resolveExecCommand(req.Arch, req.Command, user)

	cwd := req.Cwd
	if cwd == "" && req.SameDir {
		// Read last reported working directory for this architecture (updated by PROMPT_COMMAND in /etc/profile.d/mlt.sh)
		stateFile := "/run/mlt/last-cwd-" + req.Arch
		if raw, err := os.ReadFile(stateFile); err == nil {
			cand := strings.TrimSpace(string(raw))
			if cand != "" {
				cwd = cand
			}
		}
	}
	if cwd == "" {
		cwd = user.Home
	}
	// Check cwd exists inside chosen root, otherwise fallback to user.Home
	checkCwd := cwd
	if req.Arch == "x86_64" {
		checkCwd = filepath.Join(x86RootDir, strings.TrimPrefix(cwd, "/"))
	}
	if st, err := os.Stat(checkCwd); err != nil || !st.IsDir() {
		cwd = user.Home
	}

	cmd := &exec.Cmd{
		Path: binPath,
		Args: argv,
		Dir:  cwd,
		Env:  buildLinuxEnv(user, req.Arch, req.Term, req.Env),
		SysProcAttr: &syscall.SysProcAttr{
			Credential: &syscall.Credential{
				Uid: user.UID,
				Gid: user.GID,
			},
			Setsid: true,
		},
	}

	if req.Arch == "x86_64" {
		cmd.SysProcAttr.Chroot = x86RootDir
	}

	var writeMu sync.Mutex
	sendFrame := func(t byte, data []byte) error {
		writeMu.Lock()
		defer writeMu.Unlock()
		return writeTypedFrame(connFD, t, data)
	}

	if req.IsTTY {
		ptmx, pts, err := openPTY(req.Cols, req.Rows)
		if err != nil {
			_ = sendFrame(ptyFrameError, []byte(err.Error()))
			return
		}
		defer ptmx.Close()

		cmd.Stdin = pts
		cmd.Stdout = pts
		cmd.Stderr = pts
		cmd.SysProcAttr.Setctty = true
		cmd.SysProcAttr.Ctty = 0

		if err := cmd.Start(); err != nil {
			pts.Close()
			_ = sendFrame(ptyFrameError, []byte("exec failed: "+err.Error()))
			return
		}
		// Close slave side in daemon so reading ptmx gets EOF when child exits
		pts.Close()

		// PTY stdout -> host
		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			buf := make([]byte, 32*1024)
			for {
				n, rerr := ptmx.Read(buf)
				if n > 0 {
					if werr := sendFrame(ptyFrameData, buf[:n]); werr != nil {
						return
					}
				}
				if rerr != nil {
					return
				}
			}
		}()

		// Host stdin/resize/signal -> PTY
		go func() {
			for {
				ft, pl, rerr := readTypedFrame(connFD)
				if rerr != nil {
					// Client disconnected -> send SIGHUP to process group
					if cmd.Process != nil {
						_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGHUP)
					}
					return
				}
				switch ft {
				case ptyFrameData:
					_, _ = ptmx.Write(pl)
				case ptyFrameResize:
					if len(pl) == 4 {
						cols := binary.BigEndian.Uint16(pl[0:2])
						rows := binary.BigEndian.Uint16(pl[2:4])
						setPTYSize(ptmx.Fd(), cols, rows)
					}
				case ptyFrameSignal:
					if len(pl) == 1 && cmd.Process != nil {
						_ = syscall.Kill(-cmd.Process.Pid, syscall.Signal(pl[0]))
					}
				}
			}
		}()

		waitErr := cmd.Wait()
		wg.Wait()
		code := extractExitCode(waitErr)
		var exitBuf [4]byte
		binary.BigEndian.PutUint32(exitBuf[:], uint32(code))
		_ = sendFrame(ptyFrameExit, exitBuf[:])
	} else {
		// Non-TTY piped execution (clean stdout/stderr streaming for `mlt run`)
		stdinPipe, err := cmd.StdinPipe()
		if err != nil {
			_ = sendFrame(ptyFrameError, []byte(err.Error()))
			return
		}
		pr, pw, err := os.Pipe()
		if err != nil {
			_ = sendFrame(ptyFrameError, []byte(err.Error()))
			return
		}
		cmd.Stdout = pw
		cmd.Stderr = pw

		if err := cmd.Start(); err != nil {
			pr.Close()
			pw.Close()
			_ = sendFrame(ptyFrameError, []byte("exec failed: "+err.Error()))
			return
		}
		pw.Close()

		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer pr.Close()
			buf := make([]byte, 32*1024)
			for {
				n, rerr := pr.Read(buf)
				if n > 0 {
					if werr := sendFrame(ptyFrameData, buf[:n]); werr != nil {
						return
					}
				}
				if rerr != nil {
					return
				}
			}
		}()

		go func() {
			defer stdinPipe.Close()
			for {
				ft, pl, rerr := readTypedFrame(connFD)
				if rerr != nil {
					if cmd.Process != nil {
						_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
					}
					return
				}
				switch ft {
				case ptyFrameData:
					_, _ = stdinPipe.Write(pl)
				case ptyFrameEOF:
					return
				case ptyFrameSignal:
					if len(pl) == 1 && cmd.Process != nil {
						_ = syscall.Kill(-cmd.Process.Pid, syscall.Signal(pl[0]))
					}
				}
			}
		}()

		waitErr := cmd.Wait()
		wg.Wait()
		code := extractExitCode(waitErr)
		var exitBuf [4]byte
		binary.BigEndian.PutUint32(exitBuf[:], uint32(code))
		_ = sendFrame(ptyFrameExit, exitBuf[:])
	}
}

func extractExitCode(err error) int32 {
	if err == nil {
		return 0
	}
	if ee, ok := err.(*exec.ExitError); ok {
		if ws, ok := ee.Sys().(syscall.WaitStatus); ok {
			if ws.Exited() {
				return int32(ws.ExitStatus())
			}
			if ws.Signaled() {
				return int32(128 + ws.Signal())
			}
		}
	}
	return 1
}

func launchDetachedCommand(arch string, command []string, cwd string, defaultUser string) error {
	user := lookupUser(defaultUser)
	binPath, argv := resolveExecCommand(arch, command, user)
	if cwd == "" {
		cwd = user.Home
	}
	cmd := &exec.Cmd{
		Path: binPath,
		Args: argv,
		Dir:  cwd,
		Env:  buildLinuxEnv(user, arch, "xterm-256color", nil),
		SysProcAttr: &syscall.SysProcAttr{
			Credential: &syscall.Credential{
				Uid: user.UID,
				Gid: user.GID,
			},
			Setsid: true,
		},
	}
	if arch == "x86_64" {
		cmd.SysProcAttr.Chroot = x86RootDir
	}
	devNull, _ := os.OpenFile("/dev/null", os.O_RDWR, 0)
	if devNull != nil {
		cmd.Stdin = devNull
		cmd.Stdout = devNull
		cmd.Stderr = devNull
	}
	if err := cmd.Start(); err != nil {
		if devNull != nil {
			devNull.Close()
		}
		return err
	}
	go func() {
		_ = cmd.Wait()
		if devNull != nil {
			devNull.Close()
		}
	}()
	return nil
}
