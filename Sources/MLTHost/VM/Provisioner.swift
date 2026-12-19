import Foundation
import Virtualization
import MLTShared

public struct MLTProvisionMarker: Codable {
    public var distro: MLTDistro
    public var provisionedAt: Date
    public var linuxUsername: String
    public var diskSizeGB: Int
}

public enum ProvisionerError: Error, LocalizedError {
    case downloadFailed(String)
    case missingGuestBinary
    case vmBootstrapFailed(String)
    case shellFailed(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .downloadFailed(let msg): return "Download failed: \(msg)"
        case .missingGuestBinary: return "Guest daemon binary (mlt-guestd) not found. Build with `make all`."
        case .vmBootstrapFailed(let msg): return "VM provisioning failed: \(msg)"
        case .shellFailed(let cmd, let code): return "Command `\(cmd)` failed with exit code \(code)"
        }
    }
}

/// Downloads official Ubuntu 26.04 LTS or Debian 13 images and provisions a 64 GB APFS sparse ext4 disk
/// containing BOTH ARM64 (native) and x86_64 (Rosetta/QEMU-User) Linux environments without Homebrew deps.
public final class Provisioner {
    private static let ubuntuKernelURL = "https://cloud-images.ubuntu.com/resolute/current/unpacked/resolute-server-cloudimg-arm64-vmlinuz-generic"
    private static let ubuntuInitrdURL = "https://cloud-images.ubuntu.com/resolute/current/unpacked/resolute-server-cloudimg-arm64-initrd-generic"
    private static let ubuntuSquashfsURL = "https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-arm64.squashfs"
    private static let ubuntuManifestURL = "https://cloud-images.ubuntu.com/resolute/current/resolute-server-cloudimg-arm64.manifest"
    private static let ubuntuPortsPoolPrefix = "http://ports.ubuntu.com/ubuntu-ports/pool/main/l/linux/"
    private static let ubuntuBaseSumsURL = "https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/SHA256SUMS"
    private static let ubuntuBasePrefix = "https://cdimage.ubuntu.com/ubuntu-base/releases/26.04/release/"

    private static let debianArm64TarURL = "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-nocloud-arm64.tar.xz"
    private static let debianAmd64TarURL = "https://cloud.debian.org/images/cloud/trixie/latest/debian-13-nocloud-amd64.tar.xz"

    public static func isProvisioned() -> Bool {
        FileManager.default.fileExists(atPath: MLTPaths.vmProvisionMarker.path) &&
        FileManager.default.fileExists(atPath: MLTPaths.vmDisk.path) &&
        FileManager.default.fileExists(atPath: MLTPaths.vmKernel.path) &&
        FileManager.default.fileExists(atPath: MLTPaths.vmInitrd.path)
    }

    public static func locateGuestBinary() -> URL? {
        let fm = FileManager.default
        let candidates: [URL] = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/mlt-guestd"),
            MLTPaths.installedHostApp.appendingPathComponent("Contents/Resources/mlt-guestd"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("guest/bin/mlt-guestd"),
            MLTPaths.runtimeDir.appendingPathComponent("mlt-guestd")
        ]
        for url in candidates {
            if fm.isExecutableFile(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    public static func syncRuntimeGuestBinary() throws {
        try MLTPaths.ensureDirectories()
        guard let src = locateGuestBinary() else {
            throw ProvisionerError.missingGuestBinary
        }
        let dst = MLTPaths.runtimeDir.appendingPathComponent("mlt-guestd")
        if src.standardizedFileURL != dst.standardizedFileURL {
            if FileManager.default.fileExists(atPath: dst.path) {
                try FileManager.default.removeItem(at: dst)
            }
            try FileManager.default.copyItem(at: src, to: dst)
        }
        chmod(dst.path, 0o755)
    }

    /// Full provisioning workflow (downloads cached assets, creates sparse disk, runs one-shot Linux bootstrap VM).
    public static func provision(
        config: MLTConfig,
        force: Bool = false,
        progress: @escaping (String) -> Void
    ) throws {
        try MLTPaths.ensureDirectories()
        try syncRuntimeGuestBinary()

        if isProvisioned() && !force {
            progress("VM is already provisioned (\(config.distro.displayName)). Use --force to re-provision.")
            return
        }

        let fm = FileManager.default
        let imagesDir = MLTPaths.imagesDir
        let stagingDir = MLTPaths.stagingDir

        // Clean old staging markers
        for file in ["DONE", "ERROR", "provision.sh", "debian-vmlinux", "debian-initrd.img"] {
            try? fm.removeItem(at: stagingDir.appendingPathComponent(file))
        }

        // 1. Download Ubuntu 26.04 kernel, initrd, and squashfs (used as primary OS for ubuntu-26.04
        //    and as a live Linux bootstrap environment for debian-13 so macOS needs zero ext4 tools!)
        let rawKernel = imagesDir.appendingPathComponent("ubuntu-26.04-vmlinuz-raw")
        let ubuntuKernel = imagesDir.appendingPathComponent("ubuntu-26.04-vmlinux")
        let ubuntuInitrd = imagesDir.appendingPathComponent("ubuntu-26.04-initrd.img")
        let ubuntuSquashfs = imagesDir.appendingPathComponent("ubuntu-26.04-arm64.squashfs")

        try downloadIfNeeded(url: ubuntuKernelURL, dest: rawKernel, label: "Ubuntu 26.04 ARM64 kernel", progress: progress)
        try prepareKernelImage(from: rawKernel, to: ubuntuKernel)
        try downloadIfNeeded(url: ubuntuInitrdURL, dest: ubuntuInitrd, label: "Ubuntu 26.04 ARM64 initrd", progress: progress)
        try downloadIfNeeded(url: ubuntuSquashfsURL, dest: ubuntuSquashfs, label: "Ubuntu 26.04 ARM64 squashfs", progress: progress)

        switch config.distro {
        case .ubuntu2604:
            let amd64FileName = try resolveLatestUbuntuAmd64BaseFilename()
            let amd64URL = ubuntuBasePrefix + amd64FileName
            let amd64Tar = imagesDir.appendingPathComponent(amd64FileName)
            try downloadIfNeeded(url: amd64URL, dest: amd64Tar, label: "Ubuntu 26.04 AMD64 base rootfs", progress: progress)
            // Resolve and download matching linux-modules-<ver>-generic deb (provides vmw_vsock_virtio_transport, etc.)
            let (modDebName, modDebURL) = try resolveUbuntuLinuxModulesDeb()
            let modDebDest = imagesDir.appendingPathComponent("ubuntu-26.04-linux-modules.deb")
            try downloadIfNeeded(url: modDebURL, dest: modDebDest, label: "Ubuntu 26.04 kernel modules (\(modDebName))", progress: progress)
            // Link/copy into staging dir for VirtioFS access
            try linkOrCopy(src: amd64Tar, dst: stagingDir.appendingPathComponent("amd64-rootfs.tar.gz"))
            try linkOrCopy(src: modDebDest, dst: stagingDir.appendingPathComponent("linux-modules.deb"))

        case .debian13:
            let debArmTar = imagesDir.appendingPathComponent("debian-13-nocloud-arm64.tar.xz")
            let debAmdTar = imagesDir.appendingPathComponent("debian-13-nocloud-amd64.tar.xz")
            try downloadIfNeeded(url: debianArm64TarURL, dest: debArmTar, label: "Debian 13 (Trixie) ARM64 image", progress: progress)
            try downloadIfNeeded(url: debianAmd64TarURL, dest: debAmdTar, label: "Debian 13 (Trixie) AMD64 image", progress: progress)
            try linkOrCopy(src: debArmTar, dst: stagingDir.appendingPathComponent("debian-arm64.tar.xz"))
            try linkOrCopy(src: debAmdTar, dst: stagingDir.appendingPathComponent("debian-amd64.tar.xz"))
        }

        // Copy guest daemon into staging
        let guestSrc = MLTPaths.runtimeDir.appendingPathComponent("mlt-guestd")
        try linkOrCopy(src: guestSrc, dst: stagingDir.appendingPathComponent("mlt-guestd"))

        // 2. Create 64 GB APFS sparse raw disk image
        progress("Creating \(config.diskSizeGB) GB sparse disk image...")
        try? fm.removeItem(at: MLTPaths.vmSavedState)
        try? fm.removeItem(at: MLTPaths.vmProvisionMarker)
        try? fm.removeItem(at: MLTPaths.vmDisk)
        try createSparseDisk(at: MLTPaths.vmDisk, sizeGB: config.diskSizeGB)

        // 3. Write Linux-side provisioning script into stagingDir
        let script = generateProvisionScript(config: config)
        let scriptURL = stagingDir.appendingPathComponent("provision.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        chmod(scriptURL.path, 0o755)

        // 4. Boot one-shot provisioning VM via Virtualization.framework
        progress("Booting headless Linux provisioner for \(config.distro.displayName) (ARM64 + x86_64)...")
        try runProvisioningVM(
            kernelURL: ubuntuKernel,
            initrdURL: ubuntuInitrd,
            targetDiskURL: MLTPaths.vmDisk,
            squashfsURL: ubuntuSquashfs,
            stagingDirURL: stagingDir,
            progress: progress
        )

        // 5. Verify completion marker
        let errorFile = stagingDir.appendingPathComponent("ERROR")
        if fm.fileExists(atPath: errorFile.path) {
            let errText = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? "Unknown provisioning error"
            throw ProvisionerError.vmBootstrapFailed(errText)
        }
        let doneFile = stagingDir.appendingPathComponent("DONE")
        guard fm.fileExists(atPath: doneFile.path) else {
            throw ProvisionerError.vmBootstrapFailed("Provisioner VM exited without writing DONE marker. Check \(MLTPaths.consoleLogFile.path)")
        }

        // 6. Install final boot kernel + initrd
        switch config.distro {
        case .ubuntu2604:
            try replaceFile(src: ubuntuKernel, dst: MLTPaths.vmKernel)
            try replaceFile(src: ubuntuInitrd, dst: MLTPaths.vmInitrd)
        case .debian13:
            let debRawKernel = stagingDir.appendingPathComponent("debian-vmlinuz")
            let debInitrd = stagingDir.appendingPathComponent("debian-initrd.img")
            if fm.fileExists(atPath: debRawKernel.path) && fm.fileExists(atPath: debInitrd.path) {
                try prepareKernelImage(from: debRawKernel, to: MLTPaths.vmKernel)
                try replaceFile(src: debInitrd, dst: MLTPaths.vmInitrd)
            } else {
                // Safe fallback to Ubuntu kernel if Debian export wasn't present
                try replaceFile(src: ubuntuKernel, dst: MLTPaths.vmKernel)
                try replaceFile(src: ubuntuInitrd, dst: MLTPaths.vmInitrd)
            }
        }

        // Clean up temporary staging links
        for f in ["amd64-rootfs.tar.gz", "linux-modules.deb", "debian-arm64.tar.xz", "debian-amd64.tar.xz", "mlt-guestd", "provision.sh", "DONE", "debian-vmlinuz", "debian-initrd.img"] {
            try? fm.removeItem(at: stagingDir.appendingPathComponent(f))
        }

        // Write provision marker
        let marker = MLTProvisionMarker(
            distro: config.distro,
            provisionedAt: Date(),
            linuxUsername: config.linuxUsername,
            diskSizeGB: config.diskSizeGB
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        let markerData = try encoder.encode(marker)
        try markerData.write(to: MLTPaths.vmProvisionMarker, options: .atomic)
        progress("Provisioning complete! Ready to boot \(config.distro.displayName) (ARM64 + x86_64).")
    }

    // MARK: - Live / Offline Disk Resize (Preserves All Linux Data)

    /// Returns the current logical capacity of `vm/disk.img` in GiB (0 if missing).
    public static func currentDiskLogicalGB() -> Int {
        var st = stat()
        guard lstat(MLTPaths.vmDisk.path, &st) == 0, st.st_size > 0 else { return 0 }
        let gib: Int64 = 1024 * 1024 * 1024
        return Int((st.st_size + gib / 2) / gib)
    }

    /// Resizes `vm/disk.img` via `ftruncate` WITHOUT wiping existing data.
    /// Caller MUST ensure the VM is completely stopped before calling, and when shrinking
    /// MUST shrink the guest ext4 filesystem offline first via `shrinkDiskOffline(toGB:)`.
    public static func resizeDiskFile(toGB: Int) throws {
        guard toGB >= 16 && toGB <= 512 else {
            throw ProvisionerError.vmBootstrapFailed("Disk size must be between 16 GB and 512 GB.")
        }
        let fd = open(MLTPaths.vmDisk.path, O_RDWR)
        guard fd >= 0 else {
            throw ProvisionerError.shellFailed("open(disk.img)", errno)
        }
        defer { close(fd) }
        let bytes = off_t(toGB) * 1024 * 1024 * 1024
        guard ftruncate(fd, bytes) == 0 else {
            throw ProvisionerError.shellFailed("ftruncate(disk.img)", errno)
        }
        _ = fsync(fd)
    }

    /// Safely shrinks the guest ext4 filesystem offline (with `/dev/vda` unmounted) inside a
    /// one-shot maintenance VM, verifies integrity with `e2fsck`, and ONLY THEN truncates `vm/disk.img`.
    public static func shrinkDiskOffline(toGB: Int, progress: @escaping (String) -> Void) throws {
        guard toGB >= 16 && toGB <= 512 else {
            throw ProvisionerError.vmBootstrapFailed("Disk size must be between 16 GB and 512 GB.")
        }
        try MLTPaths.ensureDirectories()
        let fm = FileManager.default
        let imagesDir = MLTPaths.imagesDir
        let stagingDir = MLTPaths.stagingDir

        for file in ["DONE", "ERROR", "provision.sh"] {
            try? fm.removeItem(at: stagingDir.appendingPathComponent(file))
        }

        // Reuse cached live bootstrap squashfs/kernel/initrd (downloads only if images/ cache was cleared)
        let rawKernel = imagesDir.appendingPathComponent("ubuntu-26.04-vmlinuz-raw")
        let ubuntuKernel = imagesDir.appendingPathComponent("ubuntu-26.04-vmlinux")
        let ubuntuInitrd = imagesDir.appendingPathComponent("ubuntu-26.04-initrd.img")
        let ubuntuSquashfs = imagesDir.appendingPathComponent("ubuntu-26.04-arm64.squashfs")

        try downloadIfNeeded(url: ubuntuKernelURL, dest: rawKernel, label: "Ubuntu 26.04 maintenance kernel", progress: progress)
        if !fm.fileExists(atPath: ubuntuKernel.path) {
            try prepareKernelImage(from: rawKernel, to: ubuntuKernel)
        }
        try downloadIfNeeded(url: ubuntuInitrdURL, dest: ubuntuInitrd, label: "Ubuntu 26.04 maintenance initrd", progress: progress)
        try downloadIfNeeded(url: ubuntuSquashfsURL, dest: ubuntuSquashfs, label: "Ubuntu 26.04 maintenance squashfs", progress: progress)

        let script = """
        #!/bin/bash
        set -uo pipefail
        exec >/dev/hvc0 2>&1

        fail() {
            echo "$1" | tee /mnt/ERROR
            sync
            poweroff -f || echo o > /proc/sysrq-trigger
            exit 0
        }

        export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        modprobe ext4 2>/dev/null || true
        modprobe virtio_blk 2>/dev/null || true

        echo "[mlt-provision] Checking ext4 filesystem integrity before shrinking..."
        rc=0
        e2fsck -f -y /dev/vda || rc=$?
        if [ "$rc" -gt 2 ]; then
            fail "e2fsck failed with exit code $rc before shrink; disk was not modified."
        fi

        BLOCK_SIZE="$(dumpe2fs -h /dev/vda 2>/dev/null | awk '/^Block size:/{print $3}')"
        [ -n "$BLOCK_SIZE" ] || BLOCK_SIZE=4096
        TARGET_BYTES=$(( \(toGB) * 1024 * 1024 * 1024 ))
        TARGET_BLOCKS=$(( TARGET_BYTES / BLOCK_SIZE ))

        MIN_BLOCKS="$(resize2fs -P /dev/vda 2>/dev/null | awk -F: '/minimum size/{gsub(/[^0-9]/,"",$2); print $2}')"
        if [ -z "$MIN_BLOCKS" ]; then
            fail "Could not determine minimum ext4 filesystem size; disk was not modified."
        fi

        # Require at least 1 GB headroom above minimum ext4 size for safe shrinking
        SAFE_MIN_BLOCKS=$(( MIN_BLOCKS + (1024 * 1024 * 1024 / BLOCK_SIZE) ))
        if [ "$TARGET_BLOCKS" -lt "$SAFE_MIN_BLOCKS" ]; then
            MIN_GB=$(( (SAFE_MIN_BLOCKS * BLOCK_SIZE + 1073741823) / 1073741824 ))
            fail "Cannot shrink disk to \(toGB) GB: existing Linux files require at least ${MIN_GB} GB (including 1 GB safety margin)."
        fi

        echo "[mlt-provision] Shrinking ext4 filesystem offline to \(toGB) GB (${TARGET_BLOCKS} blocks)..."
        if ! resize2fs /dev/vda "${TARGET_BLOCKS}"; then
            fail "resize2fs failed while shrinking to \(toGB) GB; host disk image was not truncated."
        fi

        echo "[mlt-provision] Verifying resized ext4 filesystem..."
        rc=0
        e2fsck -f -p /dev/vda || rc=$?
        if [ "$rc" -gt 2 ]; then
            fail "Post-shrink e2fsck reported error code $rc; host disk image was not truncated."
        fi

        sync
        echo "OK" > /mnt/DONE
        sync
        echo "[mlt-provision] Offline ext4 shrink succeeded! Powering off maintenance VM."
        poweroff -f || echo o > /proc/sysrq-trigger
        """

        let scriptURL = stagingDir.appendingPathComponent("provision.sh")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        chmod(scriptURL.path, 0o755)

        progress("Booting offline maintenance VM to shrink ext4 to \(toGB) GB...")
        try runProvisioningVM(
            kernelURL: ubuntuKernel,
            initrdURL: ubuntuInitrd,
            targetDiskURL: MLTPaths.vmDisk,
            squashfsURL: ubuntuSquashfs,
            stagingDirURL: stagingDir,
            progress: progress
        )

        defer {
            for f in ["provision.sh", "DONE", "ERROR"] {
                try? fm.removeItem(at: stagingDir.appendingPathComponent(f))
            }
        }

        let errorFile = stagingDir.appendingPathComponent("ERROR")
        if fm.fileExists(atPath: errorFile.path) {
            let errText = (try? String(contentsOf: errorFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Offline shrink failed"
            throw ProvisionerError.vmBootstrapFailed(errText)
        }
        let doneFile = stagingDir.appendingPathComponent("DONE")
        guard fm.fileExists(atPath: doneFile.path) else {
            throw ProvisionerError.vmBootstrapFailed("Maintenance VM exited without confirming shrink completion. Disk image was not truncated.")
        }

        // Guest ext4 is now verified strictly within `toGB` GiB — truncate host disk image safely!
        progress("Truncating macOS sparse disk image to \(toGB) GB...")
        try resizeDiskFile(toGB: toGB)
    }

    public static func updateProvisionMarkerDiskSize(toGB: Int) {
        guard let data = try? Data(contentsOf: MLTPaths.vmProvisionMarker),
              var marker = try? JSONDecoder().decode(MLTProvisionMarker.self, from: data) else {
            return
        }
        marker.diskSizeGB = toGB
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        if let out = try? enc.encode(marker) {
            try? out.write(to: MLTPaths.vmProvisionMarker, options: .atomic)
        }
    }

    // MARK: - Helpers

    private static func resolveUbuntuLinuxModulesDeb() throws -> (String, String) {
        let manifest = try runHostCommand("/usr/bin/curl", ["-fsSL", ubuntuManifestURL])
        for line in manifest.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            if parts.count >= 2 {
                let pkg = String(parts[0])
                let ver = String(parts[1])
                if pkg.hasPrefix("linux-modules-") && pkg.hasSuffix("-generic") {
                    let debName = "\(pkg)_\(ver)_arm64.deb"
                    return (debName, ubuntuPortsPoolPrefix + debName)
                }
            }
        }
        let fallback = "linux-modules-7.0.0-44-generic_7.0.0-44.44_arm64.deb"
        return (fallback, ubuntuPortsPoolPrefix + fallback)
    }

    private static func resolveLatestUbuntuAmd64BaseFilename() throws -> String {
        let output = try runHostCommand("/usr/bin/curl", ["-fsSL", ubuntuBaseSumsURL])
        let matches = output
            .split(separator: "\n")
            .compactMap { line -> String? in
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "*" })
                guard let name = parts.last.map(String.init),
                      name.hasPrefix("ubuntu-base-26.04"),
                      name.hasSuffix("-base-amd64.tar.gz") else { return nil }
                return name
            }
            .sorted()
        guard let latest = matches.last else {
            return "ubuntu-base-26.04.1-base-amd64.tar.gz"
        }
        return latest
    }

    private static func downloadIfNeeded(
        url: String,
        dest: URL,
        label: String,
        progress: (String) -> Void
    ) throws {
        if FileManager.default.fileExists(atPath: dest.path) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
            if let size = attrs?[.size] as? NSNumber, size.int64Value > 1024 * 1024 {
                progress("Using cached \(label) (\(size.int64Value / 1024 / 1024) MB)")
                return
            }
        }
        progress("Downloading \(label)...")
        let tmp = dest.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: tmp)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        proc.arguments = ["-fL", "--retry", "3", "--progress-bar", "-o", tmp.path, url]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            throw ProvisionerError.downloadFailed("curl exited \(proc.terminationStatus) for \(url)")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tmp, to: dest)
    }

    /// VZLinuxBootLoader requires a raw uncompressed ARM64 Linux `Image` (with `"ARMd"` at offset 0x38).
    /// Unwraps:
    /// 1. Raw uncompressed ARM64 Image (copies directly)
    /// 2. Raw gzipped Image (`1f 8b`)
    /// 3. EFI zboot (`MZ\x00\x00zimg`, standalone or inside a PE UKI/stubble wrapper like Ubuntu 26.04!)
    ///    supporting `zstd`, `gzip`, and `xz` compressed payloads.
    private static func prepareKernelImage(from raw: URL, to dest: URL) throws {
        let data = try Data(contentsOf: raw)
        let armMagic = Data([0x41, 0x52, 0x4D, 0x64]) // "ARMd"

        // 1. Already uncompressed ARM64 Image?
        if data.count > 0x40 && data.subdata(in: 0x38..<0x3C) == armMagic {
            try replaceFile(src: raw, dst: dest)
            return
        }

        // 2. Plain gzipped kernel?
        if data.count >= 2 && data[0] == 0x1F && data[1] == 0x8B {
            try decompressStream(tool: "/usr/bin/gzip", args: ["-dc"], input: data, to: dest)
            return
        }

        // 3. EFI zboot (`MZ\x00\x00zimg`), either at offset 0 or inside a PE `.linux` section (Ubuntu 26.04 UKI)
        let zbootSig = Data([0x4D, 0x5A, 0x00, 0x00, 0x7A, 0x69, 0x6D, 0x67]) // "MZ\0\0zimg"
        if let range = data.range(of: zbootSig) {
            let base = range.lowerBound
            guard base + 0x28 <= data.count else {
                throw ProvisionerError.vmBootstrapFailed("Truncated EFI zboot header in kernel image")
            }
            let payloadOff = Int(data.subdata(in: (base + 8)..<(base + 12)).withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            })
            let payloadSize = Int(data.subdata(in: (base + 12)..<(base + 16)).withUnsafeBytes {
                UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))
            })
            let compRaw = data.subdata(in: (base + 0x18)..<(base + 0x28))
            let compName = String(data: compRaw.prefix(while: { $0 != 0 }), encoding: .ascii) ?? "zstd"

            let start = base + payloadOff
            let end = start + payloadSize
            guard start >= 0 && end <= data.count && payloadSize > 0 else {
                throw ProvisionerError.vmBootstrapFailed("Invalid EFI zboot payload bounds (\(start)..\(end))")
            }
            let payload = data.subdata(in: start..<end)

            switch compName {
            case "zstd":
                try decompressZstd(input: payload, to: dest)
            case "gzip":
                try decompressStream(tool: "/usr/bin/gzip", args: ["-dc"], input: payload, to: dest)
            case "xz":
                try decompressStream(tool: "/usr/bin/xz", args: ["-dc"], input: payload, to: dest)
            default:
                throw ProvisionerError.vmBootstrapFailed("Unsupported EFI zboot compression: \(compName)")
            }

            // Sanity-check extracted ARM64 Image header
            let outFh = try FileHandle(forReadingFrom: dest)
            let hdr = outFh.readData(ofLength: 0x40)
            try outFh.close()
            guard hdr.count >= 0x3C && hdr.subdata(in: 0x38..<0x3C) == armMagic else {
                throw ProvisionerError.vmBootstrapFailed("Extracted zboot kernel is missing ARM64 Image magic")
            }
            return
        }

        // Fallback: copy as-is
        try replaceFile(src: raw, dst: dest)
    }

    private static func decompressZstd(input: Data, to dest: URL) throws {
        let zstdCandidates = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
        if let zstdBin = zstdCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            try decompressStream(tool: zstdBin, args: ["-dc"], input: input, to: dest)
            return
        }
        // Fallback: Python 3.14+ stdlib compression.zstd
        let pyCandidates = ["/opt/homebrew/bin/python3", "/usr/bin/python3"]
        for py in pyCandidates where FileManager.default.isExecutableFile(atPath: py) {
            let tmpIn = dest.appendingPathExtension("zst")
            try input.write(to: tmpIn)
            defer { try? FileManager.default.removeItem(at: tmpIn) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: py)
            proc.arguments = [
                "-c",
                "import sys, compression.zstd as z; open(sys.argv[2],'wb').write(z.decompress(open(sys.argv[1],'rb').read()))",
                tmpIn.path,
                dest.path
            ]
            try proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0 { return }
        }
        throw ProvisionerError.vmBootstrapFailed("zstd binary (or Python 3.14) required to decompress Ubuntu 26.04 zstd kernel")
    }

    private static func decompressStream(tool: String, args: [String], input: Data, to dest: URL) throws {
        let tmpIn = dest.appendingPathExtension("compressed")
        try input.write(to: tmpIn)
        defer { try? FileManager.default.removeItem(at: tmpIn) }

        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let inHandle = try FileHandle(forReadingFrom: tmpIn)
        let outHandle = try FileHandle(forWritingTo: dest)
        defer {
            try? inHandle.close()
            try? outHandle.close()
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: tool)
        proc.arguments = args
        proc.standardInput = inHandle
        proc.standardOutput = outHandle
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw ProvisionerError.shellFailed("\(tool) \(args.joined(separator: " "))", proc.terminationStatus)
        }
    }

    private static func createSparseDisk(at url: URL, sizeGB: Int) throws {
        let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw ProvisionerError.shellFailed("open(disk)", errno)
        }
        defer { close(fd) }
        let bytes = off_t(sizeGB) * 1024 * 1024 * 1024
        guard ftruncate(fd, bytes) == 0 else {
            throw ProvisionerError.shellFailed("ftruncate(disk)", errno)
        }
    }

    private static func linkOrCopy(src: URL, dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        do {
            try fm.linkItem(at: src, to: dst)
        } catch {
            try fm.copyItem(at: src, to: dst)
        }
    }

    private static func replaceFile(src: URL, dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        try fm.copyItem(at: src, to: dst)
    }

    private static func runHostCommand(_ path: String, _ args: [String]) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw ProvisionerError.shellFailed(path, proc.terminationStatus)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // MARK: - Linux Provisioning Script (runs inside one-shot squashfs Linux VM)

    private static func generateProvisionScript(config: MLTConfig) -> String {
        let user = config.linuxUsername
        let distro = config.distro.rawValue
        let macHome = MLTPaths.homeDirectory.path
        let macUser = NSUserName()
        let x86Backend = config.x86Backend.rawValue

        return """
        #!/bin/bash
        set -euo pipefail
        exec >/dev/hvc0 2>&1

        trap 'echo "PROVISION ERROR at line $LINENO" | tee /mnt/ERROR; sync; poweroff -f || echo o > /proc/sysrq-trigger' ERR

        echo "[mlt-provision] Starting provisioning for distro=\(distro), user=\(user)"
        export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

        # Ensure loop, ext4, overlay modules are loaded
        modprobe ext4 2>/dev/null || true
        modprobe loop 2>/dev/null || true
        modprobe virtio_blk 2>/dev/null || true

        mkdir -p /tmp/target /tmp/work

        if [ "\(distro)" = "ubuntu-26.04" ]; then
            echo "[mlt-provision] Formatting /dev/vda as ext4..."
            mkfs.ext4 -F -L mlt-root /dev/vda
            mount /dev/vda /tmp/target

            echo "[mlt-provision] Copying Ubuntu 26.04 ARM64 rootfs from squashfs..."
            # Copy top-level directories from the live squashfs root (excluding virtual/runtime mounts)
            for item in /*; do
                base="$(basename "$item")"
                case "$base" in
                    proc|sys|dev|tmp|mnt|run|media|lost+found) continue ;;
                esac
                cp -a "$item" /tmp/target/
            done
            mkdir -p /tmp/target/{proc,sys,dev,tmp,mnt,run,media}
            chmod 1777 /tmp/target/tmp

            if [ -f /mnt/linux-modules.deb ]; then
                echo "[mlt-provision] Installing full Ubuntu 26.04 kernel modules (vsock, virtiofs, binfmt_misc)..."
                dpkg-deb -x /mnt/linux-modules.deb /tmp/target
            fi

            echo "[mlt-provision] Extracting Ubuntu 26.04 AMD64 rootfs..."
            mkdir -p /tmp/target/var/lib/mlt/roots/x86_64
            tar -xzf /mnt/amd64-rootfs.tar.gz -C /tmp/target/var/lib/mlt/roots/x86_64
        else
            echo "[mlt-provision] Extracting Debian 13 (Trixie) ARM64 image..."
            mkdir -p /tmp/work/deb-arm /tmp/work/deb-amd
            tar -xJf /mnt/debian-arm64.tar.xz -C /tmp/work/deb-arm
            ARM_RAW="$(ls /tmp/work/deb-arm/*.raw | head -n 1)"

            echo "[mlt-provision] Formatting /dev/vda as ext4..."
            mkfs.ext4 -F -L mlt-root /dev/vda
            mount /dev/vda /tmp/target

            # Mount Debian ARM64 root partition (partition 1) via loop
            LOOP_ARM="$(losetup --find --partscan --show "$ARM_RAW")"
            PART_ARM=""
            for p in "${LOOP_ARM}p1" "${LOOP_ARM}p2" "${LOOP_ARM}p3"; do
                if [ -b "$p" ] && blkid -o value -s TYPE "$p" 2>/dev/null | grep -q ext4; then
                    PART_ARM="$p"
                    break
                fi
            done
            mkdir -p /tmp/work/arm-mnt
            mount -o ro "$PART_ARM" /tmp/work/arm-mnt
            echo "[mlt-provision] Copying Debian 13 ARM64 rootfs..."
            cp -a /tmp/work/arm-mnt/. /tmp/target/
            # Export Debian 13 kernel & initrd so future boots use Debian's own kernel
            VMLINUZ="$(ls /tmp/work/arm-mnt/boot/vmlinuz-* 2>/dev/null | sort -V | tail -n 1 || true)"
            INITRD="$(ls /tmp/work/arm-mnt/boot/initrd.img-* 2>/dev/null | sort -V | tail -n 1 || true)"
            if [ -n "$VMLINUZ" ] && [ -n "$INITRD" ]; then
                cp "$VMLINUZ" /mnt/debian-vmlinuz
                cp "$INITRD" /mnt/debian-initrd.img
                echo "[mlt-provision] Exported Debian 13 kernel: $(basename "$VMLINUZ")"
            fi
            umount /tmp/work/arm-mnt
            losetup -d "$LOOP_ARM"
            rm -rf /tmp/work/deb-arm

            echo "[mlt-provision] Extracting Debian 13 (Trixie) AMD64 rootfs..."
            tar -xJf /mnt/debian-amd64.tar.xz -C /tmp/work/deb-amd
            AMD_RAW="$(ls /tmp/work/deb-amd/*.raw | head -n 1)"
            LOOP_AMD="$(losetup --find --partscan --show "$AMD_RAW")"
            PART_AMD=""
            for p in "${LOOP_AMD}p1" "${LOOP_AMD}p2" "${LOOP_AMD}p3"; do
                if [ -b "$p" ] && blkid -o value -s TYPE "$p" 2>/dev/null | grep -q ext4; then
                    PART_AMD="$p"
                    break
                fi
            done
            mkdir -p /tmp/work/amd-mnt /tmp/target/var/lib/mlt/roots/x86_64
            mount -o ro "$PART_AMD" /tmp/work/amd-mnt
            cp -a /tmp/work/amd-mnt/. /tmp/target/var/lib/mlt/roots/x86_64/
            umount /tmp/work/amd-mnt
            losetup -d "$LOOP_AMD"
            rm -rf /tmp/work/deb-amd
        fi

        echo "[mlt-provision] Configuring base system, networking, user, and power optimizations..."

        # Write clean fstab for direct /dev/vda root
        cat > /tmp/target/etc/fstab << 'EOF'
        /dev/vda / ext4 defaults,noatime,discard 0 1
        EOF

        echo "linux" > /tmp/target/etc/hostname
        cat > /tmp/target/etc/hosts << 'EOF'
        127.0.0.1 localhost linux linux-arm64 linux-x86_64
        ::1 localhost ip6-localhost ip6-loopback
        EOF

        # Configure DHCP networking via systemd-networkd (works on both Ubuntu 26.04 and Debian 13)
        mkdir -p /tmp/target/etc/systemd/network
        cat > /tmp/target/etc/systemd/network/10-mlt-virtio.network << 'EOF'
        [Match]
        Name=en* eth*

        [Network]
        DHCP=yes
        EOF

        # Remove netplan cloud-init artifacts if present so boot is instant
        rm -f /tmp/target/etc/netplan/50-cloud-init.yaml 2>/dev/null || true

        # Configure ARM64 Ubuntu 26.04 apt sources to ports.ubuntu.com (cloud-init is disabled for battery savings)
        if [ "\(distro)" = "ubuntu-26.04" ]; then
            cat > /tmp/target/etc/apt/sources.list.d/ubuntu.sources << 'APTEOF'
        Types: deb
        URIs: http://ports.ubuntu.com/ubuntu-ports/
        Suites: resolute resolute-updates resolute-backports resolute-security
        Components: main universe restricted multiverse
        Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
        APTEOF
        fi

        # Reliable DNS via Apple vmnet DNS forwarder (works behind corporate/university firewalls & VPNs)
        rm -f /tmp/target/etc/resolv.conf
        cat > /tmp/target/etc/resolv.conf << 'EOF'
        nameserver 192.168.64.1
        nameserver 1.1.1.1
        options timeout:2 attempts:2
        EOF
        rm -f /tmp/target/var/lib/mlt/roots/x86_64/etc/resolv.conf
        cp /tmp/target/etc/resolv.conf /tmp/target/var/lib/mlt/roots/x86_64/etc/resolv.conf
        cp /tmp/target/etc/hosts /tmp/target/var/lib/mlt/roots/x86_64/etc/hosts

        # Install guest daemon + runtime launcher wrapper
        mkdir -p /tmp/target/usr/local/bin /tmp/target/usr/local/sbin /tmp/target/mnt/mac /tmp/target/mnt/rosetta /tmp/target/mnt/mlt_runtime /tmp/target/run/mlt
        cp /mnt/mlt-guestd /tmp/target/usr/local/bin/mlt-guestd
        chmod 0755 /tmp/target/usr/local/bin/mlt-guestd

        cat > /tmp/target/etc/mlt-guest.env << EOF
        MLT_USER=\(user)
        MLT_MAC_HOME=\(macHome)
        MLT_MAC_USER=\(macUser)
        MLT_X86_BACKEND=\(x86Backend)
        MLT_DISTRO=\(distro)
        EOF

        cat > /tmp/target/usr/local/sbin/mlt-guest-start.sh << 'EOF'
        #!/bin/bash
        set -e
        source /etc/mlt-guest.env || true
        modprobe vsock 2>/dev/null || true
        modprobe vmw_vsock_virtio_transport 2>/dev/null || true
        modprobe virtiofs 2>/dev/null || true
        modprobe binfmt_misc 2>/dev/null || true
        modprobe virtio_balloon 2>/dev/null || true

        mkdir -p /mnt/mac /mnt/shared /mnt/rosetta /mnt/mlt_runtime /run/mlt
        chmod 0777 /run/mlt
        mountpoint -q /mnt/mac || mount -t virtiofs mlt_mac_home /mnt/mac 2>/dev/null || true
        mountpoint -q /mnt/shared || mount -t virtiofs mlt_shares /mnt/shared 2>/dev/null || true
        mountpoint -q /mnt/rosetta || mount -t virtiofs mlt_rosetta /mnt/rosetta 2>/dev/null || true
        mountpoint -q /mnt/mlt_runtime || mount -t virtiofs mlt_runtime /mnt/mlt_runtime 2>/dev/null || true

        # Create macOS home symlink path inside Linux so host paths resolve transparently
        if [ -n "${MLT_MAC_HOME:-}" ] && [ ! -e "$MLT_MAC_HOME" ]; then
            mkdir -p "$(dirname "$MLT_MAC_HOME")"
            ln -sfn /mnt/mac "$MLT_MAC_HOME"
        fi

        # Refresh local binary from VirtioFS runtime share (copy onto ext4, NOT /run which is noexec!)
        if [ -f /mnt/mlt_runtime/mlt-guestd ]; then
            cp -f /mnt/mlt_runtime/mlt-guestd /usr/local/bin/mlt-guestd.new
            chmod 0755 /usr/local/bin/mlt-guestd.new
            mv -f /usr/local/bin/mlt-guestd.new /usr/local/bin/mlt-guestd
        fi
        exec /usr/local/bin/mlt-guestd
        EOF
        chmod 0755 /tmp/target/usr/local/sbin/mlt-guest-start.sh

        # Systemd unit for mlt-guestd (starts fast, no dependencies on slow cloud-init/snap)
        cat > /tmp/target/etc/systemd/system/mlt-guestd.service << 'EOF'
        [Unit]
        Description=MacLinuxTerminal Guest Daemon
        After=local-fs.target systemd-udevd.service
        Before=multi-user.target

        [Service]
        Type=simple
        ExecStart=/usr/local/sbin/mlt-guest-start.sh
        Restart=always
        RestartSec=1
        OOMScoreAdjust=-500
        StandardOutput=journal+console
        StandardError=journal+console

        [Install]
        WantedBy=multi-user.target
        EOF
        mkdir -p /tmp/target/etc/systemd/system/multi-user.target.wants
        ln -sf /etc/systemd/system/mlt-guestd.service /tmp/target/etc/systemd/system/multi-user.target.wants/mlt-guestd.service

        # Mount virtual FS into target to create user & configure services cleanly
        mount --bind /dev /tmp/target/dev
        mount --bind /proc /tmp/target/proc
        mount --bind /sys /tmp/target/sys

        cat > /tmp/target/tmp/mlt-chroot-setup.sh << 'CHROOT_EOF'
        #!/bin/bash
        set -e
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        MLT_TARGET_USER="\(user)"

        # Generate kernel module dependency index so modprobe finds vmw_vsock_virtio_transport immediately
        for kdir in /lib/modules/*; do
            if [ -d "$kdir" ]; then
                depmod -a "$(basename "$kdir")" 2>/dev/null || true
            fi
        done

        # Enable systemd-networkd & mlt-guestd
        systemctl enable systemd-networkd.service 2>/dev/null || true
        systemctl enable mlt-guestd.service 2>/dev/null || true

        # Disable battery-draining background bloat (snapd, cloud-init, unattended-upgrades, apt timers)
        for svc in snapd.service snapd.socket snapd.seeded.service cloud-init.service cloud-init-local.service cloud-config.service cloud-final.service apt-daily.timer apt-daily-upgrade.timer motd-news.timer fwupd.service ModemManager.service udisks2.service; do
            systemctl disable "$svc" 2>/dev/null || true
            systemctl mask "$svc" 2>/dev/null || true
        done
        mkdir -p /etc/cloud && touch /etc/cloud/cloud-init.disabled 2>/dev/null || true

        # Create default Linux user with passwordless sudo
        if ! id -u "$MLT_TARGET_USER" >/dev/null 2>&1; then
            useradd -m -s /bin/bash -G sudo,video,render,audio "$MLT_TARGET_USER" 2>/dev/null || useradd -m -s /bin/bash "$MLT_TARGET_USER"
        fi
        mkdir -p /etc/sudoers.d
        chmod 0750 /etc/sudoers.d
        echo "$MLT_TARGET_USER ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-mlt-$MLT_TARGET_USER"
        chmod 0440 "/etc/sudoers.d/90-mlt-$MLT_TARGET_USER"

        # Mirror user in x86_64 rootfs with matching UID/GID
        UID_VAL=$(id -u "$MLT_TARGET_USER")
        GID_VAL=$(id -g "$MLT_TARGET_USER")
        if ! grep -q "^${MLT_TARGET_USER}:" /var/lib/mlt/roots/x86_64/etc/passwd; then
            echo "${MLT_TARGET_USER}:x:${UID_VAL}:${GID_VAL}:MacLinuxTerminal User:/home/${MLT_TARGET_USER}:/bin/bash" >> /var/lib/mlt/roots/x86_64/etc/passwd
            echo "${MLT_TARGET_USER}:x:${GID_VAL}:" >> /var/lib/mlt/roots/x86_64/etc/group
            echo "${MLT_TARGET_USER}:*:19000:0:99999:7:::" >> /var/lib/mlt/roots/x86_64/etc/shadow
        fi
        mkdir -p /var/lib/mlt/roots/x86_64/etc/sudoers.d "/var/lib/mlt/roots/x86_64/home/${MLT_TARGET_USER}" /var/lib/mlt/roots/x86_64/mnt/mac /var/lib/mlt/roots/x86_64/run/mlt
        chmod 0750 /var/lib/mlt/roots/x86_64/etc/sudoers.d
        echo "$MLT_TARGET_USER ALL=(ALL) NOPASSWD:ALL" > "/var/lib/mlt/roots/x86_64/etc/sudoers.d/90-mlt-$MLT_TARGET_USER"
        chmod 0440 "/var/lib/mlt/roots/x86_64/etc/sudoers.d/90-mlt-$MLT_TARGET_USER"

        # Configure Wayland-native (zero X11) environment, clean prompt & terminal title
        cat > /etc/profile.d/mlt.sh << 'PROF'
        export WAYLAND_DISPLAY=wayland-0
        export XDG_RUNTIME_DIR=/run/mlt
        export GDK_BACKEND=wayland
        export QT_QPA_PLATFORM=wayland
        export MOZ_ENABLE_WAYLAND=1
        export ELECTRON_OZONE_PLATFORM_HINT=wayland
        export SDL_VIDEODRIVER=wayland
        export WINIT_UNIX_BACKEND=wayland
        export CLUTTER_BACKEND=wayland
        export LIBGL_ALWAYS_SOFTWARE=1
        export MLT_ARCH=$(uname -m)
        if [ "$MLT_ARCH" = "aarch64" ]; then
            _MLS_LABEL="arm64"
            _MLS_TITLE="LTerm(Arm)"
        else
            _MLS_LABEL="$MLT_ARCH"
            _MLS_TITLE="LTerm(${MLT_ARCH})"
        fi
        if [ -n "${PS1:-}" ]; then
            _mls_update_cwd() {
                printf '%s' "$PWD" > "/run/mlt/last-cwd-${_MLS_LABEL}" 2>/dev/null || true
                printf '\\e]7;file://linux%s\\a' "$PWD"
            }
            case ";${PROMPT_COMMAND:-};" in
                *";_mls_update_cwd;"*) ;;
                *) PROMPT_COMMAND="_mls_update_cwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
            esac
            PS1="\\[\\e]0;${_MLS_TITLE} — \\w\\a\\]\\[\\033[01;32m\\]\\u@linux-${_MLS_LABEL}\\[\\033[00m\\]:\\[\\033[01;34m\\]\\w\\[\\033[00m\\]\\$ "
        fi
        PROF
        mkdir -p /var/lib/mlt/roots/x86_64/etc/profile.d
        cp /etc/profile.d/mlt.sh /var/lib/mlt/roots/x86_64/etc/profile.d/mlt.sh
        # Ensure interactive bash keeps the architecture-aware prompt & title after ~/.bashrc runs
        if [ -f "/home/${MLT_TARGET_USER}/.bashrc" ] && ! grep -q "mlt.sh" "/home/${MLT_TARGET_USER}/.bashrc"; then
            echo '[ -r /etc/profile.d/mlt.sh ] && source /etc/profile.d/mlt.sh' >> "/home/${MLT_TARGET_USER}/.bashrc"
        fi
        CHROOT_EOF
        chmod 0755 /tmp/target/tmp/mlt-chroot-setup.sh
        chroot /tmp/target /tmp/mlt-chroot-setup.sh
        rm -f /tmp/target/tmp/mlt-chroot-setup.sh

        umount /tmp/target/sys /tmp/target/proc /tmp/target/dev
        sync
        umount /tmp/target
        sync

        echo "OK" > /mnt/DONE
        sync
        echo "[mlt-provision] Provisioning succeeded! Powering off bootstrap VM."
        poweroff -f || echo o > /proc/sysrq-trigger
        """
    }

    // MARK: - One-shot Provisioning VZVirtualMachine runner

    private static func runProvisioningVM(
        kernelURL: URL,
        initrdURL: URL,
        targetDiskURL: URL,
        squashfsURL: URL,
        stagingDirURL: URL,
        progress: @escaping (String) -> Void
    ) throws {
        let vmConfig = VZVirtualMachineConfiguration()
        vmConfig.cpuCount = min(max(2, ProcessInfo.processInfo.processorCount / 2), 4)
        vmConfig.memorySize = 2 * 1024 * 1024 * 1024 // 2 GB for fast tar/cp

        let bootLoader = VZLinuxBootLoader(kernelURL: kernelURL)
        bootLoader.initialRamdiskURL = initrdURL
        bootLoader.commandLine = "console=hvc0 root=/dev/vdb rootfstype=squashfs ro init=/bin/sh -- -c \"mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev 2>/dev/null; mount -t tmpfs tmp /tmp; modprobe virtiofs 2>/dev/null; mount -t virtiofs mlt_staging /mnt && exec /bin/bash /mnt/provision.sh\""
        vmConfig.bootLoader = bootLoader

        let targetAttachment = try VZDiskImageStorageDeviceAttachment(url: targetDiskURL, readOnly: false)
        let squashAttachment = try VZDiskImageStorageDeviceAttachment(url: squashfsURL, readOnly: true)
        vmConfig.storageDevices = [
            VZVirtioBlockDeviceConfiguration(attachment: targetAttachment),
            VZVirtioBlockDeviceConfiguration(attachment: squashAttachment)
        ]

        let stagingShare = VZSingleDirectoryShare(directory: VZSharedDirectory(url: stagingDirURL, readOnly: false))
        let stagingFS = VZVirtioFileSystemDeviceConfiguration(tag: "mlt_staging")
        stagingFS.share = stagingShare
        vmConfig.directorySharingDevices = [stagingFS]

        // Virtio console so we stream progress & log to vm-console.log
        let consolePipe = Pipe()
        let serialConfig = VZVirtioConsoleDeviceSerialPortConfiguration()
        serialConfig.attachment = VZFileHandleSerialPortAttachment(
            fileHandleForReading: nil,
            fileHandleForWriting: consolePipe.fileHandleForWriting
        )
        vmConfig.serialPorts = [serialConfig]
        vmConfig.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        try vmConfig.validate()

        let vmQueue = DispatchQueue(label: "dev.maclinuxterminal.provision-vm")
        let vm = VZVirtualMachine(configuration: vmConfig, queue: vmQueue)

        // Stream console output to log + progress
        FileManager.default.createFile(atPath: MLTPaths.consoleLogFile.path, contents: nil)
        let consoleLog = try? FileHandle(forWritingTo: MLTPaths.consoleLogFile)
        consolePipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { return }
            consoleLog?.write(data)
            if let text = String(data: data, encoding: .utf8) {
                for line in text.split(separator: "\n") where line.contains("[mlt-provision]") {
                    progress(String(line))
                }
            }
        }

        let finished = DispatchSemaphore(value: 0)
        var vmError: Error?

        class ProvisionDelegate: NSObject, VZVirtualMachineDelegate {
            let onStop: (Error?) -> Void
            init(onStop: @escaping (Error?) -> Void) { self.onStop = onStop }
            func guestDidStop(_ virtualMachine: VZVirtualMachine) { onStop(nil) }
            func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) { onStop(error) }
        }

        let delegate = ProvisionDelegate { err in
            vmError = err
            finished.signal()
        }
        vm.delegate = delegate

        var startErr: Error?
        let started = DispatchSemaphore(value: 0)
        vmQueue.async {
            vm.start { result in
                if case .failure(let err) = result {
                    startErr = err
                }
                started.signal()
            }
        }
        started.wait()
        if let err = startErr {
            throw ProvisionerError.vmBootstrapFailed(err.localizedDescription)
        }

        // Wait up to 10 minutes for provisioning VM to finish and power off
        let waitRes = finished.wait(timeout: .now() + 600)
        consolePipe.fileHandleForReading.readabilityHandler = nil
        try? consoleLog?.close()

        if waitRes == .timedOut {
            vmQueue.sync { vm.stop { _ in } }
            throw ProvisionerError.vmBootstrapFailed("Provisioning timed out after 10 minutes.")
        }
        if let err = vmError {
            throw ProvisionerError.vmBootstrapFailed(err.localizedDescription)
        }
        _ = delegate // keep alive until finished
    }
}
