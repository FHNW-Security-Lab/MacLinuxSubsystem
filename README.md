# MacLinuxSubsystem (`mls` / `mlt`)

Native Apple Silicon macOS Linux subsystem powered by Apple's `Virtualization.framework` — running **ARM64** and **x86_64** Linux side-by-side without a visible VM window, with **zero-X11 native Wayland GUI apps**, default `/Applications/LTerm(Arm).app` & `/Applications/LTerm(x86_64).app`, opt-in `/Applications/Linux Apps/*.app` launchers, optional **iTerm2** integration, and strict **macOS Power Saving (Modes 1–3)**.

> **macOS Terminal & iTerm2 remain untouched**: `MacLinuxSubsystem` never overwrites macOS `Terminal.app` or changes iTerm2's default macOS startup profile. It only adds two optional iTerm2 Dynamic Profiles (`LTerm(Arm)` and `LTerm(x86_64)`), and also works from any terminal via `mls shell` or with native Linux Wayland terminals (such as `foot`, `alacritty`, or `kitty`).

## Highlights

- **Dual Architecture in One Headless VM**:
  - Native **ARM64** Linux (full Apple Silicon performance)
  - Full **x86_64** (`amd64`) Linux environment powered by **Apple Rosetta for Linux** (`VZLinuxRosettaDirectoryShare`, `binfmt_misc` `OCF` flags) with automatic fallback to `qemu-x86_64-static`.
- **Distro Choice**: Supports **Ubuntu 26.04 LTS (`ubuntu-26.04`)** and **Debian 13 (`debian-13`)**.
- **Zero-X11 Native Wayland GUI**:
  - Built-in Swift Rootless Wayland Compositor over Virtio-VSOCK (no XQuartz, no X11, no desktop VM window).
  - Maps every Linux Wayland `xdg_toplevel` directly to a native Retina macOS `NSWindow` (`scale = 2`), popups to floating `NSPanel`s, plus bidirectional macOS `NSPasteboard` ↔ Wayland clipboard sync.
  - **Dynamic macOS Keyboard Layout Mirroring**: Introspects your active macOS layout (e.g. `AltGr WEur` / `de (us)` with `Option+a` → `ä`, `Option+o` → `ö`, `Option+u` → `ü`, `Option+s` → `ß`, `Option+e` → `€`) directly into XKB via `UCKeyTranslate`.
- **Seamless iTerm2 Integration (Optional)**:
  - Adds two Dynamic Profiles (`LTerm(Arm)` and `LTerm(x86_64)`) without modifying macOS `Terminal.app` or changing iTerm2's default macOS startup profile.
  - **Open New Tab in Same Folder (Linux & macOS)**: Configurable toggle in **Settings → iTerm2 & Tabs**, the **Menu Bar dropdown**, and `mls config set same-folder-tab true|false` — enabling same-directory new tabs (`Cmd+T` / `Ctrl+T` / `Cmd+D`) for **both** Linux terminals (tracking each tab's exact Linux `$PWD` via OSC 7) and iTerm2's native macOS `Default` profile.
- **Opt-In `/Applications/Linux Apps/*.app` Launchers (Default: None)** + Default Terminal Apps:
  - `/Applications/LTerm(Arm).app` and `/Applications/LTerm(x86_64).app` are enabled by default (toggleable in Settings).
  - Linux GUI apps are **opt-in** (default: none linked) — toggle individual apps in **Settings → Linux Apps**, the menu bar, or via `mls apps link <app>` / `mls apps unlink <app>`.
- **1-Click USB Device Passthrough (Tray Icon & Settings)**:
  - Share external macOS USB devices directly into Linux (visible in both ARM64 & x86_64) via the **Menu Bar Tray Icon → `USB Devices`** submenu, **Settings → Sharing & Zsh**, or `mls usb list|attach|detach`.
  - Uses native macOS IOKit USB + Virtio-VSOCK + Linux kernel `vhci-hcd` (USB/IP) — zero restricted Apple entitlements, zero extra guest packages, zero idle battery overhead.
- **Configurable Live Host ↔ Linux File Sharing**:
  - Share macOS Home (`~` → `/mnt/mac` & `~/Mac`, toggleable Read/Write or Read-Only) plus unlimited custom macOS folders mounted **live** without rebooting at `/mnt/shared/<name>` & `~/Shared/<name>` via `VZMultipleDirectoryShare` (**Settings → Sharing & Zsh** or `mls shares add|remove|list`).
- **Zsh Default Shell & Automatic One-Way macOS Sync**:
  - Defaults to `zsh` in both ARM64 and x86_64 Linux and automatically one-way syncs macOS `~/.zshrc` & `~/.oh-my-zsh` on every VM start and resume (never writes back to macOS; put Linux-only overrides in `~/.zshrc.linux.local`). Toggleable in **Settings → Sharing & Zsh** or `mls config set zsh-sync true|false`.
- **macOS VPN & Corporate Firewall Ready**:
  - Built-in **Host/VPN Networking** over Virtio-VSOCK (toggleable live in **Settings → VM & Network**): routes Linux DNS directly through macOS's native resolver (`mDNSResponder` / split-DNS / `/etc/hosts`) and outbound TCP through native macOS host sockets, with automatic VPN interface detection and MTU clamping — works seamlessly with Cisco AnyConnect, GlobalProtect, WireGuard, OpenVPN, Tailscale, and corporate firewalls.
- **Host → Guest NAT & Port Forwarding (Opt-In Tray Menu + Optional WSL2 Auto-Forward)**:
  - **Safe Opt-In by Default (All Linux Listening Ports)**: Linux ports are **not** automatically exposed to macOS. Click **Menu Bar Tray Icon → `Forwarded Ports`** (just like `USB Devices`) or **Settings → VM & Network** to 1-click forward/stop **any** listening Linux port (whether bound to `127.0.0.1`, `0.0.0.0`, NAT IP, Docker/LAN IP, `::1`, or `::`, in ARM64 or x86_64) to macOS `localhost`.
  - **Smart `+1` Conflict Handling & Auto-Cleanup**: If macOS already uses the port (even on `0.0.0.0` / `[::]`), MacLinuxSubsystem automatically offers `+1` (e.g. `localhost:8001 → Linux :8000`). As soon as a Linux process stops and frees its port, the macOS port forward is automatically removed and freed.
  - **Optional WSL2-Style Auto-Forward**: Toggle **Auto-forward Linux listening ports to macOS localhost (WSL2-style)** in **Settings → VM & Network** (or `mls config set auto-forward-ports true`) to automatically expose new Linux listeners (auto-offsetting `+1` if macOS already uses the port).
  - **Persistent Custom NAT Rules & Live Guest NAT IP**: Displays live **Linux NAT IP** & **Host Gateway** in Settings and `mls status`, and supports persistent custom rules (`127.0.0.1` or LAN `0.0.0.0`, e.g. `localhost:8080 → Linux :80`). All forwarded traffic runs over Virtio-VSOCK (`port 5006`) so it works even while corporate VPNs are active and wakes a paused VM on demand with 0% idle CPU.
- **Storage Visibility, Live/Offline Disk Resize, Clean Reset & Delete All Data**:
  - **Settings → Storage & Reset** shows live APFS sparse Linux disk usage (`actual macOS space used / virtual capacity`), cached image size, total storage, **Change Virtual Disk Size** (`16–512 GB` — prompts for reboot and automatically resizes both the sparse disk image and the guest `ext4` filesystem while preserving all data), plus 1-click **Reset & Reinstall Clean Linux** and **Delete All Linux Data** (also via `mls resize-disk`, `mls reset`, and `mls delete-data`).
- **Start at macOS Login (Optional)**:
  - Toggle **Start MacLinuxSubsystem automatically at macOS login** in **Settings → VM & Network → Startup & Login**, directly in the **Menu Bar Tray Icon (`Start at macOS Login`)**, or via `mls config set launch-at-login true|false`. Installs a user LaunchAgent (`--background`) while keeping the Linux VM stopped (0% CPU, 0 MB RAM) until you open a terminal or Linux app.
- **Focused Menu Bar Tray & Full Native Settings UI**:
  - The **Menu Bar Tray Icon** stays focused on safe daily actions: live VM/power status, 1-click **New LTerm(Arm)** & **New LTerm(x86_64)**, **Linux GUI Apps** launch/link, 1-click **USB Devices** sharing (auto-refreshed on open), 1-click **Forwarded Ports** (opt-in for any listening Linux port, auto-refreshed on open), **Power Mode 1–3**, VM Start/Pause/Stop, **Start at macOS Login**, **iTerm2: New Tab in Same Folder**, and **Settings…**.
  - Destructive, refresh/rescan, and advanced diagnostic actions live exclusively in **Settings** (`mls settings` or `⌘,`):
    - **Settings → Linux Apps**: `Rescan Apps` and `Unlink All`
    - **Settings → Sharing & Zsh**: Live folder shares, `Sync Zsh Now`, and manual USB `Refresh`
    - **Settings → iTerm2 & Tabs**: `Install / Refresh Profiles`
    - **Settings → Storage & Reset**: Disk resize, `Reset & Reinstall Clean Linux`, and `Delete All Data…`
    - **Settings → VM & Network**: Host/VPN Networking, live Guest NAT IP, WSL2 Auto-Forward toggle, persistent Custom NAT rules, `Reveal Logs`, and `Reveal Config`
- **macOS Power Saving (Live-Switchable Modes 1–3)**:
  - **Mode 1 (`balanced`, default)**: Auto-pauses (`vm.pause()`, **0% CPU**, ~30 ms wake) after 60 s AC / 30 s Battery / 15 s Low Power Mode, then suspends to disk / stops after 15 min AC / 5 min Battery to reclaim 100% of RAM.
  - **Mode 2 (`instant`)**: Auto-pauses to 0% CPU while keeping RAM warm for instant ~30 ms wake.
  - **Mode 3 (`aggressive`)**: Cleanly shuts down the VM 5 s after the last terminal and GUI window close (0% CPU, 0 MB RAM).
  - Never holds `IOPMAssertion` sleep blockers; pauses immediately on macOS sleep / lid close; syncs Linux clock & macOS DNS automatically on wake (works behind corporate/university firewalls and VPNs).

## Build & Install

Requirements: Apple Silicon Mac (macOS 14+), Swift Command Line Tools, Go (for cross-compiling the static ARM64 Linux guest daemon).

```bash
make install
```

This builds and ad-hoc signs `/Applications/MacLinuxSubsystem.app` with `com.apple.security.virtualization` and symlinks `~/.local/bin/mls` (alias `mlt`). Make sure `~/.local/bin` is on your `PATH`.

## Quick Start

```bash
# Provision Ubuntu 26.04 LTS (ARM64 + x86_64) — or use --distro debian-13
mls init --distro ubuntu-26.04

# Open interactive terminals (or launch LTerm(Arm).app / LTerm(x86_64).app)
mls shell                  # native ARM64 Linux (default: zsh)
mls shell --arch x86_64    # x86_64 Linux via Rosetta (default: zsh)

# Run commands directly
mls run --arch arm64 -- uname -m     # aarch64
mls run --arch x86_64 -- uname -m    # x86_64

# Install & launch native Wayland GUI apps (zero X11!)
mls run -- sudo apt update && mls run -- sudo apt install -y foot galculator
mls run --gui -- galculator

# Open native macOS Settings UI (or click "Settings…" in the menu bar)
mls settings

# Opt-in: link only the apps you want into /Applications/Linux Apps/ (default: none)
mls apps list
mls apps link galculator
mls apps unlink galculator
mls apps unlink-all

# Share external USB devices into Linux (also 1-click in Menu Bar Tray Icon -> USB Devices)
mls usb list
mls usb attach 2109:8884
mls usb detach 2109:8884

# Opt-in Host -> Guest port forwarding for any Linux listening port (also 1-click in Menu Bar -> Forwarded Ports)
mls ports list
mls ports forward 8000                 # offers +1 if macOS already uses 8000 (or pass --auto-offset)
mls ports unforward 8000
mls ports add-rule 8080 80 --bind 127.0.0.1 --name web
mls ports remove-rule 8080

# Configure live Host <-> Linux shared folders (/mnt/shared/<name> & ~/Shared/<name>)
mls shares list
mls shares add ~/Downloads --name Downloads
mls shares remove Downloads

# One-way Zsh & Oh-My-Zsh sync (macOS -> Linux, runs automatically on VM start/resume)
mls zsh sync

# Switch power-saving mode live (1, 2, or 3)
mls power mode 1   # Balanced (Pause -> Suspend/Stop)
mls power mode 2   # Instant Pause (0% CPU, warm RAM)
mls power mode 3   # Aggressive Stop (shutdown after last window closes)

# Storage, disk resize (preserves data), clean reset, and full data deletion
mls status                         # includes Linux sparse disk usage & VPN status
mls resize-disk 128 --yes          # reboots VM & resizes disk + guest ext4 filesystem
mls reset --distro ubuntu-26.04 --disk-gb 64 --yes
mls delete-data --yes

# Manual VM controls
mls power pause
mls power resume
mls power stop
```

## Configuration

Config is stored at `~/Library/Application Support/MacLinuxSubsystem/config.json`:

```bash
mls config show
mls config set x86-backend auto         # auto | rosetta | qemu
mls config set keyboard auto            # auto (mirrors macOS layout) | de-us | us | de
mls config set same-folder-tab true     # enables same-folder new tab in iTerm2 (Linux & native macOS)
mls config set ctrl-t-tab true          # Ctrl+T opens new Linux tab in addition to Cmd+T
mls config set vpn-network true         # route Linux DNS & TCP through macOS host sockets / VPN
mls config set auto-forward-ports false # WSL2-style auto-forward for Linux listening ports (default: false / opt-in)
mls config set zsh-sync true            # one-way sync macOS ~/.zshrc & ~/.oh-my-zsh on VM start/resume
mls config set default-shell zsh        # zsh | bash
mls config set share-mac-home true      # mount macOS ~ at /mnt/mac (and ~/Mac)
mls config set share-mac-home-ro false  # read-only macOS home share
mls config set launch-at-login true     # start silently in menu bar on macOS login/boot (VM stays stopped)
mls config set disk-gb 64               # virtual sparse disk capacity (16..512 GB, used on reset/init)
mls config set ram 4096
mls config set cpu 4
mls config set idle-pause-battery 30
mls config set idle-stop-battery 300
```
