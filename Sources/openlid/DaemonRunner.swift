import AppKit
import Carbon
import CoreGraphics
import Foundation
import OpenLidCore

/// Foreground daemon loop managing display callbacks, sleep/wake persistence, watchdog, hotkey, and signal recovery.
final class DaemonRunner: @unchecked Sendable {
    private let backend: LiveDisplayBackend
    private let engine: DisplayPolicyEngine
    private var ipcServer: DaemonIPCServer?
    private var watchdogTimer: Timer?
    private var wakePollTimer: Timer?
    private var wakePollDeadline: Date?
    private var signalSources: [DispatchSourceSignal] = []
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isShuttingDown = false

    init(backend: LiveDisplayBackend, engine: DisplayPolicyEngine) {
        self.backend = backend
        self.engine = engine
    }

    @MainActor
    func run() -> Never {
        // Initialize NSApplication in accessory-free background mode so NSWorkspace and Carbon hotkeys pump cleanly.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        log("Starting openlid daemon (PID \(getpid()))")

        installSignalHandlers()
        registerDisplayCallback()
        registerWorkspaceNotifications()
        registerEmergencyHotkey()
        startIPCServer()
        startWatchdog()

        // Reconcile initial display topology on daemon startup / login.
        let initialNote = engine.reconcileOnTopologyChange()
        log("Initial reconciliation: \(initialNote)")

        app.run()
        fatalError("NSApplication.run exited unexpectedly")
    }

    // MARK: - Shutdown & Signal Safety

    private func installSignalHandlers() {
        let signals: [Int32] = [SIGINT, SIGTERM, SIGHUP, SIGQUIT]
        for sig in signals {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.gracefulShutdown(reason: "signal \(sig)")
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func gracefulShutdown(reason: String) {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        log("Shutting down (\(reason)); restoring built-in display...")

        watchdogTimer?.invalidate()
        wakePollTimer?.invalidate()
        ipcServer?.stop()
        unregisterDisplayCallback()
        unregisterEmergencyHotkey()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }

        // Restore built-in panel on exit/SIGTERM without clearing user's persisted launchd preference
        // unless explicitly requested via off/restore. Wait: restoring panel immediately guarantees safe exit.
        let result = engine.restoreBuiltinDisplay()
        log("Built-in display restore on shutdown: \(result)")
        exit(0)
    }

    // MARK: - Display Reconfiguration Callback

    private func registerDisplayCallback() {
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, userInfo)
    }

    private func unregisterDisplayCallback() {
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, userInfo)
    }

    fileprivate func handleDisplayReconfiguration(displayID: CGDirectDisplayID, flags: CGDisplayChangeSummaryFlags) {
        // Ignore begin-configuration notifications; act once configuration completes.
        if flags.contains(.beginConfigurationFlag) { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShuttingDown else { return }
            let note = self.engine.reconcileOnTopologyChange()
            self.log("Reconfiguration (display \(displayID), flags 0x\(String(flags.rawValue, radix: 16))): \(note)")
        }
    }

    // MARK: - Sleep / Wake / Login Persistence

    private func registerWorkspaceNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        let wakeNames: [NSNotification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNames {
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] notif in
                self?.onWakeNotification(name: notif.name.rawValue)
            }
            workspaceObservers.append(obs)
        }
    }

    private func onWakeNotification(name: String) {
        guard !isShuttingDown else { return }
        log("Workspace event: \(name)")
        engine.handleWake()

        // External displays often need 1-5s after wake to complete DisplayPort/HDMI link training.
        wakePollDeadline = Date().addingTimeInterval(6.0)
        wakePollTimer?.invalidate()
        wakePollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            let note = self.engine.reconcileOnTopologyChange()
            let snap = self.backend.snapshot()
            if !snap.eligibleExternalDisplays.isEmpty || (self.wakePollDeadline.map { Date() >= $0 } ?? true) {
                self.log("Post-wake reconciliation: \(note)")
                timer.invalidate()
                self.wakePollTimer = nil
            }
        }
    }

    // MARK: - Watchdog

    private func startWatchdog() {
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, !self.isShuttingDown else { return }
            if let outcome = self.engine.watchdogTick() {
                self.log("Watchdog restored built-in display: \(outcome)")
            }
        }
    }

    // MARK: - Global Emergency Hotkey (Ctrl + Option + Cmd + R)

    private func registerEmergencyHotkey() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let installErr = InstallEventHandler(
            GetApplicationEventTarget(),
            hotKeyEventHandler,
            1,
            &eventType,
            userInfo,
            &eventHandlerRef
        )
        if installErr != noErr {
            log("Warning: failed to install Carbon hotkey handler (OSStatus \(installErr))")
            return
        }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4F4C4452), id: 1) // 'OLDR'
        let modifiers = UInt32(controlKey | optionKey | cmdKey)
        let keyCode = UInt32(kVK_ANSI_R)
        let regErr = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        if regErr != noErr {
            log("Warning: failed to register global hotkey Ctrl+Opt+Cmd+R (OSStatus \(regErr))")
        } else {
            log("Global toggle/restore hotkey registered: Ctrl+Option+Cmd+R")
        }
    }

    private func unregisterEmergencyHotkey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }

    fileprivate func onHotKeyPressed() {
        log("Global hotkey (Ctrl+Option+Cmd+R) pressed")
        let outcome = engine.toggleMode()
        log("Hotkey toggle outcome: \(outcome)")
    }

    // MARK: - IPC Server

    private func startIPCServer() {
        let server = DaemonIPCServer { [weak self] cmd in
            guard let self else { return "ERROR: daemon shutting down" }
            return self.handleIPCCommand(cmd)
        }
        do {
            try server.start()
            self.ipcServer = server
            log("IPC listening at \(DaemonIPC.socketURL.path)")
        } catch {
            log("Warning: failed to start IPC socket: \(error)")
        }
    }

    private func handleIPCCommand(_ cmd: String) -> String {
        switch cmd {
        case "on":
            let outcome = engine.enableMode()
            return formatDisableOutcome(outcome)
        case "off":
            let outcome = engine.disableModeAndRestore()
            return "OK: mode=off restore=\(outcome)"
        case "toggle":
            let outcome = engine.toggleMode()
            return "OK: \(outcome)"
        case "restore":
            let outcome = engine.emergencyRestore()
            return "OK: emergency_restore=\(outcome)"
        case "status":
            return StatusFormatter.format(backend: backend, engine: engine, daemonRunning: true)
        case "ping":
            return "pong"
        default:
            return "ERROR: unknown command '\(cmd)'"
        }
    }

    private func formatDisableOutcome(_ outcome: DisableOutcome) -> String {
        switch outcome {
        case .disabled(let method, let warning):
            if let warning {
                return "OK: disabled via \(method.rawValue) | WARNING: \(warning)"
            }
            return "OK: disabled via \(method.rawValue)"
        case .alreadyDisabled:
            return "OK: built-in display is already disabled"
        case .skippedNoEligibleExternal:
            return "WAIT: mode=on, but no eligible external display is active; built-in kept active for safety"
        case .skippedNoBuiltinDisplay:
            return "ERROR: no built-in display detected"
        case .failed(let reason):
            return "ERROR: \(reason)"
        }
    }

    private func log(_ message: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        fputs("[\(ts)] \(message)\n", stderr)
    }
}

private func displayReconfigCallback(
    display: CGDirectDisplayID,
    flags: CGDisplayChangeSummaryFlags,
    userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    let runner = Unmanaged<DaemonRunner>.fromOpaque(userInfo).takeUnretainedValue()
    runner.handleDisplayReconfiguration(displayID: display, flags: flags)
}

private func hotKeyEventHandler(
    nextHandler: EventHandlerCallRef?,
    event: EventRef?,
    userInfo: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let userInfo else { return OSStatus(eventNotHandledErr) }
    let runner = Unmanaged<DaemonRunner>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async {
        runner.onHotKeyPressed()
    }
    return noErr
}
