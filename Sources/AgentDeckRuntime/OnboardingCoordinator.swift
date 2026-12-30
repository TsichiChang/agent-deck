import AgentDeckDomain
import AppKit
import Combine
import Foundation

/// Implemented by the settings window's existing LaunchAtLoginManager.
@MainActor
public protocol OnboardingLoginManaging: ObservableObject where ObjectWillChangePublisher == ObservableObjectPublisher {
    var isEnabled: Bool { get }
    var requiresApproval: Bool { get }
    var statusNote: String? { get }
    func refresh()
    func setEnabled(_ enabled: Bool)
    func openLoginItemsSettings()
}

@MainActor
public final class OnboardingCoordinator: ObservableObject {
    public enum Step: Int, CaseIterable, Sendable {
        case harnesses = 1, lighting, installation
    }

    public enum MonitorPhase: Equatable, Sendable {
        case syncing, inspecting, ready, failed(String)
    }

    public enum QuickStart: Equatable, Sendable {
        case hidden, pending, completed
    }

    public enum Installation: Equatable, Sendable {
        case installed, development, relocate

        init(bundle: URL, home: URL) {
            let path = bundle.standardizedFileURL.pathComponents
            let userApps = home.appendingPathComponent("Applications").standardizedFileURL.pathComponents
            if bundle.pathExtension != "app" {
                self = .development
            } else if path.starts(with: ["/", "Applications"]) || path.starts(with: userApps) {
                self = .installed
            } else if path.contains(".build") || path.contains("DerivedData") {
                self = .development
            } else {
                // build.sh creates dist/AgentDeck.app directly under the source checkout.
                let parent = bundle.deletingLastPathComponent()
                let manifest = parent.deletingLastPathComponent().appendingPathComponent("Package.swift")
                self = parent.lastPathComponent == "dist" && FileManager.default.fileExists(atPath: manifest.path)
                    ? .development : .relocate
            }
        }
    }

    public enum Lighting: Hashable, Sendable {
        case mac, made90
    }

    public enum Item: Hashable, Sendable {
        case connect(DeckHarness), pair(DeckHarness), restart(DeckHarness), lighting, moveToApplications
    }

    @Published public private(set) var monitorPhase: MonitorPhase = .syncing { didSet { updateQuickStart() } }
    @Published public private(set) var projection: HarnessOnboardingProjection = .empty
    @Published public private(set) var selectedHarnesses: Set<DeckHarness> = []
    @Published public private(set) var setupPreview: HarnessPreviewConfirmation?
    @Published public private(set) var loginManager: (any OnboardingLoginManaging)?
    private var subscriptions = Set<AnyCancellable>()
    private var isPreparing = false
    private var mayAutoAdvance = true
    private var prepareMonitor: (() async throws -> HarnessCatalog)?
    @Published public private(set) var welcomeStep: Step? { didSet { updateQuickStart() } }
    private let store: DeckStore
    public let harnesses: HarnessOnboardingController

    @Published public private(set) var quickStart: QuickStart = .hidden
    private var completionTask: Task<Void, Never>?
    private let completionDuration: Duration
    private var hadPendingItems = false
    public let installation: Installation
    public let bundleURL: URL
    @Published public private(set) var t3Availability: T3AvailabilitySnapshot
    @Published public private(set) var isT3Enabled: Bool
    @Published public private(set) var quickStartDismissed: Bool
    @Published public private(set) var macLightEnabled: Bool
    @Published public private(set) var menuBarStyle: MenuBarDisplayStyle?

    @Published public private(set) var made90Detected: Bool
    @Published public private(set) var made90Conflict: Bool
    @Published public private(set) var made90Enabled: Bool
    @Published public private(set) var reduceTransparencyEnabled: Bool {
        didSet { updateQuickStart() }
    }
    @Published public private(set) var reminderChoice: OnboardingPreferences.ReminderChoice?

    public init(
        store: DeckStore,
        harnesses: HarnessOnboardingController,
        bundleURL: URL = Bundle.main.bundleURL,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        completionDuration: Duration = .seconds(2),
        reduceTransparency: @escaping @MainActor () -> Bool = {
            NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        }
    ) {
        made90Detected = store.made90Detected
        made90Conflict = store.made90Conflict
        made90Enabled = store.preferences.nativeAmbient && store.preferences.ambientEnabled
        reduceTransparencyEnabled = reduceTransparency()
        self.bundleURL = bundleURL
        self.installation = Installation(bundle: bundleURL, home: homeURL)
        self.completionDuration = completionDuration
        t3Availability = store.t3Availability
        isT3Enabled = store.isT3Enabled
        quickStartDismissed = store.preferences.onboarding.quickStartDismissed
        reminderChoice = store.preferences.onboarding.reminderChoice
        macLightEnabled = store.preferences.menuBarLightEnabled
        menuBarStyle = store.preferences.menuBarIconEnabled ? store.preferences.menuBarStyle : nil
        self.store = store
        self.harnesses = harnesses
        welcomeStep = store.preferences.onboarding.welcome == .new ? .harnesses : nil
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reduceTransparencyEnabled = reduceTransparency() }
            .store(in: &subscriptions)
        store.$made90Conflict.dropFirst().sink { [weak self] conflict in
            self?.made90Conflict = conflict
            self?.updateQuickStart()
        }.store(in: &subscriptions)
        store.$made90Detected.dropFirst().sink { [weak self] detected in
            self?.made90Detected = detected
            self?.updateQuickStart()
        }.store(in: &subscriptions)
        store.$t3Availability.dropFirst().sink { [weak self] availability in
            guard let self else { return }
            self.t3Availability = availability
            self.isT3Enabled = self.store.preferences.isT3Enabled(detectedAvailable: availability.isAvailable)
        }.store(in: &subscriptions)
        store.$preferences.dropFirst().sink { [weak self] preferences in
            guard let self else { return }
            self.macLightEnabled = preferences.menuBarLightEnabled
            self.menuBarStyle = preferences.menuBarIconEnabled ? preferences.menuBarStyle : nil
            self.made90Enabled = preferences.nativeAmbient && preferences.ambientEnabled
            self.isT3Enabled = preferences.isT3Enabled(detectedAvailable: self.t3Availability.isAvailable)
            self.quickStartDismissed = preferences.onboarding.quickStartDismissed
            self.reminderChoice = preferences.onboarding.reminderChoice
            self.updateQuickStart()
        }.store(in: &subscriptions)
        harnesses.restorePendingRestarts(store.preferences.onboarding.pendingRestarts)
        harnesses.shouldDeferLiveRefresh = { [weak self] in
            self?.setupPreview != nil
        }
        store.attachHarnessOnboarding(harnesses)
        store.onSetupRefreshRequested = { [weak self] in
            Task { [weak self] in await self?.refreshExternalSetup() }
        }
        harnesses.$pendingRestarts.sink { [weak store] pending in
            guard let store, store.preferences.onboarding.pendingRestarts != pending else { return }
            var state = store.preferences.onboarding
            state.pendingRestarts = pending
            store.edit(.onboarding(state))
        }.store(in: &subscriptions)
        harnesses.$report.sink { [weak self] report in
            guard let self, let report else { return }
            self.setupPreview = nil
            let eligible = report.harnesses.filter { $0.isDetectedLocally && $0.status != .installed }
            let known = Set(self.projection.unconfiguredHarnesses.map(\.harness))
            self.selectedHarnesses = Set(eligible.filter {
                known.contains($0.harness) ? self.selectedHarnesses.contains($0.harness) : $0.defaultSelected
            }.map(\.harness))
        }.store(in: &subscriptions)
        store.onboardingSlice.$projection.sink { [weak self] projection in
            guard let self else { return }
            self.projection = projection
            self.updateQuickStart()
            let awaitingAsyncPairingVerification = projection.detectedHarnesses.contains {
                $0.harness.hostMetadata.requiresAsyncPairingVerification
                    && $0.inspectionStatus == .installed
                    && !$0.hasLiveHeartbeat
            }
            if self.mayAutoAdvance, self.welcomeStep == .harnesses, self.setupPreview == nil,
               projection.hasInspectionReport, projection.detectedCount > 0,
               !projection.hasUnconfiguredLocalHarnesses, !projection.hasManualGuidance,
               !awaitingAsyncPairingVerification {
                self.showStep(.lighting)
            }
        }.store(in: &subscriptions)
    }

    public struct Checklist {
        public let connections: [HarnessLiveStatus]
        public let pairings: [HarnessLiveStatus]
        public let restarts: [HarnessLiveStatus]
        public let needsLighting: Bool
        public let needsRelocation: Bool

        public var remaining: [Item] {
            var items = connections.map { Item.connect($0.harness) }
            items += pairings.map { Item.pair($0.harness) }
            items += restarts.map { Item.restart($0.harness) }
            if needsLighting { items.append(.lighting) }
            if needsRelocation { items.append(.moveToApplications) }
            return items
        }
    }

    public var checklist: Checklist {
        Checklist(
            connections: projection.unconfiguredHarnesses,
            pairings: projection.detectedHarnesses.filter(\.needsPairing),
            restarts: projection.pendingRestartHarnesses.filter { !$0.needsPairing && !$0.isUnconfiguredLocally },
            needsLighting: !hasChosenReminder,
            needsRelocation: installation == .relocate
        )
    }

    public var remaining: [Item] { checklist.remaining }

    public var completedCount: Int {
        totalCount - remaining.count
    }

    public var totalCount: Int {
        // Installation, pairing and restart are successive steps for the same tool.
        let tools = Set(projection.detectedHarnesses.map(\.harness))
            .union(projection.pendingRestartHarnesses.map(\.harness))
        return tools.count + (installation == .development ? 1 : 2)
    }

    private func updateQuickStart() {
        guard monitorPhase == .ready, welcomeStep == nil, !quickStartDismissed else {
            completionTask?.cancel()
            if quickStart != .hidden { quickStart = .hidden }
            return
        }
        if !remaining.isEmpty {
            completionTask?.cancel()
            hadPendingItems = true
            if quickStart != .pending { quickStart = .pending }
        } else if hadPendingItems {
            hadPendingItems = false
            quickStart = .completed
            completionTask = Task { [weak self, completionDuration] in
                try? await Task.sleep(for: completionDuration)
                guard !Task.isCancelled else { return }
                self?.quickStart = .hidden
            }
        }
    }

    public func consumeFirstCloseHint() -> Bool {
        var state = store.preferences.onboarding
        guard store.preferences.menuBarIconEnabled, !state.firstCloseHintShown else { return false }
        state.firstCloseHintShown = true
        return store.edit(.onboarding(state))
    }

    public func dismissQuickStart() {
        var state = store.preferences.onboarding
        state.quickStartDismissed = true
        store.edit(.onboarding(state))
    }

    public func prepare(runtime: AgentMonitorRuntime) async {
        await prepare { try await runtime.prepareAsync().harnessCatalog }
    }

    public func prepare(_ synchronize: @escaping () async throws -> HarnessCatalog) async {
        guard !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }
        prepareMonitor = synchronize
        monitorPhase = .syncing
        do {
            let catalog = try await synchronize()
            guard !Task.isCancelled else { return }
            store.updateHarnessCatalog(catalog)
            monitorPhase = .inspecting
            // Settings can already be inspecting. refresh() intentionally ignores calls while busy.
            if harnesses.isBusy {
                for await busy in harnesses.$isBusy.values where !busy { break }
                guard !Task.isCancelled else { return }
                if harnesses.report == nil && harnesses.errorMessage == nil {
                    await harnesses.refresh()
                }
            } else {
                await harnesses.refresh()
            }
            guard !Task.isCancelled else { return }
            if let error = harnesses.errorMessage {
                monitorPhase = .failed(error)
            } else if projection.hasInspectionReport {
                monitorPhase = .ready
            } else {
                monitorPhase = .failed("未收到本机工具探测结果，请重试。")
            }
        } catch {
            guard !Task.isCancelled else { return }
            monitorPhase = .failed(error.localizedDescription)
        }
    }

    public func refreshExternalSetup() async {
        guard monitorPhase == .ready, !harnesses.isBusy,
              setupPreview == nil, harnesses.activePreviewConfirmation == nil else { return }
        await harnesses.refresh()
    }

    public func refreshDiscovery() async {
        store.refreshT3Availability()
        store.refreshMade90Detection()
        await refreshExternalSetup()
    }

    public func retry() async {
        if let prepareMonitor { await prepare(prepareMonitor) }
    }

    public func setSelected(_ harness: DeckHarness, _ selected: Bool) {
        guard projection.status(for: harness)?.isUnconfiguredLocally == true else { return }
        setupPreview = nil
        if selected { selectedHarnesses.insert(harness) }
        else { selectedHarnesses.remove(harness) }
    }

    private var setupTargets: [DeckHarness] {
        projection.unconfiguredHarnesses.map(\.harness).filter(selectedHarnesses.contains)
    }

    public func previewSetup() async {
        let targets = setupTargets
        // setup-rpc treats [] as “all”. Never pass an empty user selection.
        guard welcomeStep == .harnesses, monitorPhase == .ready, !targets.isEmpty, !harnesses.isBusy else { return }
        setupPreview = nil
        let confirmation = await harnesses.setupConfirmation(for: targets)
        guard welcomeStep == .harnesses, targets == setupTargets, !Task.isCancelled else { return }
        setupPreview = confirmation
    }

    public func dismissSetupPreview() {
        setupPreview = nil
        harnesses.resumeDeferredLiveRefreshIfNeeded()
    }

    @discardableResult
    public func confirmSetup(_ confirmation: HarnessPreviewConfirmation) async -> Bool {
        guard welcomeStep == .harnesses, !harnesses.isBusy, confirmation == setupPreview,
              confirmation.canConfirm, confirmation.operation == .setup,
              !setupTargets.isEmpty, confirmation.targetHarnesses == setupTargets else { return false }
        mayAutoAdvance = false // Keep the backup path and any restart instructions visible.
        let replacement = await harnesses.apply(confirmation)
        if setupPreview == confirmation { setupPreview = replacement }
        return harnesses.errorMessage == nil
    }

    public func showStep(_ step: Step) {
        setupPreview = nil
        mayAutoAdvance = false
        welcomeStep = step
    }

    public func reopenWelcome() {
        mayAutoAdvance = false
        welcomeStep = .harnesses
    }

    public func skipWelcome() {
        closeWelcome(.skipped)
    }

    public func finishWelcome() {
        closeWelcome(.completed)
    }

    private func closeWelcome(_ result: OnboardingPreferences.Welcome) {
        guard welcomeStep != nil else { return }
        setupPreview = nil
        var state = store.preferences.onboarding
        if state.welcome == .new || result == .completed {
            state.welcome = result
            store.edit(.onboarding(state))
        }
        welcomeStep = nil
    }
}

extension OnboardingCoordinator {
    private var hasChosenReminder: Bool {
        if canPreviewKeyboard || (macLightEnabled && !reduceTransparencyEnabled) { return true }
        switch reminderChoice {
        case .menuBarDot: return menuBarStyle?.showsDot == true
        case .skip: return true
        case nil: return false
        }
    }

    public func chooseReminder(_ choice: OnboardingPreferences.ReminderChoice) {
        store.edit(.onboardingReminder(choice))
    }

    public var canPreviewKeyboard: Bool { made90Detected && made90Enabled && !made90Conflict }

    public func refreshKeyboard() { store.refreshMade90Detection() }

    public var lightingOptions: [Lighting] {
        made90Detected ? [.mac, .made90] : [.mac]
    }

    public var transparencyGuidance: String? {
        reduceTransparencyEnabled
            ? "已开启「降低透明度」，系统已隐藏灯带。你可以使用菜单栏状态光点，原有灯带设置会保留。"
            : nil
    }

    public func setLighting(_ surface: Lighting, enabled: Bool) {
        switch surface {
        case .mac:
            store.edit(.menuBarLightEnabled(enabled))
        case .made90:
            guard made90Detected else { return }
            if enabled, !store.preferences.ambientEnabled, !store.edit(.ambientEnabled(true)) { return }
            store.edit(.nativeAmbient(enabled))
        }
    }

    public func previewLighting(_ surface: Lighting, duration: Duration = .seconds(3)) {
        switch surface {
        case .mac:
            guard !reduceTransparencyEnabled else { return }
            store.previewMenuBarLight(.working, duration: duration)
        case .made90:
            guard canPreviewKeyboard else { return }
            store.previewAmbient(.transitionDemo())
        }
    }
}

extension OnboardingCoordinator {
    public func bindLoginManager(_ manager: any OnboardingLoginManaging) {
        manager.refresh()
        loginManager = manager
    }
}
