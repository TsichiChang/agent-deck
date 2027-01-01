import AgentDeckDomain
import AgentDeckRuntime
import AppKit
import Darwin
import SwiftUI

/// Narrow control contract for external ambient hardware lighting surfaces wired into `DeckAppDelegate`.
@MainActor
public protocol DeckAmbientControlling: AnyObject {
    func bind(to store: DeckStore, isWindowVisible: @escaping () -> Bool)
    func syncNow()
    func triggerPreview(_ request: AmbientPreviewRequest, config: AmbientLightingConfig)
    func stopSynchronously()
}

extension Made90LightingAdapter: DeckAmbientControlling {
    public func stopSynchronously() {
        stopSynchronously(timeoutMilliseconds: 400)
    }
}

/// Dependency container for `DeckAppDelegate`, allowing both production launches (`live(launchContext:)`)
/// and isolated hosts to share the exact same window, menus, onboarding, store, and lifecycle wiring.
@MainActor
public struct DeckAppRuntimeDependencies {
    public let isIsolatedProfile: Bool
    public let autoUpdateEnabled: Bool
    public let loginItemMutationEnabled: Bool
    public let settingsWindowFrameAutosaveName: String
    public let userDefaults: UserDefaults
    public let homeDirectory: String
    public let defaultProjectPath: String?
    public let monitorService: any AgentMonitorStreaming
    public let setT3AcpScanEnabled: @MainActor (Bool) -> Void
    public let setupService: any AgentMonitorSetupServing
    public let prepareOnboardingCatalog: @Sendable () async throws -> HarnessCatalog
    public let t3Host: T3HostAdapter
    public let hostResolver: any SessionHostResolving
    public let hostRouter: any HostRouting
    public let actionPerformers: [any HostActionPerforming]?
    public let preferenceStore: any PreferenceStoring
    public let harnessCatalog: HarnessCatalog
    public let harnessCatalogProvider: (@Sendable () -> HarnessCatalog)?
    public let made90PresenceProbe: Made90PresenceProbe
    public let hotkeyBackend: any HotkeyPlatformBackend
    public let systemPermissionsEnabled: Bool
    public let allowTCCReset: Bool
    public let activationPolicyOverride: NSApplication.ActivationPolicy?
    public let makeUpdater: @MainActor (@escaping @MainActor () -> Void) -> AppUpdater
    public let ambientController: (any DeckAmbientControlling)?
    public let cleanup: () -> Void

    public init(
        isIsolatedProfile: Bool,
        autoUpdateEnabled: Bool,
        loginItemMutationEnabled: Bool,
        settingsWindowFrameAutosaveName: String,
        userDefaults: UserDefaults,
        homeDirectory: String,
        defaultProjectPath: String?,
        monitorService: any AgentMonitorStreaming,
        setT3AcpScanEnabled: @escaping @MainActor (Bool) -> Void,
        setupService: any AgentMonitorSetupServing,
        prepareOnboardingCatalog: @escaping @Sendable () async throws -> HarnessCatalog,
        t3Host: T3HostAdapter,
        hostResolver: any SessionHostResolving,
        hostRouter: any HostRouting,
        actionPerformers: [any HostActionPerforming]? = nil,
        preferenceStore: any PreferenceStoring,
        harnessCatalog: HarnessCatalog = .bundledDefault,
        harnessCatalogProvider: (@Sendable () -> HarnessCatalog)? = nil,
        made90PresenceProbe: Made90PresenceProbe,
        hotkeyBackend: any HotkeyPlatformBackend,
        systemPermissionsEnabled: Bool = true,
        allowTCCReset: Bool = false,
        activationPolicyOverride: NSApplication.ActivationPolicy? = nil,
        makeUpdater: @escaping @MainActor (@escaping @MainActor () -> Void) -> AppUpdater,
        ambientController: (any DeckAmbientControlling)?,
        cleanup: @escaping () -> Void
    ) {
        self.isIsolatedProfile = isIsolatedProfile
        self.autoUpdateEnabled = autoUpdateEnabled
        self.loginItemMutationEnabled = loginItemMutationEnabled
        self.settingsWindowFrameAutosaveName = settingsWindowFrameAutosaveName
        self.userDefaults = userDefaults
        self.homeDirectory = homeDirectory
        self.defaultProjectPath = defaultProjectPath
        self.monitorService = monitorService
        self.setT3AcpScanEnabled = setT3AcpScanEnabled
        self.setupService = setupService
        self.prepareOnboardingCatalog = prepareOnboardingCatalog
        self.t3Host = t3Host
        self.hostResolver = hostResolver
        self.hostRouter = hostRouter
        self.actionPerformers = actionPerformers
        self.preferenceStore = preferenceStore
        self.harnessCatalog = harnessCatalog
        self.harnessCatalogProvider = harnessCatalogProvider
        self.made90PresenceProbe = made90PresenceProbe
        self.hotkeyBackend = hotkeyBackend
        self.systemPermissionsEnabled = systemPermissionsEnabled
        self.allowTCCReset = allowTCCReset
        self.activationPolicyOverride = activationPolicyOverride
        self.makeUpdater = makeUpdater
        self.ambientController = ambientController
        self.cleanup = cleanup
    }

    public static func live(launchContext: AppLaunchContext) -> DeckAppRuntimeDependencies {
        let monitorRuntime = launchContext.makeMonitorRuntime()
        let monitorService = monitorRuntime.makeMonitorService(
            options: launchContext.makeMonitorOptions()
        )
        let t3Host = launchContext.makeT3HostAdapter()
        let ambient: (any DeckAmbientControlling)? = launchContext.hardwareLightingEnabled
            ? Made90LightingAdapter()
            : nil

        return DeckAppRuntimeDependencies(
            isIsolatedProfile: launchContext.isIsolatedProfile,
            autoUpdateEnabled: launchContext.autoUpdateEnabled,
            loginItemMutationEnabled: launchContext.loginItemMutationEnabled,
            settingsWindowFrameAutosaveName: launchContext.settingsWindowFrameAutosaveName,
            userDefaults: launchContext.userDefaults,
            homeDirectory: launchContext.homeDirectory,
            defaultProjectPath: launchContext.resolvedProjectPath,
            monitorService: monitorService,
            setT3AcpScanEnabled: { enabled in
                monitorService.setT3AcpScanEnabled(enabled)
            },
            setupService: monitorRuntime.makeSetupService(),
            prepareOnboardingCatalog: { [monitorRuntime] in
                try await monitorRuntime.prepareAsync().harnessCatalog
            },
            t3Host: t3Host,
            hostResolver: launchContext.makeHostResolver(t3Host: t3Host),
            hostRouter: HostRouter(t3Host: t3Host),
            actionPerformers: nil,
            preferenceStore: launchContext.makePreferenceStore(),
            harnessCatalog: monitorRuntime.harnessCatalog,
            harnessCatalogProvider: { [monitorRuntime] in monitorRuntime.harnessCatalog },
            made90PresenceProbe: launchContext.made90PresenceProbe,
            hotkeyBackend: launchContext.makeHotkeyBackend(),
            systemPermissionsEnabled: true,
            allowTCCReset: launchContext.tccResetEnabled,
            makeUpdater: { onTerminate in
                launchContext.makeUpdater(onTerminateForInstall: onTerminate)
            },
            ambientController: ambient,
            cleanup: {
                _ = launchContext.cleanup()
            }
        )
    }
}

@MainActor
public final class DeckAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    @MainActor
    private struct AppSession {
        let store: DeckStore
        let window: NSWindow
        let menuBar: MenuBarController
        let settingsWindow: SettingsWindowController
        let onboarding: OnboardingCoordinator
        let updater: AppUpdater
        let hotkeyCenter: HotkeyCenter
        let quickSwitcher: QuickSwitcherPanelController
        let commandConfirmationPanel: CommandConfirmationPanelController
        let notifications: DeckNotificationService
        var lastT3AcpScanEnabled: Bool
    }

    private let dependencies: DeckAppRuntimeDependencies
    private let deckUI = DeckViewState()
    private let permissions: DeckPermissionsMonitor
    private let windowVisibility = DeckWindowVisibility(isVisible: false)
    private let ambient: (any DeckAmbientControlling)?
    private var session: AppSession?
    private var catalogSyncTask: Task<Void, Never>?
    private var signalSources: [any DispatchSourceSignal] = []

    public init(dependencies: DeckAppRuntimeDependencies) {
        self.dependencies = dependencies
        if dependencies.systemPermissionsEnabled {
            self.permissions = DeckPermissionsMonitor(allowTCCReset: dependencies.allowTCCReset)
        } else {
            self.permissions = DeckPermissionsMonitor(
                initialSnapshot: DeckPermissionSnapshot(
                    accessibility: .granted,
                    notifications: .unavailable
                ),
                probes: DeckPermissionProbes(
                    checkAccessibility: { true },
                    hasBundleIdentifier: { false },
                    checkNotifications: { completion in completion(.unavailable) }
                ),
                allowTCCReset: false
            )
        }
        self.ambient = dependencies.ambientController
        super.init()
    }

    public func installTerminationSignalHandlers() {
        guard dependencies.isIsolatedProfile, signalSources.isEmpty else { return }
        for sig in [SIGINT, SIGTERM] {
            Darwin.signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                Task { @MainActor [weak self] in
                    self?.shutdownForTerminationSignal()
                    Darwin.exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        let store = DeckStore(
            monitor: dependencies.monitorService,
            t3Host: dependencies.t3Host,
            persistence: dependencies.preferenceStore,
            defaultProject: dependencies.defaultProjectPath,
            hostResolver: dependencies.hostResolver,
            hostRouter: dependencies.hostRouter,
            harnessCatalog: dependencies.harnessCatalog,
            actionPerformers: dependencies.actionPerformers,
            harnessCatalogProvider: dependencies.harnessCatalogProvider,
            made90PresenceProbe: dependencies.made90PresenceProbe
        )
        syncActivationPolicy(menuBarIconEnabled: store.preferences.menuBarIconEnabled, activateIfNeeded: false)
        let initialT3AcpScanEnabled = store.isT3Enabled
        dependencies.setT3AcpScanEnabled(initialT3AcpScanEnabled)

        let harnessOnboarding = HarnessOnboardingController(service: dependencies.setupService)
        let onboarding = OnboardingCoordinator(
            store: store,
            harnesses: harnessOnboarding,
            homeURL: URL(fileURLWithPath: dependencies.homeDirectory, isDirectory: true)
        )
        let hosting = NSHostingController(
            rootView: DeckView(
                store: store,
                onboarding: onboarding,
                ui: deckUI,
                visibility: windowVisibility,
                permissions: permissions,
                onOpenQuickSwitcher: { [weak self] in self?.session?.quickSwitcher.show() },
                onOpenSettings: { [weak self] pane in self?.openSettings(pane: pane) }
            ).defaultAppStorage(dependencies.userDefaults)
        )
        let window = NSWindow(contentViewController: hosting)
        window.delegate = self
        window.title = "AgentDeck"
        window.setAccessibilityIdentifier(DeckAccessibilityID.mainWindow)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbar = NSToolbar()
        window.toolbarStyle = .unified
        window.titlebarSeparatorStyle = .none
        window.setContentSize(DeckWindowLayout.defaultContentSize)
        window.minSize = DeckWindowLayout.minimumContentSize
        window.isReleasedWhenClosed = false
        window.center()

        let hotkeyCenter = HotkeyCenter(
            store: store,
            backend: dependencies.hotkeyBackend
        )
        let quickSwitcher = QuickSwitcherPanelController(
            store: store,
            userDefaults: dependencies.userDefaults
        )
        let commandConfirmationPanel = CommandConfirmationPanelController(
            store: store,
            userDefaults: dependencies.userDefaults
        )
        let updater = dependencies.makeUpdater { NSApp.terminate(nil) }
        let notifications = DeckNotificationService(
            currentPermissionGranted: { [permissions] in permissions.snapshot.notifications.isGranted },
            refreshPermissionsForced: { [permissions] in permissions.refresh(force: true) },
            onErrorMessage: { [weak store] message in store?.message = message }
        )

        let menuBar = MenuBarController(
            store: store,
            permissions: permissions,
            updater: updater,
            actions: .init(
                openDashboard: { [weak self] in self?.openMainWindow() },
                openWelcome: { [weak self] in self?.openWelcome() },
                openQuickSwitcher: { [weak self] in self?.session?.quickSwitcher.show() },
                inspectSession: { [weak self] targetSession in
                    guard let self, let appSession = self.session else { return }
                    appSession.store.selectSession(targetSession.id, acknowledge: false)
                    self.deckUI.newMode = false
                    self.openMainWindow()
                },
                prepareCommand: { [weak self] targetSession, prompt in
                    guard let self, let appSession = self.session else { return }
                    self.deckUI.newMode = false
                    appSession.store.prepareSend(to: targetSession, prompt: prompt)
                    self.openMainWindow()
                },
                openSettings: { [weak self] pane, entryID in
                    self?.openSettings(pane: pane, highlight: entryID)
                },
                openUpdates: { [weak self] triggerCheck in self?.openUpdates(triggerCheck: triggerCheck) },
                quit: { [weak self] in self?.quit() }
            ),
            userDefaults: dependencies.userDefaults
        )

        let settingsWindow = SettingsWindowController(
            store: store,
            permissions: permissions,
            hotkeyCenter: hotkeyCenter,
            harnessOnboarding: harnessOnboarding,
            updater: updater,
            screenInventory: menuBar.screenInventory,
            userDefaults: dependencies.userDefaults,
            frameAutosaveName: dependencies.settingsWindowFrameAutosaveName,
            loginItemMutationEnabled: dependencies.loginItemMutationEnabled,
            onOpenQuickSwitcher: { [weak self] in self?.session?.quickSwitcher.show() }
        )

        settingsWindow.bindLoginManager(to: onboarding)

        let handleAnyVisibilityChange: (Bool) -> Void = { [weak self] visible in
            guard let self, visible else { return }
            self.ambient?.syncNow()
        }
        menuBar.onVisibilityChanged = handleAnyVisibilityChange
        settingsWindow.onVisibilityChanged = handleAnyVisibilityChange
        quickSwitcher.onVisibilityChanged = handleAnyVisibilityChange

        permissions.onSnapshotChanged = { [weak self] snapshot in
            self?.session?.notifications.syncPermissionSnapshot(snapshot)
        }

        store.isWindowVisible = { [weak self] in
            self?.isAnyUIVisible() ?? false
        }
        ambient?.bind(to: store, isWindowVisible: { [weak self] in
            self?.isAnyUIVisible() ?? false
        })
        store.preferencesChanged = { [weak self] in
            self?.updatePreferences()
        }
        store.didTransition = { [weak self] transitionedSession in
            self?.session?.notifications.notify(transitionedSession)
        }
        store.ambientPreviewRequested = { [weak self] request in
            guard let self, let appSession = self.session else { return }
            self.ambient?.triggerPreview(request, config: appSession.store.preferences.lighting)
        }
        hotkeyCenter.onSummonQuickSwitcher = { [weak self] in
            self?.session?.quickSwitcher.toggle()
        }
        hotkeyCenter.onToggleDashboard = { [weak self] in
            self?.toggleDashboard()
        }
        hotkeyCenter.onInspectAttention = { [weak self] in
            self?.deckUI.newMode = false
            self?.openMainWindow()
        }
        hotkeyCenter.onPresentCommandConfirmation = { [weak self] intent in
            guard let self, let appSession = self.session else { return }
            if self.windowVisibility.isVisible {
                self.openMainWindow()
            } else {
                appSession.commandConfirmationPanel.present(intent: intent)
            }
        }

        self.session = AppSession(
            store: store,
            window: window,
            menuBar: menuBar,
            settingsWindow: settingsWindow,
            onboarding: onboarding,
            updater: updater,
            hotkeyCenter: hotkeyCenter,
            quickSwitcher: quickSwitcher,
            commandConfirmationPanel: commandConfirmationPanel,
            notifications: notifications,
            lastT3AcpScanEnabled: initialT3AcpScanEnabled
        )

        permissions.refresh()
        updatePreferences(requestPermission: false)
        menuBar.updateStatusItem(force: true)
        if onboarding.welcomeStep != nil || store.preferences.openWindowOnLaunch {
            showDashboard()
        }
        syncWindowVisibility()
        store.startMonitoring()
        let prepareCatalog = dependencies.prepareOnboardingCatalog
        catalogSyncTask = Task {
            await onboarding.prepare(prepareCatalog)
        }
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()

        // App Menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "AgentDeck")
        appMenu.addItem(withTitle: "控制台", action: #selector(openMainWindow), keyEquivalent: "o")
        appMenu.addItem(withTitle: "显示快速开始引导…", action: #selector(openWelcome), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: "搜索会话…", action: #selector(openQuickSwitcherMenuAction), keyEquivalent: "")
        appMenu.addItem(withTitle: "设置…", action: #selector(openSettingsMenuAction), keyEquivalent: ",")
        appMenu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdatesMenuAction), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 AgentDeck", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "全部显示", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 AgentDeck", action: #selector(quit), keyEquivalent: "q")
        for item in appMenu.items where item.target == nil && (item.action == #selector(openMainWindow) || item.action == #selector(openQuickSwitcherMenuAction) || item.action == #selector(openSettingsMenuAction) || item.action == #selector(checkForUpdatesMenuAction) || item.action == #selector(quit)) {
            item.target = self
        }
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        // Edit Menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // View Menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "显示")
        let refreshItem = viewMenu.addItem(withTitle: "刷新会话和工作区", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        viewItem.submenu = viewMenu
        mainMenu.addItem(viewItem)

        // Window Menu
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
        NSApp.windowsMenu = windowMenu
    }

    private func isAnyUIVisible() -> Bool {
        guard let session else { return windowVisibility.isVisible }
        return windowVisibility.isVisible
            || session.menuBar.isPanelVisible
            || session.settingsWindow.isVisible
            || session.quickSwitcher.isVisible
    }

    private func syncWindowVisibility() {
        guard let window = session?.window else { return }
        let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) && !NSApp.isHidden
        let wasVisible = windowVisibility.isVisible
        windowVisibility.update(visible)
        if visible && !wasVisible {
            ambient?.syncNow()
        }
    }

    public func windowDidChangeOcclusionState(_ notification: Notification) { syncWindowVisibility() }
    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Only the close button and performClose (⌘W) should consume the one-time hint.
        guard let session, sender === session.window else { return true }
        session.onboarding.skipWelcome()
        if session.onboarding.consumeFirstCloseHint() {
            session.menuBar.showFirstCloseHint()
        }
        return true
    }

    public func windowWillClose(_ notification: Notification) { windowVisibility.update(false) }
    public func windowDidMiniaturize(_ notification: Notification) { windowVisibility.update(false) }
    public func windowDidDeminiaturize(_ notification: Notification) { syncWindowVisibility() }
    public func applicationDidHide(_ notification: Notification) { windowVisibility.update(false) }
    public func applicationDidUnhide(_ notification: Notification) { syncWindowVisibility() }
    public func applicationDidBecomeActive(_ notification: Notification) {
        permissions.refresh()
        session?.store.refreshMade90Detection()
        session?.onboarding.loginManager?.refresh()
        Task { [weak self] in await self?.session?.onboarding.refreshExternalSetup() }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showDashboard()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    private func syncActivationPolicy(menuBarIconEnabled: Bool, activateIfNeeded: Bool) {
        let desired: NSApplication.ActivationPolicy = dependencies.activationPolicyOverride
            ?? (menuBarIconEnabled ? .accessory : .regular)
        guard NSApp.activationPolicy() != desired else { return }
        let wasActive = NSApp.isActive
        let frontWindow = NSApp.keyWindow ?? NSApp.mainWindow
        NSApp.setActivationPolicy(desired)
        if activateIfNeeded && wasActive {
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                frontWindow?.makeKeyAndOrderFront(nil)
            }
        }
    }

    @objc private func openMainWindow() {
        session?.onboarding.skipWelcome()
        showDashboard()
    }

    @objc private func openWelcome() {
        showDashboard()
        session?.onboarding.reopenWelcome()
    }

    @objc private func openQuickSwitcherMenuAction() {
        session?.quickSwitcher.toggle()
    }

    private func toggleDashboard() {
        guard let session else { return }
        if session.window.isVisible && session.window.isKeyWindow && !NSApp.isHidden {
            session.window.orderOut(nil)
            windowVisibility.update(false)
        } else {
            openMainWindow()
        }
    }

    private func showDashboard() {
        guard let session else { return }
        session.menuBar.hideFirstCloseHint()
        let wasVisible = session.window.isVisible
        NSApp.activate(ignoringOtherApps: true)
        session.window.makeKeyAndOrderFront(nil)
        // Keep explicit focus when raising an existing window or resuming an edit.
        if !wasVisible, !(session.window.firstResponder is NSTextView) {
            session.window.makeFirstResponder(nil)
        }
        syncWindowVisibility()
    }

    @objc private func openSettingsMenuAction() {
        openSettings(pane: nil)
    }

    @objc private func checkForUpdatesMenuAction() {
        openUpdates(triggerCheck: true)
    }

    private func openSettings(pane: SettingsPane?, highlight entryID: String? = nil) {
        session?.settingsWindow.open(pane: pane, highlight: entryID)
    }

    private func openUpdates(triggerCheck: Bool) {
        guard let session else { return }
        session.settingsWindow.open(pane: .general, highlight: SettingsSearchID.softwareUpdates)
        if triggerCheck, !session.updater.isBusy, session.updater.availableUpdate == nil {
            Task { await session.updater.checkForUpdates(manual: true) }
        }
    }

    @objc private func refresh() { session?.store.input(.refresh) }
    @objc private func quit() { NSApp.terminate(nil) }

    private func updatePreferences(requestPermission: Bool = true) {
        guard let session else { return }
        syncActivationPolicy(
            menuBarIconEnabled: session.store.preferences.menuBarIconEnabled,
            activateIfNeeded: requestPermission
        )
        session.hotkeyCenter.sync()
        session.updater.setAutomaticChecksEnabled(
            dependencies.autoUpdateEnabled && session.store.preferences.autoCheckUpdates
        )
        let currentT3Enabled = session.store.isT3Enabled
        if currentT3Enabled != session.lastT3AcpScanEnabled {
            self.session?.lastT3AcpScanEnabled = currentT3Enabled
            dependencies.setT3AcpScanEnabled(currentT3Enabled)
            session.store.restartMonitoring()
        }
        session.notifications.updateEnabled(
            session.store.preferences.notifications,
            requestPermission: requestPermission
        )
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    public func applicationWillTerminate(_ notification: Notification) {
        teardownSessionAndProfile()
    }

    private func shutdownForTerminationSignal() {
        teardownSessionAndProfile()
    }

    package func teardownForTesting() {
        teardownSessionAndProfile()
    }

    private func teardownSessionAndProfile() {
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()
        catalogSyncTask?.cancel()
        catalogSyncTask = nil
        if let session {
            session.updater.stop()
            session.quickSwitcher.close()
            session.commandConfirmationPanel.close()
            session.menuBar.shutdown()
            ambient?.stopSynchronously()
            session.store.stopMonitoring(synchronously: true)
            session.hotkeyCenter.endRecording()
            session.hotkeyCenter.unregisterAll()
            self.session = nil
        } else {
            ambient?.stopSynchronously()
        }
        dependencies.cleanup()
    }
}
