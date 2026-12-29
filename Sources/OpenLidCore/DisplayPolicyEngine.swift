import Foundation

/// Coordinates display-disable policy and enforces all anti-blackout safety invariants.
public final class DisplayPolicyEngine: @unchecked Sendable {
    public struct Config: Sendable {
        /// How long after system wake to allow external displays to finish link negotiation.
        public var wakeGraceDuration: TimeInterval
        /// Consecutive watchdog ticks with no eligible external display before forcing restore.
        public var watchdogMissingThreshold: Int

        public init(wakeGraceDuration: TimeInterval = 5.0, watchdogMissingThreshold: Int = 2) {
            self.wakeGraceDuration = wakeGraceDuration
            self.watchdogMissingThreshold = watchdogMissingThreshold
        }
    }

    private let backend: DisplayBackend
    private let stateStore: StateStore
    private let config: Config
    private let nowProvider: @Sendable () -> Date
    private let logger: @Sendable (String) -> Void
    private let lock = NSLock()

    private var state: PersistedState
    private var activeMethod: DisableMethod?
    private var wakeGraceUntil: Date?
    private var consecutiveMissingExternalTicks: Int = 0

    public init(
        backend: DisplayBackend,
        stateStore: StateStore = StateStore(),
        config: Config = Config(),
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        logger: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.backend = backend
        self.stateStore = stateStore
        self.config = config
        self.nowProvider = nowProvider
        self.logger = logger
        self.state = stateStore.load()
        self.activeMethod = self.state.lastMethod
    }

    public var isModeEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return state.modeEnabled
    }

    public var currentMethod: DisableMethod? {
        lock.lock()
        defer { lock.unlock() }
        return activeMethod
    }

    /// Turns lid-open disable mode ON and immediately attempts to disable built-in if safe.
    @discardableResult
    public func enableMode() -> DisableOutcome {
        lock.lock()
        state.modeEnabled = true
        state.updatedAt = nowProvider()
        persistLocked()
        lock.unlock()

        return applyIfSafe()
    }

    /// Turns lid-open disable mode OFF and restores the built-in display.
    @discardableResult
    public func disableModeAndRestore() -> RestoreOutcome {
        lock.lock()
        state.modeEnabled = false
        wakeGraceUntil = nil
        consecutiveMissingExternalTicks = 0
        state.updatedAt = nowProvider()
        persistLocked()
        lock.unlock()

        return restoreBuiltinDisplay()
    }

    /// Emergency restore: clears persisted mode and forces the built-in display back on.
    @discardableResult
    public func emergencyRestore() -> RestoreOutcome {
        logger("Emergency restore triggered")
        return disableModeAndRestore()
    }

    /// Safely toggles built-in display mode: restores if mode is on or panel is inactive,
    /// otherwise enables disable-mode only if an eligible external display is active.
    @discardableResult
    public func toggleMode() -> String {
        let snap = backend.snapshot()
        lock.lock()
        let shouldRestore = state.modeEnabled || activeMethod != nil || state.disabledBuiltinDisplayID != nil
            || snap.physicalBuiltinDisplays.contains(where: { !$0.isActive })
        lock.unlock()

        if shouldRestore {
            let outcome = disableModeAndRestore()
            return "restored (\(outcome))"
        }
        let outcome = enableMode()
        return "enabled (\(outcome))"
    }

    /// Reconciles display state after display reconfiguration or startup.
    @discardableResult
    public func reconcileOnTopologyChange() -> String {
        let snap = backend.snapshot()
        let diskState = stateStore.load()
        lock.lock()
        if !diskState.modeEnabled && diskState.updatedAt > state.updatedAt {
            state.modeEnabled = false
            state.updatedAt = diskState.updatedAt
        }
        let modeOn = state.modeEnabled
        let inWakeGrace = isInWakeGraceLocked()
        lock.unlock()

        if snap.eligibleExternalDisplays.isEmpty {
            if inWakeGrace {
                return "In wake grace period; waiting for external display"
            }
            lock.lock()
            let restoreNeeded = needsRestoreLocked(snapshot: snap)
            lock.unlock()
            if restoreNeeded {
                let res = restoreBuiltinDisplay()
                return "No eligible external display; restore -> \(res)"
            }
            return "No eligible external display; built-in remains active"
        }

        lock.lock()
        consecutiveMissingExternalTicks = 0
        lock.unlock()

        if modeOn {
            let outcome = applyIfSafe(snapshot: snap)
            return "External display active; apply -> \(outcome)"
        }
        return "Mode is off; built-in left active"
    }

    /// Marks the start of a wake grace window so external monitors have time to renegotiate link.
    public func handleWake() {
        lock.lock()
        let modeOn = state.modeEnabled
        if modeOn {
            wakeGraceUntil = nowProvider().addingTimeInterval(config.wakeGraceDuration)
            consecutiveMissingExternalTicks = 0
        }
        lock.unlock()

        if modeOn {
            logger("System wake detected; starting \(config.wakeGraceDuration)s external-display grace window")
            _ = reconcileOnTopologyChange()
        }
    }

    /// Periodic watchdog tick. Guarantees the user is never stranded without an active display.
    @discardableResult
    public func watchdogTick() -> RestoreOutcome? {
        let snap = backend.snapshot()
        let hasExternal = !snap.eligibleExternalDisplays.isEmpty

        if hasExternal {
            lock.lock()
            consecutiveMissingExternalTicks = 0
            wakeGraceUntil = nil
            let modeOn = state.modeEnabled
            let builtinStillActive = snap.builtinDisplay?.isActive ?? false
            lock.unlock()

            if modeOn && builtinStillActive && activeMethod != .backlightFallback {
                _ = applyIfSafe(snapshot: snap)
            }
            return nil
        }

        lock.lock()
        let inGrace = isInWakeGraceLocked()
        if !inGrace {
            consecutiveMissingExternalTicks += 1
        }
        let ticks = consecutiveMissingExternalTicks
        let shouldRestore = needsRestoreLocked(snapshot: snap)
        let noRealDisplayActive = snap.displays.allSatisfy { !$0.isActive || !$0.hasHardwareInfo }
        lock.unlock()

        if inGrace {
            return nil
        }

        if shouldRestore {
            if ticks >= config.watchdogMissingThreshold || noRealDisplayActive {
                logger("Watchdog detected no eligible external display; restoring built-in display")
                return restoreBuiltinDisplay()
            }
        }
        return nil
    }

    /// Applies tiered built-in disable ONLY when an eligible external display is confirmed active.
    public func applyIfSafe(snapshot providedSnapshot: DisplaySnapshot? = nil) -> DisableOutcome {
        let snap = providedSnapshot ?? backend.snapshot()
        guard !snap.eligibleExternalDisplays.isEmpty else {
            return .skippedNoEligibleExternal
        }
        guard let builtin = snap.builtinDisplay else {
            return .skippedNoBuiltinDisplay
        }
        if !builtin.isActive && !builtin.isOnline {
            lock.lock()
            let missingRecordedID = state.disabledBuiltinDisplayID == nil
            let method = activeMethod ?? .skyLightConfigureEnabled
            lock.unlock()
            if missingRecordedID {
                recordMethod(method, builtinID: builtin.id, savedBrightness: nil)
            }
            return .alreadyDisabled
        }

        // Tier 1: Private SkyLight/CoreGraphics display disconnect.
        switch backend.setDisplayEnabled(builtin.id, enabled: false) {
        case .success:
            let after = backend.snapshot()
            let externalStillActive = !after.eligibleExternalDisplays.isEmpty
            let builtinDisabled = after.builtinDisplay.map { !$0.isActive } ?? true
            if externalStillActive && builtinDisabled {
                recordMethod(.skyLightConfigureEnabled, builtinID: builtin.id, savedBrightness: nil)
                return .disabled(method: .skyLightConfigureEnabled, warning: nil)
            }
            if !externalStillActive {
                // Safety rollback: never leave the user without an active display.
                _ = backend.setDisplayEnabled(builtin.id, enabled: true)
                return .failed("External display became inactive during disconnect; rolled back built-in display")
            }
            logger("SkyLight disable returned success but built-in display remained active; trying next tier")
        case .failure(let err):
            logger("Tier 1 (SLSConfigureDisplayEnabled) failed: \(err)")
        }

        // Tier 2: WindowServer clamshell-closed request.
        switch backend.requestClamshellClosed(true) {
        case .success:
            let after = backend.snapshot()
            if !after.eligibleExternalDisplays.isEmpty && (after.builtinDisplay.map { !$0.isActive } ?? true) {
                recordMethod(.clamshellRequest, builtinID: builtin.id, savedBrightness: nil)
                return .disabled(method: .clamshellRequest, warning: nil)
            }
            _ = backend.requestClamshellClosed(false)
        case .failure(let err):
            logger("Tier 2 (clamshell request) failed: \(err)")
        }

        // Tier 3: Backlight-only fallback with explicit warning.
        let prevBrightness = backend.getBrightness(builtin.id)
        switch backend.setBrightness(builtin.id, brightness: 0.0) {
        case .success:
            recordMethod(.backlightFallback, builtinID: builtin.id, savedBrightness: prevBrightness)
            let warning = "Backlight set to 0 only because SkyLight display disconnect failed; GPU still drives the built-in panel and saves no GPU power."
            return .disabled(method: .backlightFallback, warning: warning)
        case .failure(let err):
            return .failed("All disable tiers failed (last error: \(err))")
        }
    }

    /// Re-enables the built-in display and restores backlight if fallback was used.
    @discardableResult
    public func restoreBuiltinDisplay() -> RestoreOutcome {
        let snap = backend.snapshot()

        lock.lock()
        let method = activeMethod
        let savedBrightness = state.savedBacklightBrightness
        let recordedBuiltinID = state.disabledBuiltinDisplayID
        lock.unlock()

        var targetIDs: [UInt32] = []
        if let recordedBuiltinID {
            targetIDs.append(recordedBuiltinID)
        }
        for d in snap.physicalBuiltinDisplays where !targetIDs.contains(d.id) {
            targetIDs.append(d.id)
        }
        if targetIDs.isEmpty, let fallbackBuiltin = snap.builtinDisplay {
            targetIDs.append(fallbackBuiltin.id)
        }
        guard !targetIDs.isEmpty else {
            return .noBuiltinFound
        }

        let allTargetsActive = targetIDs.allSatisfy { id in
            snap.displays.first(where: { $0.id == id })?.isActive ?? false
        }
        if allTargetsActive && method != .backlightFallback && recordedBuiltinID == nil {
            clearMethod()
            return .alreadyActive
        }

        if method == .clamshellRequest {
            _ = backend.requestClamshellClosed(false)
        }

        var lastError: DisplayBackendError?
        var anyEnabled = false
        for targetID in targetIDs {
            switch backend.setDisplayEnabled(targetID, enabled: true) {
            case .success:
                anyEnabled = true
            case .failure(let err):
                lastError = err
            }
            if let savedBrightness, savedBrightness > 0.01 {
                _ = backend.setBrightness(targetID, brightness: savedBrightness)
            } else if method == .backlightFallback {
                _ = backend.setBrightness(targetID, brightness: 0.5)
            }
        }

        if anyEnabled || method == .backlightFallback {
            clearMethod()
            return .restored
        }
        return .failed("\(lastError.map(String.init(describing:)) ?? "unknown error")")
    }

    // MARK: - Helpers

    private func needsRestoreLocked(snapshot: DisplaySnapshot) -> Bool {
        if activeMethod != nil { return true }
        if state.disabledBuiltinDisplayID != nil { return true }
        return snapshot.physicalBuiltinDisplays.contains(where: { !$0.isActive || !$0.isOnline })
    }

    private func isInWakeGraceLocked() -> Bool {
        guard let deadline = wakeGraceUntil else { return false }
        if nowProvider() < deadline {
            return true
        }
        wakeGraceUntil = nil
        return false
    }

    private func recordMethod(_ method: DisableMethod, builtinID: UInt32, savedBrightness: Float?) {
        lock.lock()
        activeMethod = method
        state.lastMethod = method
        state.disabledBuiltinDisplayID = builtinID
        if let savedBrightness {
            state.savedBacklightBrightness = savedBrightness
        }
        state.updatedAt = nowProvider()
        persistLocked()
        lock.unlock()
    }

    private func clearMethod() {
        lock.lock()
        activeMethod = nil
        state.lastMethod = nil
        state.disabledBuiltinDisplayID = nil
        state.savedBacklightBrightness = nil
        state.updatedAt = nowProvider()
        persistLocked()
        lock.unlock()
    }

    private func persistLocked() {
        try? stateStore.save(state)
    }
}
