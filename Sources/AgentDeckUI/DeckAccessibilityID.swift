import Foundation

/// Stable accessibility identifiers shared by formal AgentDeck views and external UI tests.
public enum DeckAccessibilityID {
    public static let mainWindow = "agentdeck.mainWindow"

    // Onboarding Welcome
    public static let onboardingRoot = "onboarding.welcome.root"
    public static let onboardingTitle = "onboarding.welcome.title"
    public static let onboardingSkipButton = "onboarding.welcome.skipButton"
    public static let onboardingNextButton = "onboarding.welcome.nextButton"
    public static let onboardingFinishButton = "onboarding.welcome.finishButton"

    // Dashboard & Top Bar
    public static let dashboardRoot = "dashboard.root"
    public static let dashboardQuickSwitcherButton = "dashboard.toolbar.quickSwitcherButton"
    public static let dashboardAppearanceButton = "dashboard.toolbar.appearanceButton"
    public static let dashboardRefreshButton = "dashboard.toolbar.refreshButton"
    public static let dashboardSettingsButton = "dashboard.toolbar.settingsButton"
    public static let dashboardWorkspaceFilter = "dashboard.toolbar.workspaceFilter"
    public static let dashboardHostFilter = "dashboard.toolbar.hostFilter"
    public static let dashboardSortButton = "dashboard.toolbar.sortButton"
    public static let dashboardAttentionJumpButton = "dashboard.attention.jumpButton"
    public static let dashboardEmptyBanner = "dashboard.emptyState.banner"

    // Quick Switcher Floating Panel
    public static let quickSwitcherPanel = "quickSwitcher.panel"
    public static let quickSwitcherSearchField = "quickSwitcher.searchField"
    public static let quickSwitcherStatusHint = "quickSwitcher.statusHint"
    public static let quickSwitcherResultCount = "quickSwitcher.resultCount"
    public static let quickSwitcherCloseButton = "quickSwitcher.closeButton"

    public static func quickSwitcherRow(_ sessionID: String) -> String {
        "quickSwitcher.row.\(sessionID)"
    }

    // Dashboard Quick Start
    public static let dashboardQuickStartCard = "dashboard.quickStart.card"
    public static let dashboardQuickStartDismissButton = "dashboard.quickStart.dismissButton"

    // Settings Window & Leaf Controls
    public static let settingsWindow = "settings.window"
    public static let settingsSearchField = "settings.searchField"
    public static let settingsMenuBarLightFullScreenSearchResult = "settings.searchResult.menubar-light-full-screen"
    public static let settingsMenuBarLightHideInFullScreenToggle = "settings.macMenuBar.hideInFullScreenToggle"
    public static let settingsNotificationsToggle = "settings.general.notificationsToggle"
    public static let settingsAutoCheckUpdatesToggle = "settings.general.autoCheckUpdatesToggle"

    public static func settingsSearchResult(_ entryID: String) -> String {
        "settings.searchResult.\(entryID)"
    }

    public static func settingsSidebarPane(_ rawValue: String) -> String {
        "settings.sidebar.\(rawValue)"
    }

    // MADE90 Lighting Studio
    public static let lightingMade90PreviewStatus = "lighting.made90.previewStatus"
    public static let lightingMade90PreviewBar = "lighting.made90.previewBar"
    public static let lightingMade90PreviewDemoButton = "lighting.made90.previewDemoButton"
    public static let lightingMade90ResetButton = "lighting.made90.resetButton"
    public static let lightingMade90PresetStandard = "lighting.made90.preset.standard"
    public static let lightingMade90PresetFocus = "lighting.made90.preset.focus"
    public static let lightingMade90PresetMinimal = "lighting.made90.preset.minimal"
    public static let lightingMade90BrightnessReadout = "lighting.made90.brightnessReadout"

    // Menu Bar Status Item & Popover
    public static let menuBarStatusItem = "menuBar.statusItem"
    public static let menuBarPopoverPanel = "menuBar.popover.panel"
    public static let popoverOpenDashboardButton = "menuBar.popover.openDashboardButton"
    public static let popoverFocusHint = "menuBar.popover.focusHint"

    public static func popoverSessionRow(_ sessionID: String) -> String {
        "menuBar.popover.row.\(sessionID)"
    }

    // Dashboard Session Cards, Inspector, Draft Composer, Confirmation Sheet & Feedback Toast
    public static func dashboardSessionCard(_ sessionID: String) -> String {
        "session-deck-card-\(sessionID)"
    }

    public static let dashboardInspectorTitle = "dashboard.inspector.title"
    public static let dashboardInspectorStatus = "dashboard.inspector.status"
    public static let dashboardInspectorWorkspace = "dashboard.inspector.workspace"
    public static let dashboardInspectorHost = "dashboard.inspector.host"
    public static let dashboardInspectorMetadata = "dashboard.inspector.metadata"
    public static let dashboardInspectorWorkspacePath = "dashboard.inspector.workspacePath"
    public static let dashboardInspectorCalloutDetail = "dashboard.inspector.calloutDetail"

    public static let inspectorDraftEditor = "dashboard.inspector.draftEditor"
    public static let inspectorDraftTargetHint = "dashboard.inspector.draftTargetHint"
    public static let inspectorClearDraftButton = "dashboard.inspector.clearDraftButton"
    public static let inspectorSendButton = "dashboard.inspector.sendButton"

    public static let confirmationSheet = "confirmation.sheet"
    public static let confirmationTargetProject = "confirmation.targetProject"
    public static let confirmationTargetTitle = "confirmation.targetTitle"
    public static let confirmationPrompt = "confirmation.prompt"
    public static let confirmationCancelButton = "confirmation.cancelButton"
    public static let confirmationConfirmButton = "confirmation.confirmButton"

    public static let dashboardToastMessage = "dashboard.toast.message"
    public static let dashboardToastRetryButton = "dashboard.toast.retryButton"
    public static let dashboardToastDismissButton = "dashboard.toast.dismissButton"
}
