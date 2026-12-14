//go:build linux

package main

import (
	"bufio"
	"encoding/base64"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

type desktopApp struct {
	ID         string   `json:"id"`
	Arch       string   `json:"arch"`
	Name       string   `json:"name"`
	Comment    string   `json:"comment,omitempty"`
	Exec       string   `json:"exec"`
	IconName   string   `json:"iconName,omitempty"`
	IconExt    string   `json:"iconExt,omitempty"`
	IconBase64 string   `json:"iconBase64,omitempty"`
	Categories []string `json:"categories,omitempty"`
}

func scanAllDesktopApps(username string) []desktopApp {
	var apps []desktopApp
	apps = append(apps, scanArchDesktopApps("arm64", "", username)...)
	if st, err := os.Stat(x86RootDir); err == nil && st.IsDir() {
		apps = append(apps, scanArchDesktopApps("x86_64", x86RootDir, username)...)
	}
	sort.Slice(apps, func(i, j int) bool {
		if apps[i].Name != apps[j].Name {
			return apps[i].Name < apps[j].Name
		}
		return apps[i].Arch < apps[j].Arch
	})
	return apps
}

func scanArchDesktopApps(arch, rootPrefix, username string) []desktopApp {
	dirs := []string{
		filepath.Join(rootPrefix, "/usr/share/applications"),
		filepath.Join(rootPrefix, "/usr/local/share/applications"),
	}
	if username != "" && arch == "arm64" {
		dirs = append(dirs, filepath.Join("/home", username, ".local/share/applications"))
	}

	seen := make(map[string]bool)
	var out []desktopApp
	for _, dir := range dirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".desktop") {
				continue
			}
			if seen[e.Name()] {
				continue
			}
			app, ok := parseDesktopFile(filepath.Join(dir, e.Name()), e.Name(), arch, rootPrefix)
			if !ok {
				continue
			}
			seen[e.Name()] = true
			out = append(out, app)
		}
	}
	return out
}

func parseDesktopFile(fullPath, id, arch, rootPrefix string) (desktopApp, bool) {
	f, err := os.Open(fullPath)
	if err != nil {
		return desktopApp{}, false
	}
	defer f.Close()

	inEntry := false
	fields := make(map[string]string)
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			inEntry = (line == "[Desktop Entry]")
			continue
		}
		if !inEntry {
			continue
		}
		idx := strings.IndexByte(line, '=')
		if idx <= 0 {
			continue
		}
		k := strings.TrimSpace(line[:idx])
		v := strings.TrimSpace(line[idx+1:])
		if _, exists := fields[k]; !exists {
			fields[k] = v
		}
	}

	if fields["Type"] != "Application" {
		return desktopApp{}, false
	}
	if strings.EqualFold(fields["NoDisplay"], "true") || strings.EqualFold(fields["Hidden"], "true") {
		return desktopApp{}, false
	}
	if strings.EqualFold(fields["Terminal"], "true") {
		return desktopApp{}, false
	}
	name := fields["Name"]
	execLine := sanitizeExec(fields["Exec"])
	if name == "" || execLine == "" {
		return desktopApp{}, false
	}

	app := desktopApp{
		ID:       id,
		Arch:     arch,
		Name:     name,
		Comment:  fields["Comment"],
		Exec:     execLine,
		IconName: fields["Icon"],
	}
	if cats := fields["Categories"]; cats != "" {
		for _, c := range strings.Split(cats, ";") {
			if c != "" {
				app.Categories = append(app.Categories, c)
			}
		}
	}
	if app.IconName != "" {
		if ext, b64 := resolveIconBase64(app.IconName, rootPrefix); b64 != "" {
			app.IconExt = ext
			app.IconBase64 = b64
		}
	}
	return app, true
}

func sanitizeExec(raw string) string {
	// Strip XDG field codes (%f, %F, %u, %U, %i, %c, %k, %d, %D, %n, %N, %v, %m)
	fields := strings.Fields(raw)
	var clean []string
	for _, tok := range fields {
		if len(tok) == 2 && tok[0] == '%' {
			continue
		}
		clean = append(clean, tok)
	}
	return strings.Join(clean, " ")
}

func resolveIconBase64(iconName, rootPrefix string) (string, string) {
	candidates := []string{}
	if strings.HasPrefix(iconName, "/") {
		candidates = append(candidates, filepath.Join(rootPrefix, strings.TrimPrefix(iconName, "/")))
	} else {
		// Prefer high-res PNGs, then scalable SVG, then pixmaps
		sizes := []string{"512x512", "256x256", "128x128", "64x64", "48x48"}
		themes := []string{"hicolor", "Adwaita", "Yaru", "breeze"}
		for _, theme := range themes {
			for _, sz := range sizes {
				candidates = append(candidates, filepath.Join(rootPrefix, "/usr/share/icons", theme, sz, "apps", iconName+".png"))
			}
			candidates = append(candidates, filepath.Join(rootPrefix, "/usr/share/icons", theme, "scalable/apps", iconName+".svg"))
		}
		candidates = append(candidates,
			filepath.Join(rootPrefix, "/usr/share/pixmaps", iconName+".png"),
			filepath.Join(rootPrefix, "/usr/share/pixmaps", iconName+".svg"),
			filepath.Join(rootPrefix, "/usr/share/pixmaps", iconName),
		)
	}

	for _, p := range candidates {
		data, err := os.ReadFile(p)
		if err != nil || len(data) == 0 || len(data) > 2*1024*1024 {
			continue
		}
		ext := strings.TrimPrefix(strings.ToLower(filepath.Ext(p)), ".")
		if ext != "png" && ext != "svg" {
			// Detect PNG header
			if len(data) > 8 && data[0] == 0x89 && data[1] == 'P' && data[2] == 'N' && data[3] == 'G' {
				ext = "png"
			} else {
				continue
			}
		}
		return ext, base64.StdEncoding.EncodeToString(data)
	}
	return "", ""
}

func findDesktopExec(arch, desktopID, username string) (string, bool) {
	rootPrefix := ""
	if arch == "x86_64" {
		rootPrefix = x86RootDir
	}
	dirs := []string{
		filepath.Join(rootPrefix, "/usr/share/applications"),
		filepath.Join(rootPrefix, "/usr/local/share/applications"),
	}
	if username != "" && arch == "arm64" {
		dirs = append(dirs, filepath.Join("/home", username, ".local/share/applications"))
	}
	for _, d := range dirs {
		p := filepath.Join(d, filepath.Base(desktopID))
		if app, ok := parseDesktopFile(p, desktopID, arch, rootPrefix); ok {
			return app.Exec, true
		}
	}
	return "", false
}

// Pure-Go Linux inotify watcher (zero CPU polling!) for /usr/share/applications changes.
func watchDesktopDirs(username string, onChange func()) {
	const (
		inCreate  = 0x00000100
		inDelete  = 0x00000200
		inMovedTo = 0x00000080
		inMovedFr = 0x00000040
		inCloseWr = 0x00000008
	)
	fd, err := syscall.InotifyInit1(syscall.IN_CLOEXEC)
	if err != nil {
		log.Printf("inotify_init1 failed: %v", err)
		return
	}
	defer syscall.Close(fd)

	mask := uint32(inCreate | inDelete | inMovedTo | inMovedFr | inCloseWr)
	watchPaths := []string{
		"/usr/share/applications",
		"/usr/local/share/applications",
		filepath.Join(x86RootDir, "/usr/share/applications"),
		filepath.Join(x86RootDir, "/usr/local/share/applications"),
	}
	if username != "" {
		userApps := filepath.Join("/home", username, ".local/share/applications")
		_ = os.MkdirAll(userApps, 0o755)
		watchPaths = append(watchPaths, userApps)
	}
	for _, p := range watchPaths {
		if st, err := os.Stat(p); err == nil && st.IsDir() {
			_, _ = syscall.InotifyAddWatch(fd, p, mask)
		}
	}

	buf := make([]byte, 8192)
	var debounce *time.Timer
	for {
		n, err := syscall.Read(fd, buf)
		if err == syscall.EINTR {
			continue
		}
		if err != nil || n <= 0 {
			return
		}
		_ = unsafe.Sizeof(syscall.InotifyEvent{})
		if debounce != nil {
			debounce.Stop()
		}
		debounce = time.AfterFunc(800*time.Millisecond, onChange)
	}
}
