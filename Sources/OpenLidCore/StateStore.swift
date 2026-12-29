import Foundation

/// Persisted user intent and recovery metadata stored in Application Support.
public struct PersistedState: Codable, Equatable, Sendable {
    public var modeEnabled: Bool
    public var lastMethod: DisableMethod?
    public var disabledBuiltinDisplayID: UInt32?
    public var savedBacklightBrightness: Float?
    public var updatedAt: Date

    public init(
        modeEnabled: Bool = false,
        lastMethod: DisableMethod? = nil,
        disabledBuiltinDisplayID: UInt32? = nil,
        savedBacklightBrightness: Float? = nil,
        updatedAt: Date = Date()
    ) {
        self.modeEnabled = modeEnabled
        self.lastMethod = lastMethod
        self.disabledBuiltinDisplayID = disabledBuiltinDisplayID
        self.savedBacklightBrightness = savedBacklightBrightness
        self.updatedAt = updatedAt
    }
}

public final class StateStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = StateStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public static func defaultSupportDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("OpenLidDisplay", isDirectory: true)
    }

    public static func defaultFileURL() -> URL {
        defaultSupportDirectory().appendingPathComponent("state.json", isDirectory: false)
    }

    public func load() -> PersistedState {
        guard let data = try? Data(contentsOf: fileURL),
              let state = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return PersistedState()
        }
        return state
    }

    public func save(_ state: PersistedState) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state)
        try data.write(to: fileURL, options: .atomic)
    }
}
