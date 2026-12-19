import Foundation
import MLTShared

/// Stages a strict one-way snapshot of macOS `~/.zshrc` and `~/.oh-my-zsh` into the read-only
/// VirtioFS runtime directory (`MLTPaths.zshSyncDir`), so Linux receives fresh Zsh & Oh-My-Zsh
/// settings on every VM start/resume without ever writing back to macOS (and even if `/mnt/mac` is disabled!).
public final class ZshSyncManager: @unchecked Sendable {
    public struct SyncInfo: Equatable, Sendable {
        public var hasMacZshrc: Bool
        public var hasMacOhMyZsh: Bool
        public var lastSyncedAt: Date?
        public var lastSummary: String
    }

    private let lock = NSLock()
    private let stageLock = NSLock()
    private var lastFingerprint: String = ""
    private var lastInfo: SyncInfo

    private static let excludedNames: Set<String> = [
        ".git", ".github", ".devcontainer", "cache", "log", ".DS_Store"
    ]

    public init() {
        let fm = FileManager.default
        let zshrc = MLTPaths.homeDirectory.appendingPathComponent(".zshrc")
        let omz = MLTPaths.homeDirectory.appendingPathComponent(".oh-my-zsh")
        self.lastInfo = SyncInfo(
            hasMacZshrc: fm.fileExists(atPath: zshrc.path),
            hasMacOhMyZsh: fm.fileExists(atPath: omz.path),
            lastSyncedAt: nil,
            lastSummary: "Waiting for next VM start"
        )
    }

    public func status() -> SyncInfo {
        lock.withLock { lastInfo }
    }

    /// Stages macOS `~/.zshrc` & `~/.oh-my-zsh` into `MLTPaths.zshSyncDir` (one-way).
    /// Returns `true` if staged files were updated (or `force == true`).
    @discardableResult
    public func stageSnapshotFromMac(force: Bool = false) -> (updated: Bool, summary: String) {
        stageLock.lock()
        defer { stageLock.unlock() }
        let fm = FileManager.default
        let home = MLTPaths.homeDirectory
        let srcZshrc = home.appendingPathComponent(".zshrc")
        let srcOmz = home.appendingPathComponent(".oh-my-zsh")

        let hasZshrc = fm.fileExists(atPath: srcZshrc.path)
        let hasOmz = fm.fileExists(atPath: srcOmz.path)

        guard hasZshrc || hasOmz else {
            let msg = "No ~/.zshrc or ~/.oh-my-zsh found on macOS"
            lock.withLock {
                lastInfo = SyncInfo(hasMacZshrc: false, hasMacOhMyZsh: false, lastSyncedAt: Date(), lastSummary: msg)
            }
            return (false, msg)
        }

        let fp = computeFingerprint(zshrc: hasZshrc ? srcZshrc : nil, omzDir: hasOmz ? srcOmz : nil)
        let stageRoot = MLTPaths.zshSyncDir
        let stageZshrc = stageRoot.appendingPathComponent("zshrc")
        let stageOmz = stageRoot.appendingPathComponent("oh-my-zsh", isDirectory: true)

        let alreadyCurrent: Bool = lock.withLock {
            !force && fp == lastFingerprint && fm.fileExists(atPath: stageRoot.path)
        }
        if alreadyCurrent {
            let msg = "Up to date (macOS → Linux)"
            lock.withLock {
                lastInfo = SyncInfo(hasMacZshrc: hasZshrc, hasMacOhMyZsh: hasOmz, lastSyncedAt: Date(), lastSummary: msg)
            }
            return (false, msg)
        }

        do {
            try fm.createDirectory(at: stageRoot, withIntermediateDirectories: true)

            if hasZshrc {
                let data = try Data(contentsOf: srcZshrc)
                try data.write(to: stageZshrc, options: .atomic)
            } else {
                try? fm.removeItem(at: stageZshrc)
            }

            if hasOmz {
                try mirrorDirectoryOneWay(from: srcOmz, to: stageOmz)
            } else {
                try? fm.removeItem(at: stageOmz)
            }

            var parts: [String] = []
            if hasZshrc { parts.append(".zshrc") }
            if hasOmz { parts.append(".oh-my-zsh") }
            let summary = "Synced \(parts.joined(separator: " + ")) (macOS → Linux)"
            lock.withLock {
                lastFingerprint = fp
                lastInfo = SyncInfo(hasMacZshrc: hasZshrc, hasMacOhMyZsh: hasOmz, lastSyncedAt: Date(), lastSummary: summary)
            }
            MLTLogger.shared.log("Staged one-way Zsh sync: \(summary)")
            return (true, summary)
        } catch {
            let msg = "Zsh staging failed: \(error.localizedDescription)"
            MLTLogger.shared.log(msg, level: "WARN")
            lock.withLock {
                lastInfo = SyncInfo(hasMacZshrc: hasZshrc, hasMacOhMyZsh: hasOmz, lastSyncedAt: lastInfo.lastSyncedAt, lastSummary: msg)
            }
            return (false, msg)
        }
    }

    private func computeFingerprint(zshrc: URL?, omzDir: URL?) -> String {
        var acc: UInt64 = 14695981039346656037
        func mix(_ str: String) {
            for b in str.utf8 {
                acc ^= UInt64(b)
                acc = acc &* 1099511628211
            }
        }

        let fm = FileManager.default
        if let z = zshrc, let attrs = try? fm.attributesOfItem(atPath: z.path) {
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            mix("zshrc:\(size):\(Int64(mtime))")
        }
        if let omz = omzDir, let en = fm.enumerator(
            at: omz,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) {
            let baseLen = omz.path.count
            for case let url as URL in en {
                let name = url.lastPathComponent
                if Self.excludedNames.contains(name) || name.hasPrefix(".zcompdump") {
                    en.skipDescendants()
                    continue
                }
                let rel = String(url.path.dropFirst(baseLen))
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey])
                if vals?.isDirectory == true { continue }
                let sz = vals?.fileSize ?? 0
                let mt = Int64(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                mix("\(rel):\(sz):\(mt)")
            }
        }
        return String(acc, radix: 16)
    }

    private func mirrorDirectoryOneWay(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst, withIntermediateDirectories: true)

        var desiredRelPaths = Set<String>()
        let srcBase = src.standardizedFileURL.path

        if let en = fm.enumerator(
            at: src,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) {
            for case let itemURL as URL in en {
                let name = itemURL.lastPathComponent
                if Self.excludedNames.contains(name) || name.hasPrefix(".zcompdump") {
                    en.skipDescendants()
                    continue
                }
                let stdPath = itemURL.standardizedFileURL.path
                guard stdPath.hasPrefix(srcBase + "/") else { continue }
                let rel = String(stdPath.dropFirst(srcBase.count + 1))
                desiredRelPaths.insert(rel)

                let targetURL = dst.appendingPathComponent(rel)
                let vals = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])

                if vals?.isSymbolicLink == true {
                    let linkDest = try fm.destinationOfSymbolicLink(atPath: itemURL.path)
                    try? fm.removeItem(at: targetURL)
                    try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: linkDest)
                } else if vals?.isDirectory == true {
                    try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
                } else {
                    // Copy only if missing or size/mtime differs
                    let dstVals = try? targetURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let sameSize = (dstVals?.fileSize == vals?.fileSize)
                    let sameTime: Bool
                    if let t1 = dstVals?.contentModificationDate, let t2 = vals?.contentModificationDate {
                        sameTime = abs(t1.timeIntervalSince(t2)) < 1.0
                    } else {
                        sameTime = false
                    }
                    if !sameSize || !sameTime {
                        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? fm.removeItem(at: targetURL)
                        try fm.copyItem(at: itemURL, to: targetURL)
                    }
                }
            }
        }

        // Prune stale files/dirs removed from macOS ~/.oh-my-zsh
        let dstBase = dst.standardizedFileURL.path
        if let dstEn = fm.enumerator(at: dst, includingPropertiesForKeys: nil) {
            var toDelete: [URL] = []
            for case let itemURL as URL in dstEn {
                let stdPath = itemURL.standardizedFileURL.path
                guard stdPath.hasPrefix(dstBase + "/") else { continue }
                let rel = String(stdPath.dropFirst(dstBase.count + 1))
                if !desiredRelPaths.contains(rel) {
                    toDelete.append(itemURL)
                }
            }
            for u in toDelete.reversed() {
                try? fm.removeItem(at: u)
            }
        }
    }
}
