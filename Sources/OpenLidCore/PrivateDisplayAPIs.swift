import Foundation
import CoreGraphics

/// Dynamically resolved private SkyLight, CoreGraphics, CoreDisplay, and DisplayServices bindings.
public final class LiveDisplayBackend: DisplayBackend, @unchecked Sendable {
    private typealias GetDisplayListFn = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> Int32
    private typealias CopyInfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private typealias BeginCfgFn = @convention(c) (UnsafeMutablePointer<CGDisplayConfigRef?>) -> CGError
    private typealias CompleteCfgFn = @convention(c) (CGDisplayConfigRef?, CGConfigureOption) -> CGError
    private typealias CancelCfgFn = @convention(c) (CGDisplayConfigRef?) -> CGError
    private typealias ConfigEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetUserBrightnessFn = @convention(c) (CGDirectDisplayID, Double) -> Void
    private typealias GetUserBrightnessFn = @convention(c) (CGDirectDisplayID) -> Double
    private typealias EnableALSCompensationFn = @convention(c) (CGDirectDisplayID, Bool) -> Int32
    private typealias MainConnFn = @convention(c) () -> UInt32
    private typealias RegisterGUIClientFn = @convention(c) (
        AnyObject, Selector, CFString, UInt32,
        AutoreleasingUnsafeMutablePointer<NSError?>?, DispatchQueue?, UInt64, Any?
    ) -> AnyObject?

    private let skyLightHandle: UnsafeMutableRawPointer?
    private let coreGraphicsHandle: UnsafeMutableRawPointer?
    private let displayServicesHandle: UnsafeMutableRawPointer?
    private let coreDisplayHandle: UnsafeMutableRawPointer?

    private let slsGetDisplayList: GetDisplayListFn?
    private let slsCopyDisplayInfo: CopyInfoFn?
    private let slsBeginConfig: BeginCfgFn?
    private let slsCompleteConfig: CompleteCfgFn?
    private let slsCancelConfig: CancelCfgFn?
    private let slsConfigureDisplayEnabled: ConfigEnabledFn?
    private let slsMainConnectionID: MainConnFn?

    private let dsSetBrightness: SetBrightnessFn?
    private let dsGetBrightness: GetBrightnessFn?
    private let dsEnableALS: EnableALSCompensationFn?
    private let slsSetBrightness: SetBrightnessFn?
    private let slsGetBrightness: GetBrightnessFn?
    private let cdSetUserBrightness: SetUserBrightnessFn?
    private let cdGetUserBrightness: GetUserBrightnessFn?

    private let lock = NSLock()
    private var cachedBuiltinID: UInt32?

    public init() {
        let sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY)
        let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
        let cd = dlopen("/System/Library/PrivateFrameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY)

        self.skyLightHandle = sl
        self.coreGraphicsHandle = cg
        self.displayServicesHandle = ds
        self.coreDisplayHandle = cd

        func resolve<T>(_ primary: UnsafeMutableRawPointer?, _ name: String, fallback: UnsafeMutableRawPointer? = nil, fallbackName: String? = nil) -> T? {
            if let primary, let sym = dlsym(primary, name) {
                return unsafeBitCast(sym, to: T.self)
            }
            if let fallback, let sym = dlsym(fallback, fallbackName ?? name) {
                return unsafeBitCast(sym, to: T.self)
            }
            return nil
        }

        self.slsGetDisplayList = resolve(sl, "SLSGetDisplayList")
        self.slsCopyDisplayInfo = resolve(sl, "SLSCopyDisplayInfoDictionary")
        self.slsBeginConfig = resolve(sl, "SLSBeginDisplayConfiguration", fallback: cg, fallbackName: "CGSBeginDisplayConfiguration")
        self.slsCompleteConfig = resolve(sl, "SLSCompleteDisplayConfiguration", fallback: cg, fallbackName: "CGSCompleteDisplayConfiguration")
        self.slsCancelConfig = resolve(sl, "SLSCancelDisplayConfiguration", fallback: cg, fallbackName: "CGSCancelDisplayConfiguration")
        self.slsConfigureDisplayEnabled = resolve(sl, "SLSConfigureDisplayEnabled", fallback: cg, fallbackName: "CGSConfigureDisplayEnabled")
        self.slsMainConnectionID = resolve(sl, "SLSMainConnectionID", fallback: cg, fallbackName: "CGSMainConnectionID")

        self.dsSetBrightness = resolve(ds, "DisplayServicesSetBrightness")
        self.dsGetBrightness = resolve(ds, "DisplayServicesGetBrightness")
        self.dsEnableALS = resolve(ds, "DisplayServicesEnableAmbientLightCompensation")
        self.slsSetBrightness = resolve(sl, "SLSSetDisplayBrightness")
        self.slsGetBrightness = resolve(sl, "SLSGetDisplayBrightness")
        self.cdSetUserBrightness = resolve(cd, "CoreDisplay_Display_SetUserBrightness")
        self.cdGetUserBrightness = resolve(cd, "CoreDisplay_Display_GetUserBrightness")
    }

    public func capabilities() -> APICapabilities {
        let hasBeginComplete = slsBeginConfig != nil && slsCompleteConfig != nil && slsCancelConfig != nil
        let hasBacklight = dsSetBrightness != nil || slsSetBrightness != nil || cdSetUserBrightness != nil
        return APICapabilities(
            hasSLSConfigureDisplayEnabled: slsConfigureDisplayEnabled != nil,
            hasSLSBeginCompleteDisplayConfig: hasBeginComplete,
            hasSLSGetDisplayList: slsGetDisplayList != nil,
            hasClamshellRequestAPI: canUseClamshellControlClient(),
            hasBacklightAPI: hasBacklight
        )
    }

    public func snapshot() -> DisplaySnapshot {
        var ids = queryAllDisplayIDs()

        // Ensure a previously observed built-in display ID is still checked even if a future OS omits offline displays.
        lock.lock()
        let rememberedBuiltin = cachedBuiltinID
        lock.unlock()
        if let rememberedBuiltin, !ids.contains(rememberedBuiltin), CGDisplayIsBuiltin(rememberedBuiltin) != 0 {
            ids.append(rememberedBuiltin)
        }

        let descriptors = ids.map { describeDisplay($0) }
        if let builtin = descriptors.first(where: { $0.isBuiltin }) {
            lock.lock()
            cachedBuiltinID = builtin.id
            lock.unlock()
        }

        return DisplaySnapshot(displays: descriptors)
    }

    public func setDisplayEnabled(_ displayID: UInt32, enabled: Bool) -> Result<Void, DisplayBackendError> {
        guard let beginCfg = slsBeginConfig,
              let completeCfg = slsCompleteConfig,
              let cancelCfg = slsCancelConfig,
              let configEnabled = slsConfigureDisplayEnabled else {
            return .failure(.apiUnavailable("SLSConfigureDisplayEnabled / CGSConfigureDisplayEnabled"))
        }

        var config: CGDisplayConfigRef?
        let beginErr = beginCfg(&config)
        guard beginErr == .success, let cfg = config else {
            return .failure(.cgError(beginErr.rawValue, "SLSBeginDisplayConfiguration"))
        }

        let setErr = configEnabled(cfg, displayID, enabled)
        guard setErr == .success else {
            _ = cancelCfg(cfg)
            return .failure(.cgError(setErr.rawValue, "SLSConfigureDisplayEnabled(\(displayID), \(enabled))"))
        }

        // Use session scope so a reboot or logout never persists a disabled built-in panel.
        let completeErr = completeCfg(cfg, .forSession)
        guard completeErr == .success else {
            return .failure(.cgError(completeErr.rawValue, "SLSCompleteDisplayConfiguration(.forSession)"))
        }

        return .success(())
    }

    public func requestClamshellClosed(_ closed: Bool) -> Result<Void, DisplayBackendError> {
        guard canUseClamshellControlClient() else {
            return .failure(.apiUnavailable("SLSDisplayControlClient lacks authorization/entitlement in unprivileged process"))
        }
        // Currently unreachable without private Apple entitlement (error 1001).
        return .failure(.apiUnavailable("SLSDisplayControlClient clamshell dispatch is not permitted without Apple entitlement"))
    }

    public func getBrightness(_ displayID: UInt32) -> Float? {
        if let dsGet = dsGetBrightness {
            var value: Float = 0
            if dsGet(displayID, &value) == 0 {
                return value
            }
        }
        if let slsGet = slsGetBrightness {
            var value: Float = 0
            if slsGet(displayID, &value) == 0 {
                return value
            }
        }
        if let cdGet = cdGetUserBrightness {
            let value = cdGet(displayID)
            if value >= 0 {
                return Float(value)
            }
        }
        return nil
    }

    public func setBrightness(_ displayID: UInt32, brightness: Float) -> Result<Void, DisplayBackendError> {
        let clamped = max(0.0, min(1.0, brightness))
        if clamped == 0.0, let dsALS = dsEnableALS {
            _ = dsALS(displayID, false)
        }

        if let dsSet = dsSetBrightness {
            let err = dsSet(displayID, clamped)
            if err == 0 {
                return .success(())
            }
        }
        if let slsSet = slsSetBrightness {
            let err = slsSet(displayID, clamped)
            if err == 0 {
                return .success(())
            }
        }
        if let cdSet = cdSetUserBrightness {
            cdSet(displayID, Double(clamped))
            return .success(())
        }
        return .failure(.apiUnavailable("DisplayServicesSetBrightness / SLSSetDisplayBrightness / CoreDisplay_Display_SetUserBrightness"))
    }

    // MARK: - Private helpers

    private func queryAllDisplayIDs() -> [UInt32] {
        if let slsGetDisplayList {
            var count: UInt32 = 0
            if slsGetDisplayList(0, nil, &count) == 0, count > 0 {
                var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
                if slsGetDisplayList(count, &ids, &count) == 0 {
                    return Array(ids.prefix(Int(count)))
                }
            }
        }

        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    private func describeDisplay(_ id: UInt32) -> DisplayDescriptor {
        let isBuiltin = CGDisplayIsBuiltin(id) != 0
        let isOnline = CGDisplayIsOnline(id) != 0
        let isActive = CGDisplayIsActive(id) != 0
        let isAsleep = CGDisplayIsAsleep(id) != 0
        let bounds = CGDisplayBounds(id)

        var name = isBuiltin ? "Built-in Display" : "External Display \(id)"
        var isVirtual = false
        var isAirPlay = false
        var isDFR = false
        var hasHardwareInfo = false
        var pixelWidth = Int(CGDisplayPixelsWide(id))
        var pixelHeight = Int(CGDisplayPixelsHigh(id))

        if let slsCopyDisplayInfo,
           let rawDict = slsCopyDisplayInfo(id)?.takeRetainedValue() as? [String: Any] {
            if let names = rawDict["DisplayProductName"] as? [String: String] {
                if let en = names["en_US"], !en.isEmpty {
                    name = en
                } else if let first = names.values.first(where: { !$0.isEmpty }) {
                    name = first
                }
            }
            isVirtual = (rawDict["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue ?? false
            isAirPlay = (rawDict["kCGDisplayIsAirPlay"] as? NSNumber)?.boolValue ?? false
            isDFR = (rawDict["kCGDisplayIsDFR"] as? NSNumber)?.boolValue ?? false
            if let pw = (rawDict["kCGDisplayPixelWidth"] as? NSNumber)?.intValue {
                pixelWidth = pw
            }
            if let ph = (rawDict["kCGDisplayPixelHeight"] as? NSNumber)?.intValue {
                pixelHeight = ph
            }
            let hasLocation = (rawDict["IODisplayLocation"] as? String).map { !$0.isEmpty } ?? false
            hasHardwareInfo = hasLocation || (pixelWidth > 1 && pixelHeight > 1)
        }

        return DisplayDescriptor(
            id: id,
            name: name,
            isBuiltin: isBuiltin,
            isOnline: isOnline,
            isActive: isActive,
            isAsleep: isAsleep,
            isVirtual: isVirtual,
            isAirPlay: isAirPlay,
            isDFR: isDFR,
            hasHardwareInfo: hasHardwareInfo,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            boundsWidth: Double(bounds.width),
            boundsHeight: Double(bounds.height)
        )
    }

    private func canUseClamshellControlClient() -> Bool {
        guard let slsMainConnectionID,
              let cls = NSClassFromString("SLSDisplayControlClient") as? NSObject.Type,
              let keyPtr = skyLightHandle.flatMap({ dlsym($0, "kSLSDisplayControlRequestClamshellState") }) else {
            return false
        }
        _ = keyPtr
        let client = cls.init()
        let sel = NSSelectorFromString("registerGUIClient:connectionPort:error:notifyQueue:notificationType:notificationBlock:")
        guard client.responds(to: sel) else { return false }

        let imp = client.method(for: sel)
        let fn = unsafeBitCast(imp, to: RegisterGUIClientFn.self)
        var err: NSError?
        let ret = fn(client, sel, "openlid-probe" as CFString, slsMainConnectionID(), &err, DispatchQueue.main, 0, nil)
        let termSel = NSSelectorFromString("terminateConnection")
        if client.responds(to: termSel) {
            _ = client.perform(termSel)
        }
        return ret != nil && err == nil
    }
}
