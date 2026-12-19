//go:build linux

package main

import (
	"fmt"
	"io"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
)

var (
	zshInstallMu        sync.Mutex
	zshInstallAttempted bool
)

func hasZshInRoot(rootPrefix string) bool {
	for _, p := range []string{"usr/bin/zsh", "bin/zsh"} {
		if st, err := os.Stat(filepath.Join(rootPrefix, p)); err == nil && !st.IsDir() {
			return true
		}
	}
	return false
}

func ensureZshInstalledBackground(defaultUser string) {
	needArm := !hasZshInRoot("/")
	needX86 := false
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		needX86 = !hasZshInRoot(x86RootDir)
	}
	if !needArm && !needX86 {
		return
	}
	zshInstallMu.Lock()
	if zshInstallAttempted {
		zshInstallMu.Unlock()
		return
	}
	zshInstallAttempted = true
	zshInstallMu.Unlock()

	go func() {
		if needArm {
			log.Printf("[zsh-sync] Installing zsh in ARM64 root...")
			cmd := exec.Command("/bin/sh", "-c", "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq zsh git")
			if out, err := cmd.CombinedOutput(); err != nil {
				log.Printf("[zsh-sync] ARM64 zsh install failed: %v (%s)", err, strings.TrimSpace(string(out)))
			} else {
				log.Printf("[zsh-sync] Installed zsh in ARM64 root")
			}
		}
		if needX86 {
			log.Printf("[zsh-sync] Installing zsh in x86_64 root...")
			cmd := exec.Command("/bin/sh", "-c", "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq zsh git")
			cmd.Dir = "/"
			cmd.SysProcAttr = &syscall.SysProcAttr{Chroot: x86RootDir}
			if out, err := cmd.CombinedOutput(); err != nil {
				log.Printf("[zsh-sync] x86_64 zsh install failed: %v (%s)", err, strings.TrimSpace(string(out)))
			} else {
				log.Printf("[zsh-sync] Installed zsh in x86_64 root")
			}
		}
		applyDefaultShell(defaultUser, "zsh")
	}()
}

const (
	mltSharedMountPoint = "/mnt/shared"
	mltZshSyncSourceDir = "/mnt/mlt_runtime/zsh-sync"
)

// ensureSharedMountsAndSymlinks mounts the live-updatable VirtioFS multi-directory share (`mlt_shares` -> `/mnt/shared`),
// exposes it inside the x86_64 rootfs, and maintains convenient `~/Shared` and `~/Mac` symlinks in the user's Linux home.
func ensureSharedMountsAndSymlinks(defaultUser string, shareMacHome bool) {
	_ = os.MkdirAll(mltSharedMountPoint, 0o755)
	if !isMountPoint(mltSharedMountPoint) {
		out, err := exec.Command("/bin/mount", "-t", "virtiofs", "mlt_shares", mltSharedMountPoint).CombinedOutput()
		if err != nil {
			log.Printf("mount virtiofs mlt_shares -> %s skipped: %v (%s)", mltSharedMountPoint, err, strings.TrimSpace(string(out)))
		} else {
			log.Printf("Mounted VirtioFS shared folders at %s", mltSharedMountPoint)
		}
	}

	// Bind-mount /mnt/shared into x86_64 rootfs so ARM64 & x86_64 see identical shared folders
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		bindMount(mltSharedMountPoint, filepath.Join(x86RootDir, "mnt/shared"), false)
	}

	user := lookupUser(defaultUser)
	if user.Home == "" {
		return
	}

	sharedLink := filepath.Join(user.Home, "Shared")
	if _, err := os.Lstat(sharedLink); os.IsNotExist(err) {
		if err := os.Symlink(mltSharedMountPoint, sharedLink); err == nil {
			_ = os.Lchown(sharedLink, int(user.UID), int(user.GID))
		}
	}

	macLink := filepath.Join(user.Home, "Mac")
	if shareMacHome {
		if _, err := os.Lstat(macLink); os.IsNotExist(err) {
			if err := os.Symlink("/mnt/mac", macLink); err == nil {
				_ = os.Lchown(macLink, int(user.UID), int(user.GID))
			}
		}
	} else {
		if fi, err := os.Lstat(macLink); err == nil && (fi.Mode()&os.ModeSymlink) != 0 {
			if target, rerr := os.Readlink(macLink); rerr == nil && target == "/mnt/mac" {
				_ = os.Remove(macLink)
			}
		}
	}
}

// ensureZshProfileScript writes `/etc/profile.d/mlt-zsh.zsh` in both ARM64 and x86_64 roots so
// Wayland env vars, `LTerm(Arm)` / `LTerm(x86_64)` tab titles, and OSC 7 same-folder-tab tracking work in Zsh!
func ensureZshProfileScript() {
	const script = `# MacLinuxSubsystem Zsh Integration (Wayland env, LTerm title & OSC 7 same-folder tabs)
export XDG_RUNTIME_DIR=/run/mlt
export WAYLAND_DISPLAY=wayland-0
export GDK_BACKEND=wayland
export QT_QPA_PLATFORM=wayland
export SDL_VIDEODRIVER=wayland
export MOZ_ENABLE_WAYLAND=1
export ELECTRON_OZONE_PLATFORM_HINT=wayland
export WINIT_UNIX_BACKEND=wayland
export CLUTTER_BACKEND=wayland
export LIBGL_ALWAYS_SOFTWARE=1

export MLT_ARCH="$(uname -m)"
if [[ "$MLT_ARCH" == "aarch64" ]]; then
    _MLS_LABEL="arm64"
    _MLS_TITLE="LTerm(Arm)"
else
    _MLS_LABEL="$MLT_ARCH"
    _MLS_TITLE="LTerm(${MLT_ARCH})"
fi

if [[ -o interactive ]]; then
    autoload -Uz add-zsh-hook 2>/dev/null || true
    _mls_zsh_precmd() {
        printf '%s' "$PWD" > "/run/mlt/last-cwd-${_MLS_LABEL}" 2>/dev/null || true
        printf '\e]7;file://linux%s\a' "$PWD"
        printf '\e]0;%s — %s\a' "$_MLS_TITLE" "${PWD/#$HOME/~}"
    }
    if (( $+functions[add-zsh-hook] )); then
        add-zsh-hook -d precmd _mls_zsh_precmd 2>/dev/null || true
        add-zsh-hook precmd _mls_zsh_precmd
    fi
fi
`
	_ = os.MkdirAll("/etc/profile.d", 0o755)
	_ = os.WriteFile("/etc/profile.d/mlt-zsh.zsh", []byte(script), 0o644)
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		dstDir := filepath.Join(x86RootDir, "etc/profile.d")
		_ = os.MkdirAll(dstDir, 0o755)
		_ = os.WriteFile(filepath.Join(dstDir, "mlt-zsh.zsh"), []byte(script), 0o644)
	}
}

func updatePasswdShell(passwdPath, username, desiredShell string) {
	data, err := os.ReadFile(passwdPath)
	if err != nil {
		return
	}
	lines := strings.Split(string(data), "\n")
	changed := false
	for i, line := range lines {
		parts := strings.Split(line, ":")
		if len(parts) == 7 && parts[0] == username {
			if parts[6] != desiredShell {
				parts[6] = desiredShell
				lines[i] = strings.Join(parts, ":")
				changed = true
			}
			break
		}
	}
	if changed {
		_ = os.WriteFile(passwdPath, []byte(strings.Join(lines, "\n")), 0o644)
	}
}

func applyDefaultShell(defaultUser, defaultShell string) {
	wantZsh := (defaultShell == "" || defaultShell == "zsh")
	// ARM64 root
	armShell := "/bin/bash"
	if wantZsh {
		if _, err := os.Stat("/usr/bin/zsh"); err == nil {
			armShell = "/usr/bin/zsh"
		} else if _, err := os.Stat("/bin/zsh"); err == nil {
			armShell = "/bin/zsh"
		}
	}
	updatePasswdShell("/etc/passwd", defaultUser, armShell)

	// x86_64 root
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		x86Shell := "/bin/bash"
		if wantZsh {
			if _, err := os.Stat(filepath.Join(x86RootDir, "usr/bin/zsh")); err == nil {
				x86Shell = "/usr/bin/zsh"
			} else if _, err := os.Stat(filepath.Join(x86RootDir, "bin/zsh")); err == nil {
				x86Shell = "/bin/zsh"
			}
		}
		updatePasswdShell(filepath.Join(x86RootDir, "etc/passwd"), defaultUser, x86Shell)
	}
}

// applyZshConfigAndSync updates default login shells and, when enabled, mirrors macOS ~/.zshrc & ~/.oh-my-zsh
// one-way from `/mnt/mlt_runtime/zsh-sync` into `/home/<user>` (shared by both ARM64 and x86_64!).
func applyZshConfigAndSync(defaultUser, defaultShell string, syncZsh bool) (bool, string) {
	ensureZshProfileScript()
	if defaultShell == "" || defaultShell == "zsh" {
		ensureZshInstalledBackground(defaultUser)
	}
	applyDefaultShell(defaultUser, defaultShell)

	if !syncZsh {
		return true, "Zsh sync disabled; default shell set to " + defaultShell
	}

	user := lookupUser(defaultUser)
	if user.Home == "" {
		return false, "Linux user home not found"
	}

	srcZshrc := filepath.Join(mltZshSyncSourceDir, "zshrc")
	srcOmz := filepath.Join(mltZshSyncSourceDir, "oh-my-zsh")

	syncedParts := []string{}

	if st, err := os.Stat(srcOmz); err == nil && st.IsDir() {
		dstOmz := filepath.Join(user.Home, ".oh-my-zsh")
		if err := mirrorDirOneWay(srcOmz, dstOmz, int(user.UID), int(user.GID)); err != nil {
			log.Printf("Failed syncing .oh-my-zsh: %v", err)
			return false, fmt.Sprintf("Failed syncing .oh-my-zsh: %v", err)
		}
		syncedParts = append(syncedParts, ".oh-my-zsh")
	}

	if raw, err := os.ReadFile(srcZshrc); err == nil {
		var sb strings.Builder
		sb.WriteString("# ==========================================================================\n")
		sb.WriteString("# Synced ONE-WAY from macOS ~/.zshrc by MacLinuxSubsystem.\n")
		sb.WriteString("# Do not edit directly if Zsh Sync is enabled — put Linux-only overrides in\n")
		sb.WriteString("# ~/.zshrc.linux.local (sourced automatically at the bottom of this file).\n")
		sb.WriteString("# ==========================================================================\n")
		sb.WriteString("zstyle ':omz:update' mode disabled\n")
		sb.WriteString("DISABLE_AUTO_TITLE=\"true\"\n\n")
		sb.Write(raw)
		if len(raw) > 0 && raw[len(raw)-1] != '\n' {
			sb.WriteByte('\n')
		}
		sb.WriteString("\n# --- MacLinuxSubsystem Linux Integration (Wayland, LTerm Title & Same-Dir Tabs) ---\n")
		sb.WriteString("[ -r /etc/profile.d/mlt-zsh.zsh ] && source /etc/profile.d/mlt-zsh.zsh\n")
		sb.WriteString("[ -r \"$HOME/.zshrc.linux.local\" ] && source \"$HOME/.zshrc.linux.local\"\n")

		dstZshrc := filepath.Join(user.Home, ".zshrc")
		tmpZshrc := dstZshrc + ".mlt-tmp"
		if err := os.WriteFile(tmpZshrc, []byte(sb.String()), 0o644); err != nil {
			return false, fmt.Sprintf("Failed writing .zshrc: %v", err)
		}
		_ = os.Chown(tmpZshrc, int(user.UID), int(user.GID))
		if err := os.Rename(tmpZshrc, dstZshrc); err != nil {
			return false, fmt.Sprintf("Failed installing .zshrc: %v", err)
		}
		syncedParts = append(syncedParts, ".zshrc")
	}

	if len(syncedParts) == 0 {
		return true, "No macOS .zshrc / .oh-my-zsh staged to sync"
	}
	msg := "Synced " + strings.Join(syncedParts, " + ") + " (macOS → Linux, default shell: " + defaultShell + ")"
	log.Printf("[zsh-sync] %s", msg)
	return true, msg
}

func mirrorDirOneWay(srcRoot, dstRoot string, uid, gid int) error {
	if err := os.MkdirAll(dstRoot, 0o755); err != nil {
		return err
	}
	_ = os.Chown(dstRoot, uid, gid)

	desired := map[string]bool{}

	err := filepath.Walk(srcRoot, func(srcPath string, info os.FileInfo, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		rel, err := filepath.Rel(srcRoot, srcPath)
		if err != nil || rel == "." {
			return nil
		}
		desired[rel] = true
		dstPath := filepath.Join(dstRoot, rel)

		linfo, lerr := os.Lstat(srcPath)
		if lerr != nil {
			return nil
		}

		if (linfo.Mode() & os.ModeSymlink) != 0 {
			target, err := os.Readlink(srcPath)
			if err != nil {
				return nil
			}
			_ = os.RemoveAll(dstPath)
			_ = os.MkdirAll(filepath.Dir(dstPath), 0o755)
			if err := os.Symlink(target, dstPath); err == nil {
				_ = os.Lchown(dstPath, uid, gid)
			}
			return nil
		}

		if linfo.IsDir() {
			if err := os.MkdirAll(dstPath, linfo.Mode().Perm()); err != nil {
				return err
			}
			_ = os.Chown(dstPath, uid, gid)
			return nil
		}

		// Copy only if missing or size/mtime differs
		if dstInfo, derr := os.Lstat(dstPath); derr == nil && dstInfo.Mode().IsRegular() {
			if dstInfo.Size() == linfo.Size() && dstInfo.ModTime().Unix() == linfo.ModTime().Unix() {
				return nil
			}
		}

		if err := copyFilePreserve(srcPath, dstPath, linfo, uid, gid); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return err
	}

	// Prune stale files/dirs in Linux that were removed on macOS
	var stale []string
	_ = filepath.Walk(dstRoot, func(dstPath string, info os.FileInfo, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		rel, err := filepath.Rel(dstRoot, dstPath)
		if err != nil || rel == "." {
			return nil
		}
		if !desired[rel] {
			stale = append(stale, dstPath)
		}
		return nil
	})
	for i := len(stale) - 1; i >= 0; i-- {
		_ = os.RemoveAll(stale[i])
	}
	return nil
}

func copyFilePreserve(src, dst string, info os.FileInfo, uid, gid int) error {
	_ = os.MkdirAll(filepath.Dir(dst), 0o755)
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()

	_ = os.Remove(dst)
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode().Perm())
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		return err
	}
	if err := out.Close(); err != nil {
		return err
	}
	_ = os.Chtimes(dst, info.ModTime(), info.ModTime())
	_ = os.Chown(dst, uid, gid)
	return nil
}
