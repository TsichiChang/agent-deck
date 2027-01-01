import Foundation

public struct DeckCommand: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var title: String
    public var prompt: String

    public init(id: UUID = UUID(), title: String, prompt: String) {
        self.id = id
        self.title = title
        self.prompt = prompt
    }

    public static let defaults = [
        DeckCommand(title: "代码审查", prompt: "Review the current changes. Report correctness issues and suggested fixes; do not modify files."),
        DeckCommand(title: "运行测试", prompt: "Run the project's relevant existing tests and report the results."),
        DeckCommand(title: "解释代码", prompt: "Explain the current implementation and any important trade-offs."),
        DeckCommand(title: "总结进度", prompt: "Summarize the current progress, blockers, and next steps."),
        DeckCommand(title: "检查差异", prompt: "Summarize the current code changes and any missing verification without modifying files."),
        DeckCommand(title: "诊断问题", prompt: "Investigate the current issue and explain the likely cause. Ask before making consequential changes."),
        DeckCommand(title: "整理计划", prompt: "Propose a concise implementation plan for the current task. Do not execute it yet.")
    ]
}

public struct DeckProfile: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var commands: [DeckCommand]
    public var colors: [String: String]
    public var ambientEnabled: Bool = true
    public var lighting: AmbientLightingConfig?
    public var menuBarLighting: AmbientLightingConfig?

    private enum CodingKeys: String, CodingKey {
        case id, name, commands, colors, ambientEnabled, lighting, menuBarLighting
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case followSlot
    }

    public init(
        id: UUID = UUID(),
        name: String,
        commands: [DeckCommand],
        colors: [String: String],
        ambientEnabled: Bool = true,
        lighting: AmbientLightingConfig?,
        menuBarLighting: AmbientLightingConfig? = nil
    ) {
        self.id = id
        self.name = name
        self.commands = commands
        self.colors = colors
        self.ambientEnabled = ambientEnabled
        self.lighting = lighting
        self.menuBarLighting = menuBarLighting
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try values.decode(String.self, forKey: .name)
        commands = try values.decodeIfPresent([DeckCommand].self, forKey: .commands) ?? DeckCommand.defaults
        colors = try values.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        if let explicitAmbient = try values.decodeIfPresent(Bool.self, forKey: .ambientEnabled) {
            ambientEnabled = explicitAmbient
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            if let legacySlot = try legacy.decodeIfPresent(Int.self, forKey: .followSlot) {
                ambientEnabled = (legacySlot != -1)
            } else {
                ambientEnabled = true
            }
        }
        lighting = try values.decodeIfPresent(AmbientLightingConfig.self, forKey: .lighting)
        menuBarLighting = try values.decodeIfPresent(AmbientLightingConfig.self, forKey: .menuBarLighting)
    }

    public func matches(_ preferences: DeckPreferences) -> Bool {
        guard colors == preferences.colors,
              ambientEnabled == preferences.ambientEnabled,
              commands.count == preferences.commands.count else { return false }
        for (lhs, rhs) in zip(commands, preferences.commands) {
            if lhs.title != rhs.title || lhs.prompt != rhs.prompt { return false }
        }
        guard (lighting ?? .standard).normalized() == preferences.lighting.normalized() else { return false }
        if let savedMenuBar = menuBarLighting {
            return savedMenuBar.normalized() == preferences.menuBarLighting.normalized()
        }
        return true
    }
}

public enum MenuBarDisplayStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case smartCount
    case statusDot
    case iconOnly

    public var id: String { rawValue }

    package var showsCount: Bool { self == .smartCount }
    package var showsDot: Bool { self == .smartCount || self == .statusDot }

    public var title: String {
        switch self {
        case .smartCount: "图标与计数"
        case .statusDot: "图标与光点"
        case .iconOnly: "极简图标"
        }
    }

    public var subtitle: String {
        switch self {
        case .smartCount: "显示状态光点与数量"
        case .statusDot: "仅显示状态光点"
        case .iconOnly: "仅显示应用图标"
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let canonical = Self(rawValue: raw) {
            self = canonical
            return
        }
        if raw == "lightBar" {
            self = .smartCount
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unknown MenuBarDisplayStyle: \(raw)"
        )
    }
}

/// Shared height of the Mac top light, in screen points.
public enum ScreenLightHeight {
    public static let standard = 24
    public static let range = 8...64

    static func normalized(_ points: Int) -> Int {
        min(range.upperBound, max(range.lowerBound, points))
    }
}

/// Saved placement settings travel together. The temporary trial has its own lifetime.
package struct ScreenLightSettings: Equatable, Sendable {
    package let enabled: Bool
    package let height: Int
    package let hideInFullScreen: Bool
    package let target: ScreenLightDisplayTarget

    package init(enabled: Bool, height: Int = ScreenLightHeight.standard,
                 hideInFullScreen: Bool = false, target: ScreenLightDisplayTarget = .primary) {
        self.enabled = enabled
        self.height = ScreenLightHeight.normalized(height)
        self.hideInFullScreen = hideInFullScreen
        self.target = target.normalized()
    }
}

extension DeckPreferences {
    package var screenLight: ScreenLightSettings {
        ScreenLightSettings(enabled: menuBarLightEnabled, height: menuBarLightHeight,
                            hideInFullScreen: menuBarLightHideInFullScreen, target: menuBarLightDisplayTarget)
    }
}

public struct ScreenLightDisplayTarget: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        case primary
        case all
        case specific

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .primary: "跟随主屏幕"
            case .all: "所有屏幕"
            case .specific: "指定屏幕"
            }
        }

        public var subtitle: String {
            switch self {
            case .primary: "跟随 macOS 主显示器"
            case .all: "新接入的屏幕自动加入"
            case .specific: "勾选一台或多台屏幕"
            }
        }
    }

    public var mode: Mode = .primary
    public var displayIDs: [String] = []
    public var displayNames: [String: String] = [:]
    // Keep original IDs as keys so upgrading never changes an existing selection.
    package struct DeviceIdentity: Codable, Equatable, Sendable {
        package var hardwareID: String?
        package var uuid: String?
        package var hardwareConflict = false
        package var uuidConflict = false
        // A different display was confirmed on another port while this UUID was in use.
        package var excludedHardwareID: String?
        // A second display may claim the old port in a later inventory update.
        package var previousUUIDs: Set<String>?
        // Keep the old port's conflicts when switching UUIDs. Optional for existing preferences.
        package var previousUUIDConflicts: Set<String>?

        package init(hardwareID: String? = nil, uuid: String? = nil,
                     hardwareConflict: Bool = false, uuidConflict: Bool = false) {
            self.hardwareID = hardwareID
            self.uuid = uuid
            self.hardwareConflict = hardwareConflict
            self.uuidConflict = uuidConflict
        }
    }
    package var identities: [String: DeviceIdentity] = [:]

    public static let primary = ScreenLightDisplayTarget(mode: .primary)
    public static let all = ScreenLightDisplayTarget(mode: .all)

    public init(
        mode: Mode = .primary,
        displayIDs: [String] = [],
        displayNames: [String: String] = [:]
    ) {
        self.mode = mode
        self.displayIDs = displayIDs
        self.displayNames = displayNames
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decodeIfPresent(Mode.self, forKey: .mode) ?? .primary
        displayIDs = try values.decodeIfPresent([String].self, forKey: .displayIDs) ?? []
        displayNames = try values.decodeIfPresent([String: String].self, forKey: .displayNames) ?? [:]
        identities = try values.decodeIfPresent([String: DeviceIdentity].self, forKey: .identities) ?? [:]
    }

    /// Query saved keys and known hardware aliases. Resolving a connected device
    /// also requires checking both identifiers against the live inventory.
    public func includes(displayID: String, isPrimary: Bool = false) -> Bool {
        includes(isPrimary: isPrimary) { id in
            if id == displayID { return true }
            guard identities[id]?.hardwareConflict != true else { return false }
            return identities[id]?.hardwareID == displayID || Self.matchesHardware(id, hardwareID: displayID)
        }
    }

    package static func matchesHardware(_ id: String, hardwareID: String) -> Bool {
        if id == hardwareID { return true }
        // A legacy cg-vendor-model-serial-displayID has an unstable final number.
        guard hardwareID.hasPrefix("cg-"), hardwareID.split(separator: "-").count == 4,
              id.hasPrefix(hardwareID + "-") else { return false }
        return UInt32(id.dropFirst(hardwareID.count + 1)) != nil
    }

    package func includes(isPrimary: Bool, matches: (String) -> Bool) -> Bool {
        switch mode {
        case .primary:
            return isPrimary
        case .all:
            return true
        case .specific:
            return displayIDs.contains(where: matches)
        }
    }

    public func normalized() -> ScreenLightDisplayTarget {
        var seen = Set<String>()
        let cleanIDs = displayIDs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        if mode == .specific && cleanIDs.isEmpty { return .primary }
        var cleanNames: [String: String] = [:]
        for id in cleanIDs {
            if let rawName = displayNames[id]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawName.isEmpty {
                cleanNames[id] = rawName
            }
        }
        var result = ScreenLightDisplayTarget(
            mode: mode,
            displayIDs: cleanIDs,
            displayNames: cleanNames
        )
        result.identities = identities.filter { seen.contains($0.key) }
        return result
    }
}

public struct PendingHostRestart: Codable, Equatable, Sendable {
    public let harness: DeckHarness
    public let writtenAt: Date?

    public init(harness: DeckHarness, writtenAt: Date) {
        self.harness = harness
        self.writtenAt = writtenAt
    }

    public init(from decoder: Decoder) throws {
        // Earlier onboarding builds stored only the Harness ID.
        if let legacy = try? decoder.singleValueContainer().decode(DeckHarness.self) {
            harness = legacy
            writtenAt = nil
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            harness = try values.decode(DeckHarness.self, forKey: .harness)
            writtenAt = try values.decodeIfPresent(Date.self, forKey: .writtenAt)
        }
    }
}

public struct OnboardingPreferences: Codable, Equatable, Sendable {
    public enum ReminderChoice: String, Codable, Sendable {
        case menuBarDot, skip
    }

    public enum Welcome: String, Codable, Sendable {
        case new, skipped, completed
    }

    public var welcome: Welcome
    public var reminderChoice: ReminderChoice?
    public var quickStartDismissed = false
    public var firstCloseHintShown = false
    public var pendingRestarts: [PendingHostRestart] = []

    public init(welcome: Welcome = .new) {
        self.welcome = welcome
    }
}

public struct DeckPreferences: Codable, Equatable, Sendable {
    public var onboarding = OnboardingPreferences()
    public var projects: [DeckProject]
    /// `nil` = auto-detect local T3 installation; `true` / `false` = manual user override.
    public var t3IntegrationEnabled: Bool? = nil
    public var watchAllT3Projects: Bool = true
    public var commands: [DeckCommand] = DeckCommand.defaults
    public var favorites: Set<String> = []
    public var ambientEnabled: Bool = true
    public var globalHotkeys: Bool = false
    public var hotkeyBindings: DeckHotkeyBindings = .init()
    public var anchors: [DeckAnchor] = []
    public var notifications: Bool = false
    public var nativeAmbient: Bool = false
    public var menuBarIconEnabled: Bool = true
    public var menuBarStyle: MenuBarDisplayStyle = .smartCount
    public var menuBarLightEnabled: Bool = false
    public var menuBarLightHeight = ScreenLightHeight.standard
    public var menuBarLightHideInFullScreen = false
    public var menuBarLightDisplayTarget: ScreenLightDisplayTarget = .primary
    public var openWindowOnLaunch: Bool = true
    public var autoCheckUpdates: Bool = true
    public var colors: [String: String] = [:]
    public var lighting: AmbientLightingConfig = .standard
    public var menuBarLighting: AmbientLightingConfig = .standard
    public var profiles: [DeckProfile] = []
    public static func initial(project: String?) -> Self { .init(projects: project.map { [DeckProject(path: $0)] } ?? []) }

    public init(projects: [DeckProject]) {
        self.projects = projects
    }

    public func isT3Enabled(detectedAvailable: Bool) -> Bool {
        t3IntegrationEnabled ?? detectedAvailable
    }

    public func shortcut(for target: DeckHotkeyTarget) -> HotkeyShortcut? {
        switch target {
        case .attentionQueue: hotkeyBindings.attentionQueue
        case .quickSwitcher: hotkeyBindings.quickSwitcher
        case .toggleDashboard: hotkeyBindings.toggleDashboard
        case .anchor(let id): anchors.first(where: { $0.id == id })?.shortcut
        case .t3Sidebar(digit: let digit): hotkeyBindings.t3Sidebar[digit]
        case .t3HostCommand(let id): hotkeyBindings.t3Commands[id]
        }
    }

    public func configuredShortcuts(includeT3: Bool) -> [(DeckHotkeyTarget, HotkeyShortcut)] {
        var list: [(DeckHotkeyTarget, HotkeyShortcut)] = []
        if let s = hotkeyBindings.attentionQueue { list.append((.attentionQueue, s)) }
        if let s = hotkeyBindings.quickSwitcher { list.append((.quickSwitcher, s)) }
        if let s = hotkeyBindings.toggleDashboard { list.append((.toggleDashboard, s)) }
        for anchor in anchors {
            if let s = anchor.shortcut {
                list.append((.anchor(anchor.id), s))
            }
        }
        if includeT3 {
            for digit in 1...9 {
                if let s = hotkeyBindings.t3Sidebar[digit] {
                    list.append((.t3Sidebar(digit: digit), s))
                }
            }
            for cmd in commands {
                if let s = hotkeyBindings.t3Commands[cmd.id] {
                    list.append((.t3HostCommand(cmd.id), s))
                }
            }
        }
        return list
    }
}

// Older settings files may omit subsequently introduced fields or carry retired keys such as `followSlot`.
extension DeckPreferences {
    private enum PersistedCodingKeys: String, CodingKey {
        case projects
        case t3IntegrationEnabled
        case watchAllT3Projects
        case commands
        case favorites
        case ambientEnabled
        case globalHotkeys
        case hotkeyBindings
        case anchors
        case notifications
        case nativeAmbient
        case onboarding
        case menuBarIconEnabled
        case menuBarStyle
        case menuBarLightEnabled
        case menuBarLightHeight
        case menuBarLightHideInFullScreen
        case menuBarLightDisplayTarget
        case openWindowOnLaunch
        case autoCheckUpdates
        case colors
        case lighting
        case menuBarLighting
        case profiles
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case followSlot
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: PersistedCodingKeys.self)
        projects = try values.decodeIfPresent([DeckProject].self, forKey: .projects) ?? []
        t3IntegrationEnabled = try values.decodeIfPresent(Bool.self, forKey: .t3IntegrationEnabled)
        watchAllT3Projects = try values.decodeIfPresent(Bool.self, forKey: .watchAllT3Projects) ?? true
        commands = try values.decodeIfPresent([DeckCommand].self, forKey: .commands) ?? DeckCommand.defaults
        favorites = try values.decodeIfPresent(Set<String>.self, forKey: .favorites) ?? []
        if let explicitAmbient = try values.decodeIfPresent(Bool.self, forKey: .ambientEnabled) {
            ambientEnabled = explicitAmbient
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            if let legacySlot = try legacy.decodeIfPresent(Int.self, forKey: .followSlot) {
                ambientEnabled = (legacySlot != -1)
            } else {
                ambientEnabled = true
            }
        }
        globalHotkeys = try values.decodeIfPresent(Bool.self, forKey: .globalHotkeys) ?? false
        hotkeyBindings = try values.decodeIfPresent(DeckHotkeyBindings.self, forKey: .hotkeyBindings) ?? .init()
        anchors = try values.decodeIfPresent([DeckAnchor].self, forKey: .anchors) ?? []
        notifications = try values.decodeIfPresent(Bool.self, forKey: .notifications) ?? false
        nativeAmbient = try values.decodeIfPresent(Bool.self, forKey: .nativeAmbient) ?? false
        // Missing in pre-onboarding files. Only a fresh preference store starts at .new.
        onboarding = try values.decodeIfPresent(OnboardingPreferences.self, forKey: .onboarding)
            ?? OnboardingPreferences(welcome: .completed)
        menuBarIconEnabled = try values.decodeIfPresent(Bool.self, forKey: .menuBarIconEnabled) ?? true
        let rawMenuBarStyle = try values.decodeIfPresent(String.self, forKey: .menuBarStyle)
        if let rawMenuBarStyle {
            if let parsed = MenuBarDisplayStyle(rawValue: rawMenuBarStyle) {
                menuBarStyle = parsed
            } else if rawMenuBarStyle == "lightBar" {
                menuBarStyle = .smartCount
            } else {
                menuBarStyle = .smartCount
            }
        } else {
            menuBarStyle = .smartCount
        }
        if let explicitLightEnabled = try values.decodeIfPresent(Bool.self, forKey: .menuBarLightEnabled) {
            menuBarLightEnabled = explicitLightEnabled
        } else {
            menuBarLightEnabled = (rawMenuBarStyle == "lightBar")
        }
        menuBarLightHeight = ScreenLightHeight.normalized(
            try values.decodeIfPresent(Int.self, forKey: .menuBarLightHeight) ?? ScreenLightHeight.standard
        )
        menuBarLightHideInFullScreen = try values.decodeIfPresent(Bool.self, forKey: .menuBarLightHideInFullScreen) ?? false
        menuBarLightDisplayTarget = (try values.decodeIfPresent(ScreenLightDisplayTarget.self, forKey: .menuBarLightDisplayTarget) ?? .primary).normalized()
        openWindowOnLaunch = try values.decodeIfPresent(Bool.self, forKey: .openWindowOnLaunch) ?? true
        autoCheckUpdates = try values.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
        colors = try values.decodeIfPresent([String: String].self, forKey: .colors) ?? [:]
        let decodedLighting = try values.decodeIfPresent(AmbientLightingConfig.self, forKey: .lighting) ?? .standard
        lighting = decodedLighting
        menuBarLighting = try values.decodeIfPresent(AmbientLightingConfig.self, forKey: .menuBarLighting) ?? decodedLighting
        profiles = try values.decodeIfPresent([DeckProfile].self, forKey: .profiles) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: PersistedCodingKeys.self)
        try container.encode(projects, forKey: .projects)
        try container.encodeIfPresent(t3IntegrationEnabled, forKey: .t3IntegrationEnabled)
        try container.encode(watchAllT3Projects, forKey: .watchAllT3Projects)
        try container.encode(commands, forKey: .commands)
        try container.encode(favorites, forKey: .favorites)
        try container.encode(ambientEnabled, forKey: .ambientEnabled)
        try container.encode(globalHotkeys, forKey: .globalHotkeys)
        try container.encode(hotkeyBindings, forKey: .hotkeyBindings)
        try container.encode(anchors, forKey: .anchors)
        try container.encode(notifications, forKey: .notifications)
        try container.encode(nativeAmbient, forKey: .nativeAmbient)
        try container.encode(onboarding, forKey: .onboarding)
        try container.encode(menuBarIconEnabled, forKey: .menuBarIconEnabled)
        try container.encode(menuBarStyle, forKey: .menuBarStyle)
        try container.encode(menuBarLightEnabled, forKey: .menuBarLightEnabled)
        try container.encode(menuBarLightHeight, forKey: .menuBarLightHeight)
        try container.encode(menuBarLightHideInFullScreen, forKey: .menuBarLightHideInFullScreen)
        try container.encode(menuBarLightDisplayTarget, forKey: .menuBarLightDisplayTarget)
        try container.encode(openWindowOnLaunch, forKey: .openWindowOnLaunch)
        try container.encode(autoCheckUpdates, forKey: .autoCheckUpdates)
        try container.encode(colors, forKey: .colors)
        try container.encode(lighting, forKey: .lighting)
        try container.encode(menuBarLighting, forKey: .menuBarLighting)
        try container.encode(profiles, forKey: .profiles)
    }
}

public enum PreferenceEdit {
    case addProject(String), removeProject(UUID), toggleFavorite(String)
    case toggleFavoriteKeys(canonicalID: String, matchingKeys: Set<String>)
    case t3IntegrationEnabled(Bool?)
    case watchAllT3Projects(Bool)
    case commandTitle(UUID, String), commandPrompt(UUID, String), resetCommands
    case hotkeys(Bool), notifications(Bool), nativeAmbient(Bool)
    case setHotkey(DeckHotkeyTarget, HotkeyShortcut?, globalHotkeys: Bool? = nil)
    case setAttentionIndicatorMode(DeckKeyIndicatorMode)
    case upsertAnchor(DeckAnchor), removeAnchor(UUID), clearAnchors
    case clearAllHotkeys
    case onboarding(OnboardingPreferences)
    case onboardingReminder(OnboardingPreferences.ReminderChoice)
    case menuBarIconEnabled(Bool), menuBarStyle(MenuBarDisplayStyle)
    case menuBarLightHeight(Int)
    case menuBarLightHideInFullScreen(Bool)
    case menuBarLightEnabled(Bool), menuBarLightDisplayTarget(ScreenLightDisplayTarget)
    case openWindowOnLaunch(Bool), autoCheckUpdates(Bool)
    case ambientEnabled(Bool)
    /// Explicit independent override, including while a synced color is visible.
    case color(DeckState, String)
    /// Change the visible session color, respecting MADE90 synchronization.
    case sessionColor(DeckState, String), syncKeyColors(Bool), resetColors
    case keyMatrixEnabled(Bool), keyMatrixBackgroundColor(String)
    case updateLighting(AmbientLightingConfig), applyLightingPreset(AmbientLightingConfig), resetLighting
    case updateMenuBarLighting(AmbientLightingConfig), applyMenuBarLightingPreset(AmbientLightingConfig), resetMenuBarLighting
    case saveProfile(String), updateProfile(UUID), applyProfile(UUID), removeProfile(UUID)
}

public struct LoadedPreferences: Sendable {
    public var value: DeckPreferences
    public var warning: String?

    public init(value: DeckPreferences, warning: String? = nil) {
        self.value = value
        self.warning = warning
    }
}

/// Persistence seam for `DeckPreferences`, enabling file-backed production storage
/// (with serialized background writes and corrupt-file protection) and zero-disk
/// in-memory storage in unit tests.
public protocol PreferenceStoring: Sendable {
    var storageURL: URL? { get }
    func load(defaultProject: String?) -> LoadedPreferences
    func apply(_ edit: PreferenceEdit, to current: DeckPreferences) throws -> DeckPreferences
    func saveSynchronously(_ preferences: DeckPreferences) throws
    func flush()
    func setAsyncWriteErrorHandler(_ handler: (@Sendable (any Error) -> Void)?)
}

public extension PreferenceStoring {
    var storageURL: URL? { nil }
    func flush() {}
    func setAsyncWriteErrorHandler(_ handler: (@Sendable (any Error) -> Void)?) {}
}

/// The preference module owns validation, old-file normalization, profiles, and atomic persistence.
/// Edits validate and normalize through a single pure reducer and protect corrupt on-disk files.
public struct PreferenceStore: PreferenceStoring, Sendable {
    public enum WriteMode: Equatable, Sendable {
        /// Persists atomically on the calling thread (serialized with the writer queue).
        case synchronous
        /// Validates corrupt-file safety up front, then writes atomically on a dedicated serial
        /// utility background queue (coalescing rapid edits) with deterministic `flush()`.
        case asynchronous
    }

    public struct Rejection: LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }

        public init(message: String) {
            self.message = message
        }
    }

    private struct FileStamp: Equatable, Sendable {
        let exists: Bool
        let ino: UInt64
        let mtimeSec: Int
        let mtimeNsec: Int
        let size: Int64

        static func inspect(_ path: String) -> Self {
            var info = stat()
            guard stat(path, &info) == 0 else {
                return Self(exists: false, ino: 0, mtimeSec: 0, mtimeNsec: 0, size: 0)
            }
            return Self(
                exists: true,
                ino: info.st_ino,
                mtimeSec: info.st_mtimespec.tv_sec,
                mtimeNsec: info.st_mtimespec.tv_nsec,
                size: info.st_size
            )
        }
    }

    private final class SerializedFileWriter: @unchecked Sendable {
        let url: URL
        private let writeQueue = DispatchQueue(label: "AgentDeck.preferences.writer", qos: .utility)
        private let lock = NSLock()
        private var lastVerifiedStamp: FileStamp?
        private var pendingPreferences: DeckPreferences?
        private var pendingErrorHandler: (@Sendable (any Error) -> Void)?
        private var writeScheduled = false
        private var defaultErrorHandler: (@Sendable (any Error) -> Void)?

        init(url: URL) {
            self.url = url
        }

        func setDefaultErrorHandler(_ handler: (@Sendable (any Error) -> Void)?) {
            lock.withLock { defaultErrorHandler = handler }
        }

        func recordVerifiedStampFromDisk() {
            let stamp = FileStamp.inspect(url.path)
            lock.withLock {
                lastVerifiedStamp = stamp.exists ? stamp : nil
            }
        }

        func clearVerifiedStamp() {
            lock.withLock {
                lastVerifiedStamp = nil
            }
        }

        func verifyWritableOrThrow() throws {
            let currentStamp = FileStamp.inspect(url.path)
            guard currentStamp.exists else {
                // First save (file does not exist yet).
                return
            }
            let alreadyVerified = lock.withLock { lastVerifiedStamp == currentStamp }
            if alreadyVerified {
                return
            }
            // Never overwrite a file that this version cannot read.
            do {
                _ = try JSONDecoder().decode(DeckPreferences.self, from: Data(contentsOf: url))
                lock.withLock { lastVerifiedStamp = currentStamp }
            } catch where PreferenceStore.isMissing(error) {
                // File vanished concurrently; safe to write.
            } catch {
                throw Rejection(message: "原配置无法读取，未覆盖。请先备份或修复 preferences.json。")
            }
        }

        func writeSynchronously(_ preferences: DeckPreferences) throws {
            try writeQueue.sync {
                // Clear any older queued async write that this synchronous save supersedes.
                lock.withLock {
                    pendingPreferences = nil
                    pendingErrorHandler = nil
                }
                try self.writeAtomicallyUnlocked(preferences)
            }
        }

        func enqueueWrite(
            _ preferences: DeckPreferences,
            onError: (@Sendable (any Error) -> Void)?
        ) {
            let shouldDispatch: Bool = lock.withLock {
                pendingPreferences = preferences
                if let onError {
                    pendingErrorHandler = onError
                }
                if writeScheduled {
                    return false
                }
                writeScheduled = true
                return true
            }
            guard shouldDispatch else { return }
            writeQueue.async { [self] in
                self.drainLoop()
            }
        }

        func flush() {
            writeQueue.sync {
                self.drainLoop()
            }
        }

        private func drainLoop() {
            while true {
                let next: (DeckPreferences, (@Sendable (any Error) -> Void)?)? = lock.withLock {
                    guard let prefs = pendingPreferences else {
                        writeScheduled = false
                        return nil
                    }
                    let handler = pendingErrorHandler ?? defaultErrorHandler
                    pendingPreferences = nil
                    pendingErrorHandler = nil
                    return (prefs, handler)
                }
                guard let (prefs, errorHandler) = next else {
                    return
                }
                do {
                    try writeAtomicallyUnlocked(prefs)
                } catch {
                    errorHandler?(error)
                }
            }
        }

        private func writeAtomicallyUnlocked(_ preferences: DeckPreferences) throws {
            try verifyWritableOrThrow()
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(preferences).write(to: url, options: .atomic)
            let newStamp = FileStamp.inspect(url.path)
            lock.withLock {
                lastVerifiedStamp = newStamp.exists ? newStamp : nil
            }
        }
    }

    public let url: URL
    public let writeMode: WriteMode
    private let writer: SerializedFileWriter

    public var storageURL: URL? { url }

    public init(url: URL, writeMode: WriteMode = .synchronous) {
        self.url = url
        self.writeMode = writeMode
        self.writer = SerializedFileWriter(url: url)
    }

    public static func standard() -> Self {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AgentDeck", isDirectory: true)
        return Self(url: dir.appendingPathComponent("preferences.json"), writeMode: .asynchronous)
    }

    public func setAsyncWriteErrorHandler(_ handler: (@Sendable (any Error) -> Void)?) {
        writer.setDefaultErrorHandler(handler)
    }

    public func load(defaultProject: String?) -> LoadedPreferences {
        writer.flush()
        do {
            let data = try Data(contentsOf: url)
            let decoded = Self.normalize(try JSONDecoder().decode(DeckPreferences.self, from: data))
            writer.recordVerifiedStampFromDisk()
            return LoadedPreferences(value: decoded)
        } catch {
            let missing = Self.isMissing(error) && (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil
            writer.clearVerifiedStamp()
            var fallback = Self.normalize(.initial(project: defaultProject))
            // Users who kept all defaults can have read history but no preferences file.
            let history = FileSessionReadStateStore(preferencesURL: url)
            if !missing || FileManager.default.fileExists(atPath: history.url.path) {
                fallback.onboarding.welcome = .completed
            }
            return LoadedPreferences(
                value: fallback,
                warning: missing ? nil : "配置读取失败，已使用默认值。修改前请先备份或修复原文件。"
            )
        }
    }

    public func apply(_ edit: PreferenceEdit, to current: DeckPreferences) throws -> DeckPreferences {
        let next = try Self.reduce(edit, to: current)
        switch (writeMode, edit) {
        case (.synchronous, _), (_, .setHotkey):
            // Registration and its success notice must reflect a completed binding write.
            try writer.writeSynchronously(next)
        case (.asynchronous, _):
            try writer.verifyWritableOrThrow()
            writer.enqueueWrite(next, onError: nil)
        }
        return next
    }

    public func saveSynchronously(_ preferences: DeckPreferences) throws {
        let normalized = Self.normalize(preferences)
        try writer.writeSynchronously(normalized)
    }

    public func saveAsynchronously(
        _ preferences: DeckPreferences,
        onError: (@Sendable (any Error) -> Void)? = nil
    ) throws {
        let normalized = Self.normalize(preferences)
        try writer.verifyWritableOrThrow()
        writer.enqueueWrite(normalized, onError: onError)
    }

    public func flush() {
        writer.flush()
    }

    /// Pure preference edit reducer shared by `PreferenceStore` and `InMemoryPreferenceStore`.
    static func reduce(_ edit: PreferenceEdit, to current: DeckPreferences) throws -> DeckPreferences {
        var next = current
        switch edit {
        case .addProject(let path):
            let normalized = Self.normalizedPath(path)
            var directory: ObjCBool = false
            guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, FileManager.default.fileExists(atPath: normalized, isDirectory: &directory), directory.boolValue else { throw Rejection(message: "请选择现有的工作区文件夹。") }
            guard !next.projects.contains(where: { $0.path == normalized }) else { throw Rejection(message: "已添加此工作区。") }
            next.projects.append(DeckProject(path: normalized))
        case .removeProject(let id):
            next.projects.removeAll { $0.id == id }
        case .toggleFavorite(let id):
            if next.favorites.contains(id) { next.favorites.remove(id) } else { next.favorites.insert(id) }
        case .toggleFavoriteKeys(let canonicalID, let matchingKeys):
            var allKeys = matchingKeys
            allKeys.insert(canonicalID)
            if !next.favorites.isDisjoint(with: allKeys) {
                next.favorites.subtract(allKeys)
            } else {
                next.favorites.insert(canonicalID)
            }
        case .t3IntegrationEnabled(let value):
            next.t3IntegrationEnabled = value
        case .watchAllT3Projects(let value):
            next.watchAllT3Projects = value
        case .commandTitle(let id, let title):
            guard let i = next.commands.firstIndex(where: { $0.id == id }) else { throw Rejection(message: "该命令已被替换。") }; next.commands[i].title = title
        case .commandPrompt(let id, let prompt):
            guard let i = next.commands.firstIndex(where: { $0.id == id }) else { throw Rejection(message: "该命令已被替换。") }; next.commands[i].prompt = prompt
        case .resetCommands:
            Self.replaceCommands(with: DeckCommand.defaults, in: &next)
        case .hotkeys(let value): next.globalHotkeys = value
        case .setHotkey(let target, let shortcut, let globalHotkeys):
            if let globalHotkeys { next.globalHotkeys = globalHotkeys }
            switch target {
            case .attentionQueue:
                next.hotkeyBindings.attentionQueue = shortcut
            case .quickSwitcher:
                next.hotkeyBindings.quickSwitcher = shortcut
            case .toggleDashboard:
                next.hotkeyBindings.toggleDashboard = shortcut
            case .anchor(let id):
                guard let idx = next.anchors.firstIndex(where: { $0.id == id }) else {
                    throw Rejection(message: "快捷入口已移除。")
                }
                next.anchors[idx].shortcut = shortcut
            case .t3Sidebar(digit: let digit):
                guard (1...9).contains(digit) else { throw Rejection(message: "请选择 T3 侧边栏第 1 到 9 项。") }
                if let shortcut {
                    next.hotkeyBindings.t3Sidebar[digit] = shortcut
                } else {
                    next.hotkeyBindings.t3Sidebar.removeValue(forKey: digit)
                }
            case .t3HostCommand(let id):
                guard next.commands.contains(where: { $0.id == id }) else {
                    throw Rejection(message: "这条 T3 命令已移除。")
                }
                if let shortcut {
                    next.hotkeyBindings.t3Commands[id] = shortcut
                } else {
                    next.hotkeyBindings.t3Commands.removeValue(forKey: id)
                }
            }
        case .setAttentionIndicatorMode(let mode):
            next.hotkeyBindings.attentionQueueIndicatorMode = mode
        case .upsertAnchor(let anchor):
            var normalizedAnchor = anchor
            if case .workspace(let rawPath, let preferredHost) = anchor.target {
                let clean = Self.normalizedPath(rawPath)
                guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw Rejection(message: "请输入工作区路径。")
                }
                normalizedAnchor.target = .workspace(path: clean, preferredHost: preferredHost)
            }
            if let existingIndex = next.anchors.firstIndex(where: { $0.id == normalizedAnchor.id }) {
                next.anchors[existingIndex] = normalizedAnchor
            } else {
                next.anchors.append(normalizedAnchor)
            }
        case .removeAnchor(let id):
            next.anchors.removeAll { $0.id == id }
        case .clearAnchors:
            next.anchors.removeAll()
        case .clearAllHotkeys:
            next.hotkeyBindings.attentionQueue = nil
            next.hotkeyBindings.quickSwitcher = nil
            next.hotkeyBindings.toggleDashboard = nil
            next.hotkeyBindings.t3Sidebar.removeAll()
            next.hotkeyBindings.t3Commands.removeAll()
            for idx in next.anchors.indices {
                next.anchors[idx].shortcut = nil
            }
        case .notifications(let value): next.notifications = value
        case .nativeAmbient(let value): next.nativeAmbient = value
        case .onboarding(let value): next.onboarding = value
        case .onboardingReminder(let choice):
            next.onboarding.reminderChoice = choice
            if choice == .menuBarDot {
                next.menuBarIconEnabled = true
                if !next.menuBarStyle.showsDot { next.menuBarStyle = .statusDot }
            }
        case .menuBarIconEnabled(let value): next.menuBarIconEnabled = value
        case .menuBarStyle(let style): next.menuBarStyle = style
        case .menuBarLightHeight(let height): next.menuBarLightHeight = ScreenLightHeight.normalized(height)
        case .menuBarLightHideInFullScreen(let value): next.menuBarLightHideInFullScreen = value
        case .menuBarLightEnabled(let value): next.menuBarLightEnabled = value
        case .menuBarLightDisplayTarget(let target): next.menuBarLightDisplayTarget = target.normalized()
        case .openWindowOnLaunch(let value): next.openWindowOnLaunch = value
        case .autoCheckUpdates(let value): next.autoCheckUpdates = value
        case .ambientEnabled(let value): next.ambientEnabled = value
        case .color(let state, let raw), .sessionColor(let state, let raw):
            guard let color = Self.validColor(raw) else { throw Rejection(message: "请输入六位十六进制色值。") }
            if case .sessionColor = edit, next.lighting.syncKeyColors,
               let key = AmbientStateKey.allCases.first(where: { $0.deckState == state }) {
                var rule = next.lighting.rule(for: key)
                rule.color = color
                next.lighting.setRule(rule, for: key)
            } else {
                next.colors[state.rawValue] = color
            }
        case .syncKeyColors(let enabled): next.lighting.syncKeyColors = enabled
        case .resetColors:
            if next.lighting.syncKeyColors {
                for key in AmbientStateKey.allCases {
                    var rule = next.lighting.rule(for: key)
                    rule.color = AmbientLightingConfig.standard.rule(for: key).color
                    next.lighting.setRule(rule, for: key)
                }
                next.colors.removeValue(forKey: DeckState.stale.rawValue)
            } else {
                next.colors.removeAll()
            }
        case .keyMatrixEnabled(let value):
            next.lighting.keyMatrixEnabled = value
        case .keyMatrixBackgroundColor(let raw):
            guard let color = Self.validColor(raw) else { throw Rejection(message: "底色需要六位十六进制色值。") }
            next.lighting.keyMatrixBackgroundColor = color
        case .updateLighting(let config): next.lighting = config.normalized()
        case .applyLightingPreset(let config):
            next.ambientEnabled = true
            next.lighting = next.lighting.applyingPreset(config.normalized())
        case .resetLighting:
            next.lighting = AmbientLightingConfig(syncKeyColors: next.lighting.syncKeyColors)
        case .updateMenuBarLighting(let config): next.menuBarLighting = config.normalized()
        case .applyMenuBarLightingPreset(let config):
            next.menuBarLighting = next.menuBarLighting.applyingMenuBarPreset(config.normalized())
        case .resetMenuBarLighting: next.menuBarLighting = .standard
        case .saveProfile(let raw):
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { throw Rejection(message: "请输入配置方案名称。") }
            next.profiles.append(DeckProfile(
                name: name,
                commands: Self.freshCommands(next.commands),
                colors: next.colors,
                ambientEnabled: next.ambientEnabled,
                lighting: next.lighting.normalized(),
                menuBarLighting: next.menuBarLighting.normalized()
            ))
        case .updateProfile(let id):
            guard let i = next.profiles.firstIndex(where: { $0.id == id }) else { throw Rejection(message: "该配置方案不存在。") }
            next.profiles[i].commands = Self.freshCommands(next.commands)
            next.profiles[i].colors = next.colors
            next.profiles[i].ambientEnabled = next.ambientEnabled
            next.profiles[i].lighting = next.lighting.normalized()
            next.profiles[i].menuBarLighting = next.menuBarLighting.normalized()
        case .applyProfile(let id):
            guard let profile = next.profiles.first(where: { $0.id == id }) else { throw Rejection(message: "该配置方案不存在。") }
            Self.replaceCommands(with: profile.commands, in: &next)
            next.colors = profile.colors
            next.ambientEnabled = profile.ambientEnabled
            if let savedLighting = profile.lighting { next.lighting = savedLighting.normalized() }
            if let savedMenuBar = profile.menuBarLighting { next.menuBarLighting = savedMenuBar.normalized() }
        case .removeProfile(let id): next.profiles.removeAll { $0.id == id }
        }
        return Self.normalize(next)
    }

    private static func isMissing(_ error: Error) -> Bool {
        let cocoa = error as NSError
        return cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSFileReadNoSuchFileError
    }
    private static func normalizedPath(_ path: String) -> String { URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path }
    private static func validColor(_ raw: String) -> String? {
        DeckColorHex.normalizedHex(raw)
    }
    private static func normalizedColors(_ colors: [String: String]) -> [String: String] {
        var migrated: [String: String] = [:]
        for (rawKey, rawColor) in colors {
            guard let state = DeckState.migrateLegacyKey(rawKey),
                  let valid = validColor(rawColor) else { continue }
            if rawKey == state.rawValue || migrated[state.rawValue] == nil {
                migrated[state.rawValue] = valid
            }
        }
        return migrated
    }
    private static func freshCommands(_ commands: [DeckCommand]) -> [DeckCommand] {
        commands.map { DeckCommand(title: $0.title, prompt: $0.prompt) }
    }

    // New IDs invalidate pending edits. Transfer shortcuts by position before normalization
    // prunes the old IDs, keeping the existing UUID-keyed preferences format.
    private static func replaceCommands(with templates: [DeckCommand], in preferences: inout DeckPreferences) {
        let replacements = freshCommands(templates)
        var shortcuts: [UUID: HotkeyShortcut] = [:]
        for (current, replacement) in zip(preferences.commands, replacements) {
            shortcuts[replacement.id] = preferences.hotkeyBindings.t3Commands[current.id]
        }
        preferences.commands = replacements
        preferences.hotkeyBindings.t3Commands = shortcuts
    }

    private static func normalizedCommands(_ commands: [DeckCommand]) -> [DeckCommand] {
        var result = Array(commands.prefix(DeckCommand.defaults.count))
        if result.count < DeckCommand.defaults.count { result += DeckCommand.defaults.dropFirst(result.count) }
        var ids = Set<UUID>()
        return result.map { command in
            var copy = command; if !ids.insert(copy.id).inserted { copy.id = UUID(); ids.insert(copy.id) }; return copy
        }
    }
    static func normalize(_ value: DeckPreferences) -> DeckPreferences {
        var next = value, paths = Set<String>(), projectIDs = Set<UUID>(), profileIDs = Set<UUID>()
        next.projects = value.projects.compactMap { project in
            guard !project.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            var copy = project; copy.path = normalizedPath(copy.path)
            guard paths.insert(copy.path).inserted else { return nil }
            if !projectIDs.insert(copy.id).inserted { copy.id = UUID(); projectIDs.insert(copy.id) }
            return copy
        }
        next.commands = normalizedCommands(value.commands)
        next.colors = normalizedColors(value.colors)
        next.lighting = value.lighting.normalized()
        next.menuBarLighting = value.menuBarLighting.normalized()
        next.menuBarLightHeight = ScreenLightHeight.normalized(value.menuBarLightHeight)
        next.menuBarLightDisplayTarget = value.menuBarLightDisplayTarget.normalized()
        let validCommandIDs = Set(next.commands.map(\.id))
        next.hotkeyBindings.t3Commands = next.hotkeyBindings.t3Commands.filter { validCommandIDs.contains($0.key) }
        next.hotkeyBindings.t3Sidebar = next.hotkeyBindings.t3Sidebar.filter { (1...9).contains($0.key) }
        var anchorIDs = Set<UUID>()
        next.anchors = value.anchors.map { anchor in
            var copy = anchor
            if !anchorIDs.insert(copy.id).inserted {
                copy.id = UUID()
                anchorIDs.insert(copy.id)
            }
            if case .workspace(let path, let host) = copy.target {
                copy.target = .workspace(path: normalizedPath(path), preferredHost: host)
            }
            return copy
        }
        next.profiles = value.profiles.compactMap { profile in
            var copy = profile
            copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !copy.name.isEmpty else { return nil }
            if !profileIDs.insert(copy.id).inserted { copy.id = UUID(); profileIDs.insert(copy.id) }
            copy.commands = normalizedCommands(copy.commands); copy.colors = normalizedColors(copy.colors)
            return copy
        }
        return next
    }
}

/// Zero-disk in-memory `PreferenceStoring` implementation sharing `PreferenceStore`'s exact
/// validation, legacy normalization, and profile rules for fast, isolated unit tests.
public final class InMemoryPreferenceStore: PreferenceStoring, @unchecked Sendable {
    public let storageURL: URL? = nil
    private let lock = NSLock()
    private var stored: DeckPreferences?
    private var loadWarning: String?
    private var saveFailure: (any Error)?

    public init(
        initial: DeckPreferences? = nil,
        loadWarning: String? = nil,
        saveFailure: (any Error)? = nil
    ) {
        self.stored = initial.map(PreferenceStore.normalize)
        self.loadWarning = loadWarning
        self.saveFailure = saveFailure
    }

    public var currentPreferences: DeckPreferences? {
        lock.withLock { stored }
    }

    public func setSaveFailure(_ error: (any Error)?) {
        lock.withLock { saveFailure = error }
    }

    public func load(defaultProject: String?) -> LoadedPreferences {
        lock.withLock {
            if let stored {
                return LoadedPreferences(value: PreferenceStore.normalize(stored), warning: loadWarning)
            }
            return LoadedPreferences(
                value: PreferenceStore.normalize(.initial(project: defaultProject)),
                warning: loadWarning
            )
        }
    }

    public func apply(_ edit: PreferenceEdit, to current: DeckPreferences) throws -> DeckPreferences {
        let next = try PreferenceStore.reduce(edit, to: current)
        try saveSynchronously(next)
        return next
    }

    public func saveSynchronously(_ preferences: DeckPreferences) throws {
        let normalized = PreferenceStore.normalize(preferences)
        try lock.withLock {
            if let saveFailure {
                throw saveFailure
            }
            stored = normalized
        }
    }
}
