import Foundation
import Testing
@testable import OpenLidCore

private final class MockDisplayBackend: DisplayBackend, @unchecked Sendable {
    var caps = APICapabilities(
        hasSLSConfigureDisplayEnabled: true,
        hasSLSBeginCompleteDisplayConfig: true,
        hasSLSGetDisplayList: true,
        hasClamshellRequestAPI: false,
        hasBacklightAPI: true
    )
    var displays: [DisplayDescriptor] = []
    var setDisplayEnabledHandler: ((UInt32, Bool) -> Result<Void, DisplayBackendError>)?
    var clamshellHandler: ((Bool) -> Result<Void, DisplayBackendError>)?
    var brightnessValues: [UInt32: Float] = [1: 0.75]
    var setBrightnessResult: Result<Void, DisplayBackendError> = .success(())

    private(set) var setDisplayEnabledCalls: [(UInt32, Bool)] = []
    private(set) var clamshellCalls: [Bool] = []
    private(set) var setBrightnessCalls: [(UInt32, Float)] = []

    func capabilities() -> APICapabilities { caps }

    func snapshot() -> DisplaySnapshot {
        DisplaySnapshot(displays: displays)
    }

    func setDisplayEnabled(_ displayID: UInt32, enabled: Bool) -> Result<Void, DisplayBackendError> {
        setDisplayEnabledCalls.append((displayID, enabled))
        if let handler = setDisplayEnabledHandler {
            return handler(displayID, enabled)
        }
        if let idx = displays.firstIndex(where: { $0.id == displayID }) {
            let d = displays[idx]
            displays[idx] = DisplayDescriptor(
                id: d.id,
                name: d.name,
                isBuiltin: d.isBuiltin,
                isOnline: enabled,
                isActive: enabled,
                isAsleep: d.isAsleep,
                isVirtual: d.isVirtual,
                isAirPlay: d.isAirPlay,
                isDFR: d.isDFR,
                pixelWidth: d.pixelWidth,
                pixelHeight: d.pixelHeight,
                boundsWidth: d.boundsWidth,
                boundsHeight: d.boundsHeight
            )
        }
        return .success(())
    }

    func requestClamshellClosed(_ closed: Bool) -> Result<Void, DisplayBackendError> {
        clamshellCalls.append(closed)
        if let handler = clamshellHandler {
            return handler(closed)
        }
        return .failure(.apiUnavailable("clamshell blocked"))
    }

    func getBrightness(_ displayID: UInt32) -> Float? {
        brightnessValues[displayID]
    }

    func setBrightness(_ displayID: UInt32, brightness: Float) -> Result<Void, DisplayBackendError> {
        setBrightnessCalls.append((displayID, brightness))
        if case .success = setBrightnessResult {
            brightnessValues[displayID] = brightness
        }
        return setBrightnessResult
    }
}

@Suite("DisplayPolicyEngine safety and fallback tests")
struct DisplayPolicyEngineTests {
    private func makeTempStore() -> StateStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openlid-test-\(UUID().uuidString)")
            .appendingPathComponent("state.json")
        return StateStore(fileURL: url)
    }

    private func builtinDisplay(active: Bool = true) -> DisplayDescriptor {
        DisplayDescriptor(
            id: 1,
            name: "Color LCD",
            isBuiltin: true,
            isOnline: active,
            isActive: active,
            isAsleep: false,
            pixelWidth: 3024,
            pixelHeight: 1964,
            boundsWidth: 1512,
            boundsHeight: 982
        )
    }

    private func externalDisplay(id: UInt32 = 2, active: Bool = true, virtual: Bool = false) -> DisplayDescriptor {
        DisplayDescriptor(
            id: id,
            name: "PL2293H",
            isBuiltin: false,
            isOnline: active,
            isActive: active,
            isAsleep: false,
            isVirtual: virtual,
            pixelWidth: 1920,
            pixelHeight: 1080,
            boundsWidth: 1536,
            boundsHeight: 864
        )
    }

    @Test("Never disables built-in without an eligible external display")
    func neverDisablesBuiltinWithoutEligibleExternal() {
        let backend = MockDisplayBackend()
        backend.displays = [
            builtinDisplay(active: true),
            externalDisplay(id: 3, active: false),
            externalDisplay(id: 4, active: true, virtual: true),
        ]
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        let outcome = engine.enableMode()
        #expect(outcome == .skippedNoEligibleExternal)
        #expect(backend.setDisplayEnabledCalls.isEmpty)
        #expect(backend.displays[0].isActive)
    }

    @Test("Disables built-in via SkyLight when an eligible external display is active")
    func disablesBuiltinViaSkyLight() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        let outcome = engine.enableMode()
        #expect(outcome == .disabled(method: .skyLightConfigureEnabled, warning: nil))
        #expect(engine.currentMethod == .skyLightConfigureEnabled)
        #expect(!backend.displays[0].isActive)
        #expect(backend.displays[1].isActive)
    }

    @Test("Rolls back built-in immediately if external display drops during disconnect")
    func rollsBackIfExternalDropsDuringDisable() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        backend.setDisplayEnabledHandler = { id, enabled in
            if id == 1 && !enabled {
                backend.displays[0] = self.builtinDisplay(active: false)
                backend.displays[1] = self.externalDisplay(active: false)
                return .success(())
            }
            if id == 1 && enabled {
                backend.displays[0] = self.builtinDisplay(active: true)
                return .success(())
            }
            return .success(())
        }
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        let outcome = engine.enableMode()
        if case .failed = outcome {
            #expect(backend.displays[0].isActive)
        } else {
            Issue.record("Expected rollback failure, got \(outcome)")
        }
    }

    @Test("Falls back to backlight 0 with explicit warning when SkyLight and clamshell fail")
    func fallsBackToBacklightWithWarning() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        backend.setDisplayEnabledHandler = { _, enabled in
            enabled ? .success(()) : .failure(.cgError(1004, "SLSConfigureDisplayEnabled"))
        }
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        let outcome = engine.enableMode()
        if case .disabled(let method, let warning) = outcome {
            #expect(method == .backlightFallback)
            #expect(warning != nil)
            #expect(backend.brightnessValues[1] == 0.0)
        } else {
            Issue.record("Expected backlight fallback, got \(outcome)")
        }

        let restore = engine.disableModeAndRestore()
        #expect(restore == .restored)
        #expect(backend.brightnessValues[1] == 0.75)
    }

    @Test("Automatically restores built-in when last external monitor unplugs")
    func restoresWhenLastExternalUnplugs() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        #expect(engine.enableMode() == .disabled(method: .skyLightConfigureEnabled, warning: nil))
        #expect(!backend.displays[0].isActive)

        backend.displays = [builtinDisplay(active: false)]
        _ = engine.reconcileOnTopologyChange()
        #expect(backend.displays[0].isActive)
    }

    @Test("Wake grace period waits for external link negotiation before watchdog restore")
    func wakeGracePeriodThenWatchdogRestore() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]

        final class Clock: @unchecked Sendable {
            var now = Date(timeIntervalSince1970: 1_000)
        }
        let clock = Clock()

        let engine = DisplayPolicyEngine(
            backend: backend,
            stateStore: makeTempStore(),
            config: .init(wakeGraceDuration: 5.0, watchdogMissingThreshold: 2),
            nowProvider: { clock.now }
        )

        #expect(engine.enableMode() == .disabled(method: .skyLightConfigureEnabled, warning: nil))

        backend.displays = [builtinDisplay(active: false)]
        engine.handleWake()

        // Within grace window: watchdog does not restore yet.
        clock.now = clock.now.addingTimeInterval(2.0)
        #expect(engine.watchdogTick() == nil)
        #expect(engine.watchdogTick() == nil)

        // After grace window expires with zero active displays: watchdog restores immediately.
        clock.now = clock.now.addingTimeInterval(4.0)
        #expect(engine.watchdogTick() == .restored)
        #expect(backend.displays[0].isActive)
    }

    @Test("Watchdog waits threshold ticks when only an ineligible virtual display is active")
    func watchdogWaitsThresholdWhenVirtualDisplayActive() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        let engine = DisplayPolicyEngine(
            backend: backend,
            stateStore: makeTempStore(),
            config: .init(wakeGraceDuration: 5.0, watchdogMissingThreshold: 2)
        )

        #expect(engine.enableMode() == .disabled(method: .skyLightConfigureEnabled, warning: nil))
        backend.displays = [builtinDisplay(active: false), externalDisplay(id: 9, active: true, virtual: true)]

        #expect(engine.watchdogTick() == nil) // tick 1 < threshold 2
        #expect(engine.watchdogTick() == .restored) // tick 2 == threshold 2
        #expect(backend.displays[0].isActive)
    }

    @Test("Restores physical built-in panel on unplug even when macOS spawns a dummy active builtin ID first")
    func restoresPhysicalBuiltinWhenHeadlessDummyBuiltinSpawns() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        #expect(engine.enableMode() == .disabled(method: .skyLightConfigureEnabled, warning: nil))
        #expect(!backend.displays[0].isActive)

        // Simulate HDMI unplug where WindowServer puts a dummy active builtin ID (11) with no hardware info first,
        // or even omits ID 1 from the active list while ID 1 remains disabled.
        let dummyHeadless = DisplayDescriptor(
            id: 11,
            name: "Built-in Display",
            isBuiltin: true,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            hasHardwareInfo: false,
            pixelWidth: 0,
            pixelHeight: 0
        )
        backend.displays = [dummyHeadless, builtinDisplay(active: false)]
        _ = engine.reconcileOnTopologyChange()
        #expect(backend.displays[1].isActive)
        #expect(backend.setDisplayEnabledCalls.contains(where: { $0.0 == 1 && $0.1 == true }))
    }

    @Test("Toggle switches built-in off and back on safely when external display is active")
    func toggleSwitchesBuiltInOffAndOnSafely() {
        let backend = MockDisplayBackend()
        backend.displays = [builtinDisplay(active: true), externalDisplay(active: true)]
        let engine = DisplayPolicyEngine(backend: backend, stateStore: makeTempStore())

        // First toggle disables built-in.
        _ = engine.toggleMode()
        #expect(engine.isModeEnabled)
        #expect(!backend.displays[0].isActive)

        // Second toggle restores built-in.
        _ = engine.toggleMode()
        #expect(!engine.isModeEnabled)
        #expect(backend.displays[0].isActive)

        // With no external monitor, toggle never disables built-in.
        backend.displays = [builtinDisplay(active: true)]
        _ = engine.toggleMode()
        #expect(backend.displays[0].isActive)
    }
}
