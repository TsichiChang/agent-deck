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
    public static let dashboardSortButton = "dashboard.toolbar.sortButton"
    public static let dashboardEmptyBanner = "dashboard.emptyState.banner"

    // Dashboard Quick Start
    public static let dashboardQuickStartCard = "dashboard.quickStart.card"
    public static let dashboardQuickStartDismissButton = "dashboard.quickStart.dismissButton"
}
