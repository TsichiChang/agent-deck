import AgentDeckDomain
import Combine
import Foundation

// CLT-SDK-safe focused `ObservableObject` slices owned and updated one-way by `DeckStore`.
// Uses standard Combine `ObservableObject` + `@Published` (never `@Observable` macros) and
// suppresses redundant updates so views only invalidate when their own slice actually changes.

/// Read-only slice for persisted user preferences, host availability, and discovered workspaces.
@MainActor
public final class DeckPreferencesSlice: ObservableObject {
    @Published public private(set) var preferences: DeckPreferences

    // Only failed fields are kept. They must never become the source for a Host Action.
    package struct UnsavedCommand {
        package var title: String?
        package var prompt: String?
        package var message: String
    }
    package enum Editor { case macMenuBar, made90, sessionColors }
    enum WriteSource: Equatable {
        case background, command(UUID), resetCommands, hotkey(DeckHotkeyTarget), editor(Editor)
    }

    @Published package private(set) var rejectedEdits: [Editor: String] = [:]
    @Published package internal(set) var backgroundWriteFailure: String?
    @Published package private(set) var unsavedCommands: [UUID: UnsavedCommand] = [:]

    /// Track the rejected value and the corresponding banner together, including retries.
    func recordEdit(_ edit: PreferenceEdit, failure: String?) -> WriteSource? {
        let source: WriteSource
        switch edit {
        case .resetCommands, .applyProfile:
            if failure == nil { unsavedCommands.removeAll() }
            source = .resetCommands
        case .commandTitle(let id, let text), .commandPrompt(let id, let text):
            guard preferences.commands.contains(where: { $0.id == id }) else { return nil }
            if failure != nil || unsavedCommands[id] != nil {
                var draft = unsavedCommands[id] ?? UnsavedCommand(message: "")
                if let failure { draft.message = failure }
                if case .commandTitle = edit {
                    draft.title = failure == nil ? nil : text
                } else {
                    draft.prompt = failure == nil ? nil : text
                }
                unsavedCommands[id] = draft.title == nil && draft.prompt == nil ? nil : draft
            }
            source = .command(id)
        case .setHotkey(let target, _, _):
            source = .hotkey(target)
        case .sessionColor, .syncKeyColors, .resetColors:
            source = .editor(.sessionColors)
        case .menuBarLightEnabled, .menuBarLightHeight, .menuBarLightHideInFullScreen, .menuBarLightDisplayTarget, .updateMenuBarLighting,
             .applyMenuBarLightingPreset, .resetMenuBarLighting:
            source = .editor(.macMenuBar)
        case .nativeAmbient, .ambientEnabled, .keyMatrixEnabled, .keyMatrixBackgroundColor,
             .updateLighting, .applyLightingPreset, .resetLighting:
            source = .editor(.made90)
        default:
            return nil
        }
        if case .editor(let editor) = source, rejectedEdits[editor] != failure {
            rejectedEdits[editor] = failure
        }
        return source
    }

    @Published public private(set) var availableHosts: [DeckHostKind]
    @Published public private(set) var t3Available: Bool
    @Published public private(set) var t3Availability: T3AvailabilitySnapshot
    @Published public private(set) var discoveredProjects: [DeckProject]
    @Published public private(set) var made90Detected: Bool
    @Published public internal(set) var made90Conflict = false

    public var made90Available: Bool { made90Detected && !made90Conflict }

    public var isT3Enabled: Bool {
        preferences.isT3Enabled(detectedAvailable: t3Available)
    }

    init(
        preferences: DeckPreferences,
        availableHosts: [DeckHostKind],
        t3Availability: T3AvailabilitySnapshot,
        discoveredProjects: [DeckProject],
        made90Detected: Bool = false
    ) {
        self.preferences = preferences
        self.availableHosts = availableHosts
        self.t3Available = t3Availability.isAvailable
        self.t3Availability = t3Availability
        self.discoveredProjects = discoveredProjects
        self.made90Detected = made90Detected
    }

    func update(
        preferences: DeckPreferences? = nil,
        availableHosts: [DeckHostKind]? = nil,
        t3Availability: T3AvailabilitySnapshot? = nil,
        discoveredProjects: [DeckProject]? = nil,
        made90Detected: Bool? = nil
    ) {
        if let preferences, self.preferences != preferences {
            self.preferences = preferences
        }
        if let availableHosts, self.availableHosts != availableHosts {
            self.availableHosts = availableHosts
        }
        if let t3Availability {
            if self.t3Availability != t3Availability {
                self.t3Availability = t3Availability
            }
            if self.t3Available != t3Availability.isAvailable {
                self.t3Available = t3Availability.isAvailable
            }
        }
        if let discoveredProjects, self.discoveredProjects != discoveredProjects {
            self.discoveredProjects = discoveredProjects
        }
        if let made90Detected, self.made90Detected != made90Detected {
            self.made90Detected = made90Detected
        }
    }
}

/// Read-only slice for `CommandGate` draft/send confirmation state and recent dispatched actions.
@MainActor
public final class CommandGateSlice: ObservableObject {
    @Published public private(set) var intent: ActionIntent?
    @Published public private(set) var isSending: Bool
    @Published public private(set) var enabledActionHosts: Set<DeckHostKind>
    @Published public private(set) var canUseQuickCommandsOnSelection: Bool
    @Published public private(set) var recentActions: [CommandActionRecord]
    @Published public private(set) var lastDeliveredAction: ActionIntent?

    init(
        intent: ActionIntent? = nil,
        isSending: Bool = false,
        enabledActionHosts: Set<DeckHostKind> = [],
        canUseQuickCommandsOnSelection: Bool = false,
        recentActions: [CommandActionRecord] = [],
        lastDeliveredAction: ActionIntent? = nil
    ) {
        self.intent = intent
        self.isSending = isSending
        self.enabledActionHosts = enabledActionHosts
        self.canUseQuickCommandsOnSelection = canUseQuickCommandsOnSelection
        self.recentActions = recentActions
        self.lastDeliveredAction = lastDeliveredAction
    }

    func update(
        intent: ActionIntent?,
        isSending: Bool,
        enabledActionHosts: Set<DeckHostKind>,
        canUseQuickCommandsOnSelection: Bool,
        recentActions: [CommandActionRecord],
        lastDeliveredAction: ActionIntent? = nil
    ) {
        if self.intent?.id != intent?.id {
            self.intent = intent
        }
        if self.isSending != isSending {
            self.isSending = isSending
        }
        if self.enabledActionHosts != enabledActionHosts {
            self.enabledActionHosts = enabledActionHosts
        }
        if self.canUseQuickCommandsOnSelection != canUseQuickCommandsOnSelection {
            self.canUseQuickCommandsOnSelection = canUseQuickCommandsOnSelection
        }
        if self.recentActions != recentActions {
            self.recentActions = recentActions
        }
        if self.lastDeliveredAction?.id != lastDeliveredAction?.id {
            self.lastDeliveredAction = lastDeliveredAction
        }
    }
}

/// Read-only slice for transient user-facing banner, hotkey, and ambient hardware feedback strings.
@MainActor
public final class FeedbackBannerSlice: ObservableObject {
    @Published public private(set) var message: String?
    @Published public internal(set) var retrySessionID: String?
    @Published public internal(set) var retryActionIntent: ActionIntent?
    @Published public private(set) var hotkeyMessage: String?
    @Published public internal(set) var hotkeyRegistrationFailure: String?
    @Published public private(set) var ambientMessage: String

    init(
        message: String? = nil,
        hotkeyMessage: String? = nil,
        ambientMessage: String = "灯带同步已关闭。"
    ) {
        self.message = message
        self.hotkeyMessage = hotkeyMessage
        self.ambientMessage = ambientMessage
    }

    func update(message: String?) {
        if retrySessionID != nil { retrySessionID = nil }
        if retryActionIntent != nil { retryActionIntent = nil }
        if self.message != message {
            self.message = message
        }
    }

    func update(hotkeyMessage: String?) {
        if self.hotkeyMessage != hotkeyMessage {
            self.hotkeyMessage = hotkeyMessage
        }
    }

    func update(ambientMessage: String) {
        if self.ambientMessage != ambientMessage {
            self.ambientMessage = ambientMessage
        }
    }
}

/// Connection lifecycle state exposed by `MonitorStatusSlice`.
public enum MonitorConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case error(String)

    public var isConnected: Bool {
        self == .connected
    }
}

/// Read-only slice for `agent-monitor` daemon connectivity, refresh timestamps, and stream diagnostics.
@MainActor
public final class MonitorStatusSlice: ObservableObject {
    @Published public private(set) var connectionState: MonitorConnectionState
    @Published public private(set) var lastRefresh: Date?
    @Published public private(set) var monitorError: String?
    @Published public private(set) var errors: [String]

    public var isMonitorConnected: Bool {
        connectionState.isConnected
    }

    init(
        connectionState: MonitorConnectionState = .disconnected,
        lastRefresh: Date? = nil,
        monitorError: String? = nil,
        errors: [String] = []
    ) {
        self.connectionState = connectionState
        self.lastRefresh = lastRefresh
        self.monitorError = monitorError
        self.errors = errors
    }

    func update(
        connectionState: MonitorConnectionState,
        lastRefresh: Date?,
        errors: [String]
    ) {
        let nextError = errors.first
        if self.connectionState != connectionState {
            self.connectionState = connectionState
        }
        if self.lastRefresh != lastRefresh {
            self.lastRefresh = lastRefresh
        }
        if self.monitorError != nextError {
            self.monitorError = nextError
        }
        if self.errors != errors {
            self.errors = errors
        }
    }
}
