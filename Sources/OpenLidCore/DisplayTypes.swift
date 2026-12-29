import Foundation

/// Snapshot metadata for a single macOS display reported by CoreGraphics / SkyLight.
public struct DisplayDescriptor: Equatable, Sendable, Codable {
    public let id: UInt32
    public let name: String
    public let isBuiltin: Bool
    public let isOnline: Bool
    public let isActive: Bool
    public let isAsleep: Bool
    public let isVirtual: Bool
    public let isAirPlay: Bool
    public let isDFR: Bool
    public let hasHardwareInfo: Bool
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let boundsWidth: Double
    public let boundsHeight: Double

    public init(
        id: UInt32,
        name: String,
        isBuiltin: Bool,
        isOnline: Bool,
        isActive: Bool,
        isAsleep: Bool,
        isVirtual: Bool = false,
        isAirPlay: Bool = false,
        isDFR: Bool = false,
        hasHardwareInfo: Bool = true,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        boundsWidth: Double = 0,
        boundsHeight: Double = 0
    ) {
        self.id = id
        self.name = name
        self.isBuiltin = isBuiltin
        self.isOnline = isOnline
        self.isActive = isActive
        self.isAsleep = isAsleep
        self.isVirtual = isVirtual
        self.isAirPlay = isAirPlay
        self.isDFR = isDFR
        self.hasHardwareInfo = hasHardwareInfo
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.boundsWidth = boundsWidth
        self.boundsHeight = boundsHeight
    }

    /// True if this is a real physical built-in panel (excluding headless/dummy fallback IDs).
    public var isPhysicalBuiltin: Bool {
        isBuiltin && hasHardwareInfo && !isVirtual && !isDFR && pixelWidth > 1 && pixelHeight > 1
    }

    /// True if this display is an active, usable external monitor safe to keep as the sole screen.
    public var isEligibleExternal: Bool {
        guard !isBuiltin, hasHardwareInfo, !isVirtual, !isDFR else { return false }
        guard isOnline, isActive, !isAsleep else { return false }
        let hasValidDimensions = (boundsWidth > 1.0 && boundsHeight > 1.0) || (pixelWidth > 1 && pixelHeight > 1)
        return hasValidDimensions
    }
}

/// Strategy used to turn off or disconnect the built-in display.
public enum DisableMethod: String, Codable, Sendable, CaseIterable {
    case skyLightConfigureEnabled = "skylight_configure_enabled"
    case clamshellRequest = "clamshell_request"
    case backlightFallback = "backlight_fallback"

    public var humanDescription: String {
        switch self {
        case .skyLightConfigureEnabled:
            return "SkyLight/CoreGraphics display disconnect (GPU output off)"
        case .clamshellRequest:
            return "WindowServer clamshell-closed request (GPU output off)"
        case .backlightFallback:
            return "Backlight-only fallback (brightness 0; GPU still drives panel)"
        }
    }
}

/// Outcome of attempting to disable the built-in display.
public enum DisableOutcome: Equatable, Sendable {
    case disabled(method: DisableMethod, warning: String?)
    case alreadyDisabled
    case skippedNoEligibleExternal
    case skippedNoBuiltinDisplay
    case failed(String)
}

/// Outcome of attempting to re-enable the built-in display.
public enum RestoreOutcome: Equatable, Sendable {
    case restored
    case alreadyActive
    case noBuiltinFound
    case failed(String)
}

/// Summary of the current display topology.
public struct DisplaySnapshot: Equatable, Sendable {
    public let displays: [DisplayDescriptor]

    public init(displays: [DisplayDescriptor]) {
        self.displays = displays
    }

    public var builtinDisplay: DisplayDescriptor? {
        displays.first(where: { $0.isPhysicalBuiltin })
            ?? displays.first(where: { $0.isBuiltin && !$0.isVirtual })
            ?? displays.first(where: { $0.isBuiltin })
    }

    public var physicalBuiltinDisplays: [DisplayDescriptor] {
        let physical = displays.filter { $0.isPhysicalBuiltin }
        if !physical.isEmpty { return physical }
        return displays.filter { $0.isBuiltin && !$0.isVirtual }
    }

    public var eligibleExternalDisplays: [DisplayDescriptor] {
        displays.filter { $0.isEligibleExternal }
    }
}

/// Report of private framework symbols available on the running macOS version.
public struct APICapabilities: Equatable, Sendable, Codable {
    public let hasSLSConfigureDisplayEnabled: Bool
    public let hasSLSBeginCompleteDisplayConfig: Bool
    public let hasSLSGetDisplayList: Bool
    public let hasClamshellRequestAPI: Bool
    public let hasBacklightAPI: Bool

    public init(
        hasSLSConfigureDisplayEnabled: Bool,
        hasSLSBeginCompleteDisplayConfig: Bool,
        hasSLSGetDisplayList: Bool,
        hasClamshellRequestAPI: Bool,
        hasBacklightAPI: Bool
    ) {
        self.hasSLSConfigureDisplayEnabled = hasSLSConfigureDisplayEnabled
        self.hasSLSBeginCompleteDisplayConfig = hasSLSBeginCompleteDisplayConfig
        self.hasSLSGetDisplayList = hasSLSGetDisplayList
        self.hasClamshellRequestAPI = hasClamshellRequestAPI
        self.hasBacklightAPI = hasBacklightAPI
    }
}

/// Hardware/OS boundary abstracted for unit testing.
public protocol DisplayBackend: Sendable {
    func capabilities() -> APICapabilities
    func snapshot() -> DisplaySnapshot
    func setDisplayEnabled(_ displayID: UInt32, enabled: Bool) -> Result<Void, DisplayBackendError>
    func requestClamshellClosed(_ closed: Bool) -> Result<Void, DisplayBackendError>
    func getBrightness(_ displayID: UInt32) -> Float?
    func setBrightness(_ displayID: UInt32, brightness: Float) -> Result<Void, DisplayBackendError>
}

public enum DisplayBackendError: Error, Equatable, Sendable, CustomStringConvertible {
    case apiUnavailable(String)
    case cgError(Int32, String)
    case verificationFailed(String)

    public var description: String {
        switch self {
        case .apiUnavailable(let detail):
            return "API unavailable: \(detail)"
        case .cgError(let code, let context):
            return "\(context) failed with CGError \(code)"
        case .verificationFailed(let detail):
            return "Verification failed: \(detail)"
        }
    }
}
