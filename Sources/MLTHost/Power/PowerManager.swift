import Foundation
import AppKit
import IOKit.ps
import MLTShared

public protocol PowerManagerDelegate: AnyObject {
    func powerManagerDidUpdate(_ manager: PowerManager)
}

/// Battery-first macOS Power Saving engine supporting live switching between Modes 1, 2, and 3.
/// - Zero IOPMAssertions (never blocks macOS system sleep).
/// - Zero background polling timers while VM is stopped.
/// - Immediately pauses VM on macOS lid close / sleep notification.
/// - Adapts idle timeouts automatically on Battery and macOS Low Power Mode.
public final class PowerManager: @unchecked Sendable {
    public weak var delegate: PowerManagerDelegate?

    private let lock = NSLock()
    private let vmManager: VMManager
    private var config: MLTConfig

    private var _activePTYSessions: Int = 0
    private var _activeGUIWindows: Int = 0
    private var _keepAwakeCount: Int = 0
    private var _onBattery: Bool = false
    private var _lowPowerMode: Bool = false

    private var idleSince: Date?
    private var pausedSince: Date?
    private var watchdogTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "dev.maclinuxterminal.power")
    private var powerSourceRunLoopSource: CFRunLoopSource?

    public var activePTYSessions: Int { lock.withLock { _activePTYSessions } }
    public var activeGUIWindows: Int { lock.withLock { _activeGUIWindows } }
    public var keepAwakeCount: Int { lock.withLock { _keepAwakeCount } }
    public var onBattery: Bool { lock.withLock { _onBattery } }
    public var lowPowerMode: Bool { lock.withLock { _lowPowerMode } }
    public var powerMode: MLTPowerMode { lock.withLock { config.powerMode } }

    public var totalActiveCount: Int {
        lock.withLock { _activePTYSessions + _activeGUIWindows + _keepAwakeCount }
    }

    public var currentIdleSeconds: Int {
        lock.withLock {
            guard let idleSince else { return 0 }
            return max(0, Int(Date().timeIntervalSince(idleSince)))
        }
    }

    public var effectivePauseTimeoutSeconds: Int {
        lock.withLock {
            if config.powerMode == .aggressive {
                return config.aggressiveGraceSeconds
            }
            if _lowPowerMode { return config.idlePauseSecondsLowPower }
            if _onBattery { return config.idlePauseSecondsBattery }
            return config.idlePauseSecondsAC
        }
    }

    public var effectiveStopTimeoutSeconds: Int? {
        lock.withLock {
            switch config.powerMode {
            case .balanced:
                if _lowPowerMode { return config.idleStopSecondsLowPower }
                if _onBattery { return config.idleStopSecondsBattery }
                return config.idleStopSecondsAC
            case .instant:
                return nil
            case .aggressive:
                return config.aggressiveGraceSeconds
            }
        }
    }

    public init(vmManager: VMManager, config: MLTConfig) {
        self.vmManager = vmManager
        self.config = config
        self._lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        self._onBattery = Self.queryIsOnBattery()
        setupSystemObservers()
    }

    deinit {
        if let src = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode)
        }
        stopWatchdog()
    }

    public func updateConfig(_ newConfig: MLTConfig) {
        lock.withLock {
            self.config = newConfig
        }
        evaluateIdleWatchdogState()
        notifyDelegate()
    }

    public func setPowerMode(_ mode: MLTPowerMode) throws {
        var cfg = lock.withLock { () -> MLTConfig in
            self.config.powerMode = mode
            return self.config
        }
        cfg.powerMode = mode
        try cfg.save()
        MLTLogger.shared.log("Power mode changed to \(mode.displayName)")
        evaluateIdleWatchdogState()
        notifyDelegate()
    }

    // MARK: - Activity Tracking

    public func ptySessionBegan() {
        lock.withLock {
            _activePTYSessions += 1
            idleSince = nil
            pausedSince = nil
        }
        stopWatchdog()
        notifyDelegate()
    }

    public func ptySessionEnded() {
        lock.withLock {
            _activePTYSessions = max(0, _activePTYSessions - 1)
            if _activePTYSessions + _activeGUIWindows + _keepAwakeCount == 0 {
                idleSince = Date()
            }
        }
        evaluateIdleWatchdogState()
        notifyDelegate()
    }

    public func guiWindowOpened() {
        lock.withLock {
            _activeGUIWindows += 1
            idleSince = nil
            pausedSince = nil
        }
        stopWatchdog()
        notifyDelegate()
    }

    public func guiWindowClosed() {
        lock.withLock {
            _activeGUIWindows = max(0, _activeGUIWindows - 1)
            if _activePTYSessions + _activeGUIWindows + _keepAwakeCount == 0 {
                idleSince = Date()
            }
        }
        evaluateIdleWatchdogState()
        notifyDelegate()
    }

    /// Resets the idle timer on transient traffic (such as an active forwarded TCP connection)
    /// without blocking idle sleep once traffic stops.
    public func noteTransientActivity() {
        lock.withLock {
            if _activePTYSessions + _activeGUIWindows + _keepAwakeCount == 0 {
                idleSince = Date()
                pausedSince = nil
            }
        }
    }

    public func onVMStateChanged(_ state: MLTVMState) {
        lock.withLock {
            if state == .paused {
                if pausedSince == nil { pausedSince = Date() }
            } else if state == .running {
                pausedSince = nil
                if _activePTYSessions + _activeGUIWindows + _keepAwakeCount == 0 && idleSince == nil {
                    idleSince = Date()
                }
            } else if state == .stopped || state == .notProvisioned {
                idleSince = nil
                pausedSince = nil
            }
        }
        evaluateIdleWatchdogState()
        notifyDelegate()
    }

    // MARK: - Watchdog (only active when VM is running/paused with 0 active sessions)

    private func evaluateIdleWatchdogState() {
        let vmState = vmManager.state
        let active = totalActiveCount
        if active == 0 && (vmState == .running || vmState == .paused) {
            lock.withLock {
                if idleSince == nil { idleSince = Date() }
            }
            startWatchdogIfNeeded()
        } else {
            stopWatchdog()
        }
    }

    private func startWatchdogIfNeeded() {
        timerQueue.async { [weak self] in
            guard let self else { return }
            if self.watchdogTimer != nil { return }
            let timer = DispatchSource.makeTimerSource(queue: self.timerQueue)
            // Coarse 2s leeway lets macOS coalesce CPU wakeups efficiently!
            timer.schedule(deadline: .now() + 2.0, repeating: 5.0, leeway: .seconds(2))
            timer.setEventHandler { [weak self] in
                self?.watchdogTick()
            }
            self.watchdogTimer = timer
            timer.resume()
        }
    }

    private func stopWatchdog() {
        timerQueue.async { [weak self] in
            self?.watchdogTimer?.cancel()
            self?.watchdogTimer = nil
        }
    }

    private func watchdogTick() {
        if totalActiveCount > 0 {
            stopWatchdog()
            return
        }

        let state = vmManager.state
        if state == .stopped || state == .notProvisioned || state == .stopping || state == .suspending {
            stopWatchdog()
            return
        }

        let mode = powerMode
        let idle = currentIdleSeconds

        switch mode {
        case .aggressive:
            let grace = lock.withLock { config.aggressiveGraceSeconds }
            if idle >= grace && (state == .running || state == .paused) {
                stopWatchdog()
                vmManager.gracefulStop(reason: "Power Mode 3 (Aggressive): idle \(idle)s with 0 sessions")
            }

        case .instant:
            let pauseTimeout = effectivePauseTimeoutSeconds
            if state == .running && idle >= pauseTimeout {
                vmManager.pauseVM(reason: "Power Mode 2 (Instant Pause): idle \(idle)s")
                // Once paused in Instant mode, stop timer completely -> zero host wakeups!
                stopWatchdog()
            } else if state == .paused {
                stopWatchdog()
            }

        case .balanced:
            let pauseTimeout = effectivePauseTimeoutSeconds
            let stopTimeout = effectiveStopTimeoutSeconds ?? 900

            if state == .running && idle >= pauseTimeout {
                vmManager.pauseVM(reason: "Power Mode 1 (Balanced): idle \(idle)s -> 0% CPU")
            } else if state == .paused {
                let pausedDur = lock.withLock { () -> Int in
                    guard let ps = pausedSince else { return idle }
                    return Int(Date().timeIntervalSince(ps))
                }
                if pausedDur >= stopTimeout {
                    stopWatchdog()
                    vmManager.suspendOrStopToReclaimRAM(reason: "Power Mode 1 (Balanced): paused \(pausedDur)s -> reclaiming RAM")
                }
            }
        }
    }

    // MARK: - macOS Sleep / Wake / Battery / Low Power Mode Observers

    private func setupSystemObservers() {
        let wsNC = NSWorkspace.shared.notificationCenter
        wsNC.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            MLTLogger.shared.log("macOS entering sleep -> pausing Linux VM immediately")
            if self.vmManager.state == .running {
                self.vmManager.pauseVM(reason: "macOS system sleep")
            }
        }

        wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            MLTLogger.shared.log("macOS woke from sleep")
            if self.vmManager.state == .paused && self.totalActiveCount > 0 {
                // Active terminal/GUI window exists -> resume smoothly & resync guest clock
                self.vmManager.ensureRunning { _ in }
            }
            self.refreshPowerState()
        }

        NotificationCenter.default.addObserver(
            forName: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshPowerState()
        }

        // Subscribe to AC <-> Battery transitions via IOKit Power Sources
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ptr in
            guard let ptr else { return }
            let mgr = Unmanaged<PowerManager>.fromOpaque(ptr).takeUnretainedValue()
            mgr.refreshPowerState()
        }, ctx)?.takeRetainedValue() {
            powerSourceRunLoopSource = src
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
        }
    }

    private func refreshPowerState() {
        let bat = Self.queryIsOnBattery()
        let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled
        let changed = lock.withLock { () -> Bool in
            let diff = (_onBattery != bat) || (_lowPowerMode != lpm)
            _onBattery = bat
            _lowPowerMode = lpm
            return diff
        }
        if changed {
            MLTLogger.shared.log("Power source updated: onBattery=\(bat), lowPowerMode=\(lpm)")
            if (bat || lpm) && vmManager.state == .running && totalActiveCount == 0 {
                evaluateIdleWatchdogState()
            }
            notifyDelegate()
        }
    }

    private static func queryIsOnBattery() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(blob)?.takeRetainedValue() as String? else {
            return false
        }
        return type == kIOPSBatteryPowerValue
    }

    private func notifyDelegate() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.delegate?.powerManagerDidUpdate(self)
        }
    }
}
