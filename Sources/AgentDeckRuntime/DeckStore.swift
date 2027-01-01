import AgentDeckDomain
import Combine
import Foundation

@MainActor
package protocol ReminderClock {
    var now: Date { get }
    func schedule(at date: Date, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable
    func schedule(after duration: Duration, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable
}

private struct SystemReminderClock: ReminderClock {
    var now: Date { Date() }

    func schedule(at date: Date, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + max(0, date.timeIntervalSinceNow))
        timer.setEventHandler { MainActor.assumeIsolated { action() } }
        timer.resume()
        return AnyCancellable { timer.cancel() }
    }

    func schedule(after duration: Duration, _ action: @escaping @MainActor @Sendable () -> Void) -> AnyCancellable {
        let deadline = ContinuousClock.now.advanced(by: duration)
        let task = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            guard !Task.isCancelled else { return }
            action()
        }
        return AnyCancellable { task.cancel() }
    }
}

@MainActor
public final class DeckStore: ObservableObject {
    private struct RegisteredDisplaySurface {
        let id: String
        weak var surface: (any DisplaySurface)?
    }

    private final class AsyncPreferenceErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var latestError: (any Error)?

        func store(_ error: any Error) {
            lock.withLock { latestError = error }
        }

        func take() -> (any Error)? {
            lock.withLock {
                defer { latestError = nil }
                return latestError
            }
        }
    }

    @Published public private(set) var preferences: DeckPreferences
    @Published public private(set) var t3Availability: T3AvailabilitySnapshot
    @Published public private(set) var made90Detected: Bool
    @Published private(set) var made90Conflict: Bool {
        didSet { preferencesSlice.made90Conflict = made90Conflict }
    }
    @Published public private(set) var discoveredProjects: [DeckProject] = []
    @Published public private(set) var boardState: SessionBoardState = .empty
    @Published public private(set) var surfaceSnapshot: DeckSurfaceSnapshot = .empty
    public let dashboardSurface = DashboardSurfaceModel()
    public let preferencesSlice: DeckPreferencesSlice
    public let commandGateSlice: CommandGateSlice
    public let feedbackBannerSlice: FeedbackBannerSlice
    public let monitorStatusSlice: MonitorStatusSlice
    public let onboardingSlice = HarnessOnboardingSlice()
    public var onboardingProjection: HarnessOnboardingProjection { onboardingSlice.projection }
    public private(set) var keyIndicators: [DeckKeyCode: DeckKeyIndicator] = [:]

    public var filter: UUID? {
        get { boardState.projectFilter }
        set { setProjectFilter(newValue) }
    }
    public var hostFilter: DeckHostKind? {
        get { boardState.hostFilter }
        set { setHostFilter(newValue) }
    }
    public var harnessFilter: DeckHarness? {
        get { boardState.harnessFilter }
        set { setHarnessFilter(newValue) }
    }

    public func setProjectFilter(_ projectID: UUID?) {
        applyBoardMutation(engine.setProjectFilter(projectID))
    }

    public func setHostFilter(_ hostKind: DeckHostKind?) {
        applyBoardMutation(engine.setHostFilter(hostKind))
    }

    public func setHarnessFilter(_ harness: DeckHarness?) {
        applyBoardMutation(engine.setHarnessFilter(harness))
    }

    public var selectedID: String? { boardState.selectedSessionID }
    public var sessions: [DeckSession] { boardState.sessions }
    @Published public private(set) var isMonitorConnected = false
    public var isSending: Bool { hostActionCoordinator.isSending }
    public var intent: ActionIntent? { hostActionCoordinator.intent }
    @Published public private(set) var errors: [String] = []
    @Published public private(set) var lastRefresh: Date?
    @Published public var message: String? {
        didSet {
            preferenceBanner = nil
            feedbackBannerSlice.update(message: message)
        }
    }
    @Published public var hotkeyMessage: String? {
        didSet { feedbackBannerSlice.update(hotkeyMessage: hotkeyMessage) }
    }
    @Published public var ambientMessage = "灯带同步已关闭。" {
        didSet { feedbackBannerSlice.update(ambientMessage: ambientMessage) }
    }
    public let ambientLive = AmbientLiveState()

    private let monitor: any AgentMonitorStreaming
    private let t3Host: T3HostAdapter
    private let hostResolver: any SessionHostResolving
    private let hostRouter: any HostRouting
    private let persistence: any PreferenceStoring
    private let readStateWriter: SerializedReadStateWriter
    private let preferenceWriteErrors = AsyncPreferenceErrorBox()
    private let harnessCatalogProvider: (@Sendable () -> HarnessCatalog)?
    private let made90PresenceProbe: Made90PresenceProbe
    private var probedMade90Detected: Bool
    private var controllerMade90Conflict = false
    private let anchorCoordinator = AnchorCoordinator()
    private let hostActionCoordinator: HostActionCoordinator
    private var lastDeliveredAction: ActionIntent?
    private var attentionNavigator = AttentionQueueNavigator()
    private var engine: SessionStateEngine
    package var reminderClock: any ReminderClock = SystemReminderClock()
    private var reminderTimer: (deadline: Date, token: AnyCancellable)?
    private var monitorTask: Task<Void, Never>?
    private var checkedTurns: Set<CodexTurnLookup.Key> = []
    private var turnLookups: [CodexTurnLookup.Key: (request: CodexTurnLookup, task: Task<Void, Never>)] = [:]
    private struct PendingScan {
        let snapshot: MonitorSnapshot
        let resolution: Task<ResolvedSnapshotHosts?, Never>
        let generation: UInt64
    }
    private var pendingScans: [PendingScan] = []
    private var hostResolutionTask: Task<Void, Never>?
    private var contextReapplyTask: Task<Bool, Never>?
    private var hostVisitTask: Task<Void, Never>?
    private var discoveredProjectsTask: Task<Void, Never>?
    private var t3AvailabilityTask: Task<Void, Never>?
    private var made90DetectionTask: Task<Void, Never>?
    private var monitorTaskGeneration: UInt64 = 0
    private var hostResolutionGeneration: UInt64 = 0
    private var disconnectedSnapshotGeneration: UInt64?
    private var discoveredProjectsGeneration: UInt64 = 0
    private var t3AvailabilityGeneration: UInt64 = 0
    private var made90DetectionGeneration: UInt64 = 0
    private var monitoringRequested = false
    private var ambientHardwareCancellable: AnyCancellable?
    var onSetupRefreshRequested: (() -> Void)?
    private weak var harnessOnboarding: HarnessOnboardingController?
    private var onboardingProjectionCancellable: AnyCancellable?
    private var lastDesktopWarning: String?
    private var surfaces: [RegisteredDisplaySurface] = []

    public var isWindowVisible: () -> Bool = { true }
    public var didUpdate: (() -> Void)?
    public var didTransition: ((DeckSession) -> Void)?
    public var preferencesChanged: (() -> Void)?
    private var screenLightTrial: ScreenLightTrial?
    private var menuBarPreviewTimer: AnyCancellable?
    public var ambientPreviewRequested: ((AmbientPreviewRequest) -> Void)?
    var discoverProjectsOverride: (@Sendable () async -> [DeckProject])?
    var hostVisitPollBaseInterval: Duration = .seconds(1)

    public init(
        monitor: any AgentMonitorStreaming = NoopAgentMonitorStream(),
        t3Host: T3HostAdapter = .noop(),
        persistence: any PreferenceStoring,
        defaultProject: String?,
        hostResolver: any SessionHostResolving = PassthroughHostResolver(),
        hostRouter: any HostRouting = NoopHostRouter(),
        readStateStore: (any SessionReadStateStoring)? = nil,
        harnessCatalog: HarnessCatalog = .bundledDefault,
        actionPerformers: [any HostActionPerforming]? = nil,
        harnessCatalogProvider: (@Sendable () -> HarnessCatalog)? = nil,
        made90PresenceProbe: Made90PresenceProbe = .constant(false)
    ) {
        self.monitor = monitor
        self.t3Host = t3Host
        let performers = actionPerformers ?? [t3Host]
        self.hostActionCoordinator = HostActionCoordinator(
            actionPerformers: performers,
            hostRouter: hostRouter,
            t3Host: t3Host
        )
        self.persistence = persistence
        self.hostResolver = hostResolver
        self.hostRouter = hostRouter
        self.harnessCatalogProvider = harnessCatalogProvider
        self.made90PresenceProbe = made90PresenceProbe
        let initialT3Availability = t3Host.detectAvailability()
        self.t3Availability = initialT3Availability
        let candidateCount = made90PresenceProbe.candidateCount()
        let initialMade90Detected = candidateCount > 0
        self.made90Conflict = candidateCount > 1
        self.probedMade90Detected = initialMade90Detected
        self.made90Detected = initialMade90Detected
        let loaded = persistence.load(defaultProject: defaultProject)
        let initialPreferences = loaded.value
        let resolvedReadStateStore: any SessionReadStateStoring = readStateStore
            ?? persistence.storageURL.map { FileSessionReadStateStore(preferencesURL: $0) }
            ?? InMemorySessionReadStateStore()
        self.readStateWriter = SerializedReadStateWriter(store: resolvedReadStateStore)

        let initialT3Enabled = initialPreferences.isT3Enabled(detectedAvailable: initialT3Availability.isAvailable)
        let initialAvailableHosts = Self.computeAvailableHosts(t3Enabled: initialT3Enabled)
        self.preferencesSlice = DeckPreferencesSlice(
            preferences: initialPreferences,
            availableHosts: initialAvailableHosts,
            t3Availability: initialT3Availability,
            discoveredProjects: [],
            made90Detected: initialMade90Detected
        )
        self.preferencesSlice.made90Conflict = candidateCount > 1
        self.commandGateSlice = CommandGateSlice()
        self.feedbackBannerSlice = FeedbackBannerSlice(
            message: loaded.warning,
            hotkeyMessage: nil,
            ambientMessage: "灯带同步已关闭。"
        )
        self.monitorStatusSlice = MonitorStatusSlice()

        self.preferences = initialPreferences
        self.message = loaded.warning
        self.engine = SessionStateEngine(
            readStateStore: resolvedReadStateStore,
            favorites: initialPreferences.favorites,
            harnessCatalog: harnessCatalog
        )
        self.boardState = engine.state
        hostActionCoordinator.onWillChange = { [weak self] in
            self?.objectWillChange.send()
        }
        hostActionCoordinator.onDidChange = { [weak self] in
            self?.syncCommandGateSlice()
        }
        syncCommandGateSlice()
        surfaceSnapshot = buildSurfaceSnapshot(ambientHardwareActive: false)
        syncOnboardingProjection()
        dashboardSurface.render(board: boardState, snapshot: surfaceSnapshot)
        registerSurface(dashboardSurface)

        readStateWriter.setErrorHandler { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.consumePendingPersistenceErrors()
            }
        }
        persistence.setAsyncWriteErrorHandler { [weak self, preferenceWriteErrors] error in
            preferenceWriteErrors.store(error)
            Task { @MainActor [weak self] in
                self?.consumePendingPersistenceErrors()
            }
        }

        hostResolver.setWorkspaceProbeUpdatedHandler { [weak self] in
            Task { @MainActor [weak self] in
                await self?.reapplyEngineContextAsync(reResolveHosts: true)
            }
        }

        ambientHardwareCancellable = ambientLive.$snapshot
            .map(\.hardwareActive)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] active in
                guard let self else { return }
                let effectiveHardwareActive = (self.preferences.nativeAmbient || self.preferences.lighting.keyMatrixEnabled) && active
                let effectiveDetected = self.probedMade90Detected || effectiveHardwareActive
                if self.made90Detected != effectiveDetected {
                    self.made90Detected = effectiveDetected
                    self.preferencesSlice.update(made90Detected: effectiveDetected)
                }
                self.refreshSurfaceSnapshot(
                    broadcast: true,
                    ambientHardwareActiveOverride: effectiveHardwareActive
                )
            }
    }

    private static func computeAvailableHosts(t3Enabled: Bool) -> [DeckHostKind] {
        DeckHostKind.allCases.filter { kind in
            kind.supportsEmptyWorkspaceLaunch && (kind != .t3 || t3Enabled)
        }
    }

    private func syncPreferencesSlice() {
        preferencesSlice.update(
            preferences: preferences,
            availableHosts: Self.computeAvailableHosts(t3Enabled: isT3Enabled),
            t3Availability: t3Availability,
            discoveredProjects: discoveredProjects,
            made90Detected: made90Detected
        )
    }

    private func syncCommandGateSlice() {
        commandGateSlice.update(
            intent: hostActionCoordinator.intent,
            isSending: hostActionCoordinator.isSending,
            enabledActionHosts: enabledActionHosts,
            canUseQuickCommandsOnSelection: canUseQuickCommandsOnSelection,
            recentActions: hostActionCoordinator.recentActions,
            lastDeliveredAction: lastDeliveredAction
        )
    }

    private func syncMonitorStatusSlice() {
        let state: MonitorConnectionState
        if isMonitorConnected {
            state = .connected
        } else if let firstError = errors.first {
            state = .error(firstError)
        } else if monitoringRequested {
            state = .connecting
        } else {
            state = .disconnected
        }
        monitorStatusSlice.update(
            connectionState: state,
            lastRefresh: lastRefresh,
            errors: errors
        )
    }

    private func consumePendingPersistenceErrors() {
        if readStateWriter.takeLatestError() != nil {
            message = "已读记录保存失败，重启后可能再次提醒。"
        }
        if let prefError = preferenceWriteErrors.take() {
            reportWriteFailure(prefError)
        }
    }

    // A successful retry may only dismiss the banner for the write it resolved.
    private var preferenceBanner: DeckPreferencesSlice.WriteSource?

    private func recordPreferenceEdit(_ edit: PreferenceEdit, failure: String? = nil) {
        let source = preferencesSlice.recordEdit(edit, failure: failure)
        if let failure {
            message = failure
            preferenceBanner = source
            return
        }
        clearBackgroundFailure()
        switch preferenceBanner {
        case .command(let id) where preferencesSlice.unsavedCommands[id] == nil:
            message = nil
        case .resetCommands, .editor, .hotkey:
            if preferenceBanner == source { message = nil }
        default: break
        }
    }

    private func clearBackgroundFailure() {
        guard preferencesSlice.backgroundWriteFailure != nil else { return }
        preferencesSlice.backgroundWriteFailure = nil
        if preferenceBanner == .background { message = nil }
    }

    private func reportWriteFailure(_ error: any Error) {
        let failure = "配置未保存：\(error.localizedDescription)"
        preferencesSlice.backgroundWriteFailure = failure
        message = failure
        preferenceBanner = .background
    }

    package func retryPreferenceWrite() {
        guard preferencesSlice.backgroundWriteFailure != nil else { return }
        do {
            // Retry the latest accepted preferences, never an earlier snapshot of the command list.
            try persistence.saveSynchronously(preferences)
            clearBackgroundFailure()
        } catch {
            reportWriteFailure(error)
        }
    }

    /// Synchronously drains pending serialized preference and read-state watermark writes.
    /// Called on app shutdown (`stopMonitoring(synchronously: true)`) and deterministic tests.
    public func flushPersistence() {
        persistence.flush()
        readStateWriter.flush()
        consumePendingPersistenceErrors()
    }

    /// Propagates an updated `HarnessCatalog` (for example after `AgentMonitorRuntime.prepareAsync()`
    /// finishes syncing `Vendor/agent-monitor`) into `SessionStateEngine` and all `DisplaySurface`s.
    public func updateHarnessCatalog(_ catalog: HarnessCatalog) {
        guard catalog != engine.harnessCatalog else { return }
        let update = engine.reapplyContext(
            harnessCatalog: catalog,
            autoSort: true, now: reminderClock.now
        )
        applyEngineReadErrorAndTransitions(update, updateLastRefresh: false)
        publishBoardUpdate()
    }

    // MARK: - DisplaySurface Registration & Broadcast

    public var registeredSurfaceIDs: [String] {
        surfaces.compactMap { $0.surface != nil ? $0.id : nil }
    }

    public func registerSurface(_ surface: any DisplaySurface) {
        let id = surface.surfaceID
        surfaces.removeAll { $0.surface == nil || $0.id == id }
        surfaces.append(RegisteredDisplaySurface(id: id, surface: surface))
        surface.render(snapshot: surfaceSnapshot)
    }

    public func unregisterSurface(id: String) {
        surfaces.removeAll { $0.surface == nil || $0.id == id }
    }

    func unregisterSurface(_ surface: any DisplaySurface) {
        surfaces.removeAll { $0.surface == nil || $0.surface === surface }
    }

    public func setKeyIndicators(_ indicators: [DeckKeyCode: DeckKeyIndicator]) {
        guard keyIndicators != indicators else { return }
        keyIndicators = indicators
        publishBoardUpdate()
    }

    public func setKeyIndicatorStates(_ states: [DeckKeyCode: DeckState]) {
        var mapped: [DeckKeyCode: DeckKeyIndicator] = [:]
        mapped.reserveCapacity(states.count)
        for (key, state) in states {
            mapped[key] = .state(state)
        }
        setKeyIndicators(mapped)
    }

    public func computeBoundKeyIndicators(
        sessions: [DeckSession],
        attentionQueue: [DeckSession]
    ) -> [DeckKeyCode: DeckKeyIndicator] {
        anchorCoordinator.surfaceMetadata(
            anchors: preferences.anchors,
            attentionIndicatorKey: preferences.hotkeyBindings.resolvedAttentionIndicatorKey,
            sessions: sessions,
            attentionQueue: attentionQueue
        ).indicators
    }

    private func buildSurfaceSnapshot(ambientHardwareActive: Bool? = nil) -> DeckSurfaceSnapshot {
        let currentSessions = boardState.sessions
        let currentAttention = boardState.attentionQueue
        let anchorMetadata = anchorCoordinator.surfaceMetadata(
            anchors: preferences.anchors,
            attentionIndicatorKey: preferences.hotkeyBindings.resolvedAttentionIndicatorKey,
            sessions: currentSessions,
            attentionQueue: currentAttention
        )
        var effectiveIndicators = anchorMetadata.indicators
        for (key, indicator) in keyIndicators {
            effectiveIndicators[key] = indicator
        }
        return DeckSurfaceSnapshot(
            sessions: currentSessions,
            attentionQueue: currentAttention,
            waitingInputCount: boardState.pendingCount,
            unseenErrorCount: boardState.errorCount,
            workingCount: boardState.runningCount,
            unseenFinishedCount: boardState.finishedCount,
            isMonitorConnected: isMonitorConnected,
            monitorErrors: errors,
            menuBarIconEnabled: preferences.menuBarIconEnabled,
            menuBarStyle: preferences.menuBarStyle,
            screenLight: preferences.screenLight,
            screenLightTrial: screenLightTrial,
            ambientEnabled: preferences.ambientEnabled,
            nativeAmbientEnabled: preferences.nativeAmbient,
            ambientHardwareActive: ambientHardwareActive ?? isAmbientHardwareActive,
            ambientHardwareDetected: made90Detected || (ambientHardwareActive ?? isAmbientHardwareActive),
            lighting: preferences.lighting,
            menuBarLighting: preferences.menuBarLighting,
            colorOverrides: preferences.colors,
            keyIndicators: effectiveIndicators,
            harnessCatalog: engine.harnessCatalog,
            anchorLabelsBySessionID: anchorMetadata.labelsBySessionID,
            favoriteSessionIDs: preferences.favorites,
            sourceSessionsRevision: boardState.sessionsRevision
        )
    }

    /// Mirrors onboarding readiness into the shared slice for all surfaces.
    public func attachHarnessOnboarding(_ controller: HarnessOnboardingController) {
        harnessOnboarding = controller
        onboardingProjectionCancellable?.cancel()
        controller.observe(snapshot: surfaceSnapshot)
        onboardingSlice.update(projection: controller.projection)
        onboardingProjectionCancellable = controller.$projection
            .dropFirst()
            .sink { [weak self] projection in
                self?.onboardingSlice.update(projection: projection)
            }
    }

    private func syncOnboardingProjection() {
        if let harnessOnboarding {
            harnessOnboarding.observe(snapshot: surfaceSnapshot)
        } else {
            onboardingSlice.update(projection: HarnessOnboardingProjection.build(
                report: nil,
                pendingRestartHarnesses: [],
                snapshot: surfaceSnapshot
            ))
        }
    }

    @discardableResult
    private func updateSurfaceSnapshot(ambientHardwareActiveOverride: Bool? = nil) -> Bool {
        let next = buildSurfaceSnapshot(ambientHardwareActive: ambientHardwareActiveOverride)
        guard next != surfaceSnapshot else { return false }
        surfaceSnapshot = next
        syncOnboardingProjection()
        return true
    }

    private func broadcastSurfaceSnapshot(excludingSurfaceID: String? = nil) {
        surfaces.removeAll { $0.surface == nil }
        let activeSurfaces = surfaces.compactMap(\.surface)
        for surface in activeSurfaces where surface.surfaceID != excludingSurfaceID {
            surface.render(snapshot: surfaceSnapshot)
        }
    }

    private func refreshSurfaceSnapshot(
        broadcast: Bool,
        ambientHardwareActiveOverride: Bool? = nil
    ) {
        let changed = updateSurfaceSnapshot(ambientHardwareActiveOverride: ambientHardwareActiveOverride)
        guard broadcast && changed else { return }
        broadcastSurfaceSnapshot()
    }

    public var isT3Enabled: Bool {
        preferences.isT3Enabled(detectedAvailable: t3Availability.isAvailable)
    }

    public var enabledActionHosts: Set<DeckHostKind> {
        hostActionCoordinator.enabledActionHosts(preferences: preferences, isT3Enabled: isT3Enabled)
    }

    public var canCreateNewT3Session: Bool {
        enabledActionHosts.contains(.t3)
    }

    public func canSendHostAction(to session: DeckSession?) -> Bool {
        hostActionCoordinator.canSendHostAction(
            to: session,
            preferences: preferences,
            isT3Enabled: isT3Enabled
        )
    }

    public var canUseQuickCommandsOnSelection: Bool {
        canSendHostAction(to: selection)
    }

    /// Re-probes read-only MADE90 HID presence off `@MainActor` without opening any HID device.
    public func refreshMade90Detection() {
        made90DetectionTask?.cancel()
        made90DetectionGeneration &+= 1
        let generation = made90DetectionGeneration
        made90DetectionTask = Task { [weak self] in
            guard let self else { return }
            await self.performRefreshMade90Detection(generation: generation)
            if self.made90DetectionGeneration == generation {
                self.made90DetectionTask = nil
            }
        }
    }

    /// Awaits an off-`@MainActor` read-only MADE90 HID presence probe before updating store, slice & surfaces.
    public func refreshMade90DetectionAsync() async {
        made90DetectionTask?.cancel()
        made90DetectionTask = nil
        made90DetectionGeneration &+= 1
        let generation = made90DetectionGeneration
        await performRefreshMade90Detection(generation: generation)
    }

    // Frames repeat the last controller discovery, even after native idle has stopped polling.
    // A new conflict blocks trials immediately. Only a fresh read-only probe can lift the block.
    func updateMade90ControllerConflict(_ conflict: Bool) {
        guard controllerMade90Conflict != conflict else { return }
        controllerMade90Conflict = conflict
        if conflict {
            made90DetectionGeneration &+= 1
            if !made90Conflict { made90Conflict = true }
        } else if made90Conflict {
            refreshMade90Detection()
        }
    }

    private func performRefreshMade90Detection(generation: UInt64) async {
        let probe = made90PresenceProbe
        guard let count = await HostBackgroundExecutor.run({
            probe.candidateCount()
        }) else {
            return
        }
        guard !Task.isCancelled, made90DetectionGeneration == generation else { return }
        let conflict = count > 1
        if made90Conflict != conflict { made90Conflict = conflict }
        let detected = count > 0
        probedMade90Detected = detected
        let effectiveDetected = detected || isAmbientHardwareActive
        guard made90Detected != effectiveDetected else { return }
        made90Detected = effectiveDetected
        syncPreferencesSlice()
        refreshSurfaceSnapshot(broadcast: true)
    }

    /// Re-probes local T3 installation availability asynchronously off `@MainActor`
    /// and updates store/slice/board state once complete.
    public func refreshT3Availability() {
        t3AvailabilityTask?.cancel()
        t3AvailabilityGeneration &+= 1
        let generation = t3AvailabilityGeneration
        t3AvailabilityTask = Task { [weak self] in
            guard let self else { return }
            await self.performRefreshT3Availability(generation: generation)
            if self.t3AvailabilityGeneration == generation {
                self.t3AvailabilityTask = nil
            }
        }
    }

    /// Awaits an off-`@MainActor` refresh of T3 installation availability and any resulting
    /// off-`@MainActor` host re-resolution before committing on `@MainActor`.
    public func refreshT3AvailabilityAsync() async {
        t3AvailabilityTask?.cancel()
        t3AvailabilityTask = nil
        t3AvailabilityGeneration &+= 1
        let generation = t3AvailabilityGeneration
        await performRefreshT3Availability(generation: generation)
    }

    private func performRefreshT3Availability(generation: UInt64) async {
        let adapter = t3Host
        guard let next = await HostBackgroundExecutor.run({
            adapter.detectAvailability()
        }) else {
            return
        }
        guard !Task.isCancelled, t3AvailabilityGeneration == generation else { return }
        guard t3Availability != next else { return }

        var resolvedHosts: ResolvedSnapshotHosts?
        while let snapshot = engine.lastSnapshot {
            let capturedResGen = hostResolutionGeneration
            let targetEnabled = preferences.isT3Enabled(detectedAvailable: next.isAvailable)
            let candidate = await HostBackgroundExecutor.run(hostResolution(for: snapshot, t3Enabled: targetEnabled))
            guard !Task.isCancelled, t3AvailabilityGeneration == generation else { return }
            guard t3Availability != next else { return }
            if hostResolutionGeneration == capturedResGen
                && preferences.isT3Enabled(detectedAvailable: next.isAvailable) == targetEnabled {
                resolvedHosts = candidate
                break
            }
        }

        guard !Task.isCancelled, t3AvailabilityGeneration == generation else { return }
        guard t3Availability != next else { return }

        let previousEnabled = isT3Enabled
        t3Availability = next
        let currentEnabled = isT3Enabled
        if !currentEnabled {
            hostActionCoordinator.cancel()
        }
        if resolvedHosts != nil {
            cancelPendingScans()
            contextReapplyTask?.cancel()
            contextReapplyTask = nil
            hostResolutionGeneration &+= 1
        }
        syncPreferencesSlice()
        syncCommandGateSlice()

        let update = engine.reapplyContext(
            hosts: resolvedHosts,
            projects: configuredProjects,
            favorites: preferences.favorites,
            t3Enabled: currentEnabled,
            autoSort: true, now: reminderClock.now
        )
        applyEngineReadErrorAndTransitions(update, updateLastRefresh: engine.hasIngestedSnapshot)
        publishBoardUpdate()
        if previousEnabled != currentEnabled || (currentEnabled && preferences.watchAllT3Projects) {
            scheduleRefreshDiscoveredProjects()
        }
        preferencesChanged?()
    }

    /// A single wall-clock alarm also covers idle monitor streams and a sleeping Mac.
    private func scheduleReminderExpiry() {
        let next = sessions.lazy.compactMap(\.reminderDeadline).min()
        guard next != reminderTimer?.deadline else { return }
        reminderTimer = nil
        guard let next else { return }
        reminderTimer = (next, reminderClock.schedule(at: next) { [weak self] in
            guard let self, self.reminderTimer?.deadline == next else { return }
            self.reminderTimer = nil
            let update = self.engine.expireReminders(at: self.reminderClock.now)
            self.applyBoardMutation(update)
            if !update.boardChanged { self.scheduleReminderExpiry() }
        })
    }

    private func publishBoardUpdate() {
        scheduleReminderExpiry()
        updateHostMonitoring()
        syncCommandGateSlice()
        let snapshotChanged = updateSurfaceSnapshot()
        dashboardSurface.render(board: boardState, snapshot: surfaceSnapshot)
        if snapshotChanged {
            broadcastSurfaceSnapshot(excludingSurfaceID: dashboardSurface.surfaceID)
        }
        didUpdate?()
    }

    private var configuredProjects: [DeckProject] {
        var result = preferences.projects
        var seen = Set(result.map(\.path))
        if isT3Enabled && preferences.watchAllT3Projects {
            for project in discoveredProjects where seen.insert(project.path).inserted {
                result.append(project)
            }
        }
        return result
    }

    public var allProjects: [DeckProject] {
        var result = configuredProjects
        var seen = Set(result.map(\.path))
        for session in sessions where seen.insert(session.project.path).inserted {
            result.append(session.project)
        }
        return result
    }

    public var visible: [DeckSession] { boardState.visibleSessions }
    public var activeHostKinds: [DeckHostKind] { boardState.activeHostKinds }
    public var activeHarnesses: [DeckHarness] { boardState.activeHarnesses }
    public var workspaceCounts: [UUID: Int] { boardState.workspaceCounts }
    public var hostCounts: [DeckHostKind: Int] { boardState.hostCounts }
    public var harnessCounts: [DeckHarness: Int] { boardState.harnessCounts }
    public var selection: DeckSession? { boardState.selection }
    public func previewMenuBarLight(_ state: AmbientStateKey, duration: Duration = .seconds(3)) {
        menuBarPreviewTimer = reminderClock.schedule(after: duration) { [weak self] in
            guard let self else { return }
            self.menuBarPreviewTimer = nil
            self.screenLightTrial = nil
            self.refreshSurfaceSnapshot(broadcast: true)
        }
        screenLightTrial = ScreenLightTrial(
            state: state, lighting: preferences.menuBarLighting, enabled: preferences.menuBarLightEnabled,
            activity: surfaceSnapshot.ambientActivity
        )
        refreshSurfaceSnapshot(broadcast: true)
    }

    public func previewAmbient(_ request: AmbientPreviewRequest) {
        ambientPreviewRequested?(request)
    }
    public var pendingCount: Int { boardState.pendingCount }
    public var runningCount: Int { boardState.runningCount }
    public var finishedCount: Int { boardState.finishedCount }
    public var errorCount: Int { boardState.errorCount }
    public var isAmbientHardwareActive: Bool {
        (preferences.nativeAmbient || preferences.lighting.keyMatrixEnabled) && ambientLive.snapshot.hardwareActive
    }

    /// Ordered Attention Queue (`waiting_input` > unseen `error` > unseen `finished`).
    public var attentionQueue: [DeckSession] { boardState.attentionQueue }

    public func startMonitoring() {
        monitoringRequested = true
        updateHostMonitoring()
        syncMonitorStatusSlice()
        guard monitorTask == nil else { return }
        monitorTaskGeneration &+= 1
        let generation = monitorTaskGeneration
        scheduleRefreshDiscoveredProjects()
        let stream = monitor.events()
        monitorTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                self.handleStreamEvent(event)
            }
            guard let self, self.monitorTaskGeneration == generation else { return }
            self.monitorTask = nil
        }
    }

    public func restartMonitoring() {
        stopMonitoring(synchronously: false)
        if !errors.isEmpty {
            errors = []
            syncMonitorStatusSlice()
            publishBoardUpdate()
        }
        startMonitoring()
    }

    public func stopMonitoring(synchronously: Bool = false) {
        monitoringRequested = false
        updateHostMonitoring()
        discoveredProjectsGeneration &+= 1
        discoveredProjectsTask?.cancel()
        discoveredProjectsTask = nil
        t3AvailabilityGeneration &+= 1
        t3AvailabilityTask?.cancel()
        t3AvailabilityTask = nil
        made90DetectionGeneration &+= 1
        made90DetectionTask?.cancel()
        made90DetectionTask = nil
        hostResolutionGeneration &+= 1
        cancelPendingScans()
        contextReapplyTask?.cancel()
        contextReapplyTask = nil
        for pending in turnLookups.values { pending.task.cancel() }
        monitorTaskGeneration &+= 1
        monitorTask?.cancel()
        monitorTask = nil
        if synchronously {
            monitor.stopSynchronously(timeoutMilliseconds: 300)
            flushPersistence()
        } else {
            monitor.stop()
        }
        if isMonitorConnected {
            isMonitorConnected = false
            syncMonitorStatusSlice()
            applyEngineReadErrorAndTransitions(
                engine.disconnectMonitor(now: reminderClock.now), updateLastRefresh: false, recoverResults: false
            )
            publishBoardUpdate()
        } else {
            syncMonitorStatusSlice()
        }
    }

    private func scheduleRefreshDiscoveredProjects() {
        discoveredProjectsTask?.cancel()
        discoveredProjectsGeneration &+= 1
        let generation = discoveredProjectsGeneration
        discoveredProjectsTask = Task { [weak self] in
            guard let self else { return }
            await self.performRefreshDiscoveredProjects(generation: generation)
            if self.discoveredProjectsGeneration == generation {
                self.discoveredProjectsTask = nil
            }
        }
    }

    public func refreshDiscoveredProjects() async {
        discoveredProjectsTask?.cancel()
        discoveredProjectsTask = nil
        discoveredProjectsGeneration &+= 1
        let generation = discoveredProjectsGeneration
        await performRefreshDiscoveredProjects(generation: generation)
    }

    private func performRefreshDiscoveredProjects(generation: UInt64) async {
        if isT3Enabled && preferences.watchAllT3Projects {
            let found: [DeckProject]
            if let override = discoverProjectsOverride {
                found = await override()
            } else {
                found = await t3Host.listProjects()
            }
            guard !Task.isCancelled,
                  discoveredProjectsGeneration == generation,
                  isT3Enabled && preferences.watchAllT3Projects else { return }
            if discoveredProjects != found {
                discoveredProjects = found
                syncPreferencesSlice()
                reapplyEngineContext(reResolveHosts: false)
            }
        } else if !discoveredProjects.isEmpty {
            guard discoveredProjectsGeneration == generation else { return }
            discoveredProjects = []
            syncPreferencesSlice()
            reapplyEngineContext(reResolveHosts: false)
        }
    }

    private func handleStreamEvent(_ event: AgentMonitorStreamEvent) {
        switch event {
        case .connected:
            if let latestCatalog = harnessCatalogProvider?(), latestCatalog != engine.harnessCatalog {
                updateHarnessCatalog(latestCatalog)
            }
            let changed = !isMonitorConnected || !errors.isEmpty
            isMonitorConnected = true
            if !errors.isEmpty { errors = [] }
            syncMonitorStatusSlice()
            if changed { publishBoardUpdate() }
        case .snapshot(let snapshot):
            if !isMonitorConnected { isMonitorConnected = true }
            if !errors.isEmpty { errors = [] }
            syncMonitorStatusSlice()
            scheduleAsyncSnapshotIngestion(snapshot)
        case .disconnected(let reason):
            isMonitorConnected = false
            // The last snapshot may be the only record of a failure. Keep resolving it,
            // but a reconnect alone cannot make its instances live again.
            if hostResolutionTask != nil {
                disconnectedSnapshotGeneration = hostResolutionGeneration
            } else {
                hostResolutionGeneration &+= 1
            }
            applyEngineReadErrorAndTransitions(engine.disconnectMonitor(now: reminderClock.now), updateLastRefresh: false)
            if let reason, !reason.isEmpty {
                let next = [reason]
                if errors != next { errors = next }
            }
            syncMonitorStatusSlice()
            publishBoardUpdate()
        }
    }

    /// Capture the records with the scan. Host I/O stays on the existing resolver executor.
    private func hostResolution(
        for snapshot: MonitorSnapshot, t3Enabled: Bool
    ) -> @Sendable () -> ResolvedSnapshotHosts {
        let resolver = hostResolver
        let records = engine.records
        let now = reminderClock.now
        return {
            guard let resolver = resolver as? any ReminderHostResolving else {
                return resolver.resolveHosts(for: snapshot, t3Enabled: t3Enabled)
            }
            // A persistent Host can keep an exited row listed until monitor archival.
            let listed = Set(snapshot.sessions.lazy.filter { !$0.archived }.map(\.sessionId))
            let reminders = records.compactMap { id, record -> SavedSessionResult? in
                record.resultForHostLookup(at: now, recordKey: id, listedSessionIDs: listed)
            }
            return resolver.resolveHosts(for: snapshot, t3Enabled: t3Enabled, reminders: reminders)
        }
    }

    /// Synchronous snapshot ingestion preserved for direct unit tests and `ProjectionPerformanceTests`.
    /// Cancels any older in-flight async host resolution via generation bump so out-of-order commits cannot occur.
    public func ingestSnapshot(_ snapshot: MonitorSnapshot) {
        cancelPendingScans()
        contextReapplyTask?.cancel()
        contextReapplyTask = nil
        hostResolutionGeneration &+= 1
        let hosts = hostResolution(for: snapshot, t3Enabled: isT3Enabled)()
        commitResolvedSnapshot(snapshot, hosts: hosts)
    }

    /// Resolves host metadata off `@MainActor` (on a dedicated utility executor) before committing
    /// the snapshot on `@MainActor`, dropping stale out-of-order resolutions via generation counter.
    public func ingestSnapshotAsync(_ snapshot: MonitorSnapshot) async {
        guard !Task.isCancelled else { return }
        // Register the in-flight scan just like a stream event. A concurrent host refresh
        // must not supersede the only snapshot containing the result before writer loss.
        scheduleAsyncSnapshotIngestion(snapshot)
        guard let task = hostResolutionTask else { return }
        let generation = hostResolutionGeneration
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard hostResolutionGeneration == generation else { return }
        guard !Task.isCancelled else {
            cancelPendingScans()
            return
        }
        for pending in turnLookups.values where !pending.task.isCancelled { await pending.task.value }
    }

    private func cancelPendingScans() {
        hostResolutionTask?.cancel()
        hostResolutionTask = nil
        for scan in pendingScans { scan.resolution.cancel() }
        pendingScans.removeAll()
    }

    private func scheduleAsyncSnapshotIngestion(_ snapshot: MonitorSnapshot) {
        hostResolutionTask?.cancel()
        contextReapplyTask?.cancel()
        contextReapplyTask = nil
        hostResolutionGeneration &+= 1
        let generation = hostResolutionGeneration
        let resolve = hostResolution(for: snapshot, t3Enabled: isT3Enabled)
        // A Codex disk scan can be the only evidence of the start of a missing turn.
        // Keep it until the next frame can perform the one-shot read-only lookup.
        if pendingScans.count == 1, let prior = pendingScans.first, engine.records.isEmpty,
           prior.snapshot.sessions.allSatisfy({
               $0.harness.rawValue != "codex" && $0.aggregatedState == .working && $0.rootInstance?.primaryState == .working
           }),
           Set(prior.snapshot.sessions.map(\.sessionId)).isDisjoint(with: snapshot.sessions.map(\.sessionId)) {
            prior.resolution.cancel()
            pendingScans.removeAll()
        }
        let resolution = Task { await HostBackgroundExecutor.run(resolve) }
        pendingScans.append(PendingScan(snapshot: snapshot, resolution: resolution, generation: generation))
        hostResolutionTask = Task { [weak self] in
            // Resolve concurrently, then consume the batch without yielding between
            // snapshots. Late resolvers cannot restore an older board or enable sends.
            var resolved: [(PendingScan, ResolvedSnapshotHosts)] = []
            for scan in self?.pendingScans ?? [] {
                let hosts = await scan.resolution.value
                guard self?.hostResolutionGeneration == generation, !Task.isCancelled else { return }
                if let hosts { resolved.append((scan, hosts)) }
            }
            guard let self else { return }
            self.pendingScans.removeAll()
            self.hostResolutionTask = nil
            for (scan, hosts) in resolved {
                self.commitResolvedSnapshot(scan.snapshot, hosts: hosts,
                    disconnected: self.disconnectedSnapshotGeneration == scan.generation)
            }
            // Concurrent resolutions captured the same pre-batch records. Register
            // reminders discovered in an earlier frame with the final Host selection.
            if resolved.count > 1, self.hostResolver is any ReminderHostResolving,
               self.sessions.contains(where: { $0.isRetainedReminder || ($0.isStale && $0.confirmedResult != nil) }) {
                await self.reapplyEngineContextAsync(reResolveHosts: true)
            }
        }
    }

    private func commitResolvedSnapshot(_ snapshot: MonitorSnapshot, hosts: ResolvedSnapshotHosts, disconnected: Bool = false) {
        let isFirstSnapshot = !engine.hasIngestedSnapshot
        let update = engine.ingest(
            snapshot: snapshot,
            hosts: hosts,
            projects: configuredProjects,
            favorites: preferences.favorites,
            autoSort: true,
            disconnected: disconnected, now: reminderClock.now
        )
        handleIngestionUpdate(update, isFirstSnapshot: isFirstSnapshot)
        harnessOnboarding?.observeHeartbeats(in: snapshot)
    }

    private func reapplyEngineContext(reResolveHosts: Bool) {
        guard engine.hasIngestedSnapshot else { return }
        if reResolveHosts {
            cancelPendingScans()
            contextReapplyTask?.cancel()
            contextReapplyTask = nil
            hostResolutionGeneration &+= 1
        }
        let hosts: ResolvedSnapshotHosts? = reResolveHosts
            ? engine.lastSnapshot.map { hostResolution(for: $0, t3Enabled: isT3Enabled)() }
            : nil
        let update = engine.reapplyContext(
            hosts: hosts,
            projects: configuredProjects,
            favorites: preferences.favorites,
            t3Enabled: isT3Enabled,
            autoSort: true, now: reminderClock.now
        )
        handleIngestionUpdate(update, isFirstSnapshot: false)
    }

    @discardableResult
    private func reapplyEngineContextAsync(reResolveHosts: Bool) async -> Bool {
        guard engine.hasIngestedSnapshot else { return false }
        guard reResolveHosts else {
            let beforeRevision = boardState.sessionsRevision
            reapplyEngineContext(reResolveHosts: false)
            return boardState.sessionsRevision != beforeRevision
        }
        // If a newer live snapshot resolution is already in flight, let it pick up the latest host state.
        guard hostResolutionTask == nil, let snapshot = engine.lastSnapshot else { return false }
        contextReapplyTask?.cancel()
        hostResolutionGeneration &+= 1
        let generation = hostResolutionGeneration
        let t3Enabled = isT3Enabled
        let resolve = hostResolution(for: snapshot, t3Enabled: t3Enabled)
        let task = Task<Bool, Never> { [weak self] in
            guard let hosts = await HostBackgroundExecutor.run(resolve) else {
                return false
            }
            guard !Task.isCancelled,
                  let self,
                  self.hostResolutionGeneration == generation else {
                return false
            }
            self.contextReapplyTask = nil
            let update = self.engine.reapplyContext(
                hosts: hosts,
                projects: self.configuredProjects,
                favorites: self.preferences.favorites,
                t3Enabled: self.isT3Enabled,
                autoSort: true, now: reminderClock.now
            )
            self.handleIngestionUpdate(update, isFirstSnapshot: false)
            return update.boardChanged
        }
        contextReapplyTask = task
        return await task.value
    }

    private func scheduleWatermarkPersistenceIfNeeded(_ update: SessionStateUpdate) {
        if update.dirtyWatermarks != nil || update.resultsChanged {
            readStateWriter.scheduleSave(records: engine.records)
        }
        if update.readStateSaveError != nil {
            message = "已读记录保存失败，重启后可能再次提醒。"
        }
    }

    private func applyEngineReadErrorAndTransitions(
        _ update: SessionStateUpdate,
        updateLastRefresh: Bool,
        forceRefreshTimestamp: Bool = false,
        recoverResults: Bool = true
    ) {
        scheduleWatermarkPersistenceIfNeeded(update)
        let previous = boardState
        if update.boardChanged { boardState = update.state }
        // A terminal result may be filtered out before it can change the board.
        if recoverResults && (update.boardChanged || !turnLookups.isEmpty) {
            recoverLostTurns(after: previous)
        }
        if updateLastRefresh && (update.boardChanged || forceRefreshTimestamp || lastRefresh == nil) {
            lastRefresh = Date()
            syncMonitorStatusSlice()
        }
        for transitioned in update.transitionedSessions {
            didTransition?(transitioned)
        }
    }

    private func recoverLostTurns(after previous: SessionBoardState) {
        guard let reader = hostResolver as? any CodexTurnMetadataReading else { return }
        let currentByID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        let currentDirectByRoot = Dictionary(
            sessions.compactMap { session -> (String, DeckSession)? in
                guard !session.isOwnerProxy, let root = session.rootInstanceId?.nonEmptyTrimmed else { return nil }
                return (root, session)
            },
            uniquingKeysWith: { first, _ in first }
        )
        func currentMatch(sessionID: String, rootInstanceID: String?, host: DeckHost) -> DeckSession? {
            if let byID = currentByID[sessionID], byID.host.hasCompatibleT3Environment(with: host) {
                return byID
            }
            if let root = rootInstanceID?.nonEmptyTrimmed,
               let byRoot = currentDirectByRoot[root],
               byRoot.host.hasCompatibleT3Environment(with: host) {
                return byRoot
            }
            return nil
        }
        // Invalidate on the first conflicting observation. A later empty board
        // must not make a superseded reply eligible again.
        for (key, pending) in turnLookups
        where !canRecover(
            pending.request,
            current: currentMatch(sessionID: key.sessionID, rootInstanceID: key.evidence.rootInstanceId, host: pending.request.host)
        ) {
            pending.task.cancel()
        }
        for session in previous.sessions {
            let current = currentMatch(sessionID: session.id, rootInstanceID: session.rootInstanceId, host: session.host)
            guard current?.isMonitoringAvailable != true,
                  let lookup = CodexTurnLookup(session),
                  !checkedTurns.contains(lookup.key), canRecover(lookup, current: current) else { continue }
            if checkedTurns.count >= SessionStateEngine.watermarkRetentionLimit { checkedTurns.removeFirst() }
            checkedTurns.insert(lookup.key)
            let task = Task { [weak self] in
                defer { self?.turnLookups.removeValue(forKey: lookup.key) }
                guard !Task.isCancelled, let metadata = try? await reader.latestCodexTurn(threadID: lookup.threadID),
                      !Task.isCancelled, let turn = lookup.result(from: metadata), let self else { return }
                let latestMatch = self.sessions.first {
                    $0.id == lookup.key.sessionID && $0.host.hasCompatibleT3Environment(with: lookup.host)
                } ?? self.sessions.first {
                    !$0.isOwnerProxy
                        && $0.rootInstanceId == lookup.key.evidence.rootInstanceId
                        && $0.host.hasCompatibleT3Environment(with: lookup.host)
                }
                guard self.canRecover(lookup, current: latestMatch),
                      let update = self.engine.recoverTurn(turn, now: self.reminderClock.now)
                else { return }
                self.handleIngestionUpdate(update, isFirstSnapshot: false)
                // A scan without terminal evidence could not yet register this
                // result for Host changes, even if its stale row remained listed.
                if self.hostResolver is any ReminderHostResolving,
                   self.sessions.contains(where: { turn.matchesRecoveredSession($0) }) {
                    await self.reapplyEngineContextAsync(reResolveHosts: true)
                }
            }
            turnLookups[lookup.key] = (lookup, task)
        }
    }

    private func canRecover(_ lookup: CodexTurnLookup, current: DeckSession?) -> Bool {
        if let current { return lookup.matches(current) }
        guard let snapshot = engine.lastSnapshot else { return false }
        for row in snapshot.sessions where row.sessionId == lookup.key.sessionID
            || row.instances.contains(where: { $0.instanceId == lookup.key.evidence.rootInstanceId }) {
            guard lookup.matchesExit(row) else { return false }
        }
        if let owner = lookup.host.ownerThreadGroupKey,
           sessions.contains(where: {
               $0.host.ownerThreadGroupKey == owner && $0.host.hasCompatibleT3Environment(with: lookup.host)
           }) {
            return false
        }
        return true
    }

    private func handleIngestionUpdate(_ update: SessionStateUpdate, isFirstSnapshot: Bool) {
        applyEngineReadErrorAndTransitions(
            update,
            updateLastRefresh: true,
            forceRefreshTimestamp: isFirstSnapshot
        )
        if update.boardChanged || isFirstSnapshot
            || surfaceSnapshot.isMonitorConnected != isMonitorConnected
            || surfaceSnapshot.monitorErrors != errors {
            publishBoardUpdate()
        }
    }

    private func applyBoardMutation(_ update: SessionStateUpdate) {
        scheduleWatermarkPersistenceIfNeeded(update)
        guard update.boardChanged else { return }
        boardState = update.state
        syncCommandGateSlice()
        if boardState.sessionsRevision != 0 && boardState.sessionsRevision == surfaceSnapshot.sourceSessionsRevision {
            dashboardSurface.render(board: boardState, snapshot: nil)
            didUpdate?()
        } else {
            publishBoardUpdate()
        }
    }

    // Hosts can acknowledge results or receive/resolve questions while the monitor is quiet.
    // Reuse the host change check off the main actor and back off on unrelated WAL writes.
    private func updateHostMonitoring() {
        let monitoredKinds = hostResolver.monitoredReadStateHostKinds(t3Enabled: isT3Enabled)
        // A new Host turn invalidates even an accepted result on a still-listed row.
        let shouldMonitorResults = boardState.sessions.contains {
            guard let result = $0.confirmedResult, result.state == .finished || result.state == .error else { return false }
            return (
                $0.hasPersistentHostEntry
                || monitoredKinds.contains($0.host.kind)
                || engine.completionHostKind(for: $0.id).map(monitoredKinds.contains) == true
            )
        }
        let shouldMonitorQuestions = monitoredKinds.contains(.t3)
            && boardState.sessions.contains(where: \.canReceiveHostQuestions)
        guard monitoringRequested, shouldMonitorResults || shouldMonitorQuestions else {
            hostVisitTask?.cancel()
            hostVisitTask = nil
            return
        }
        guard hostVisitTask == nil else { return }
        let baseInterval = hostVisitPollBaseInterval
        hostVisitTask = Task { [weak self] in
            var consecutiveNoOpReloads = 0
            while !Task.isCancelled {
                let multiplier: Int = switch consecutiveNoOpReloads {
                case 0: 1
                case 1: 2
                default: 4
                }
                do { try await Task.sleep(for: baseInterval * multiplier) } catch { return }
                guard let self, !Task.isCancelled else { return }
                let hasChanges = await self.hostResolver.checkHasVisitChangesAsync()
                guard !Task.isCancelled else { return }
                if !hasChanges || !self.engine.hasIngestedSnapshot {
                    consecutiveNoOpReloads = 0
                    continue
                }
                let boardChanged = await self.reapplyEngineContextAsync(reResolveHosts: true)
                if boardChanged {
                    consecutiveNoOpReloads = 0
                } else {
                    consecutiveNoOpReloads = min(consecutiveNoOpReloads + 1, 2)
                }
            }
        }
    }

    public func acknowledgeSession(_ id: String) {
        applyBoardMutation(engine.acknowledge(sessionID: id))
    }

    /// A displayed result can be older than the current turn when the action runs.
    public func acknowledgeSession(_ displayed: DeckSession) {
        guard let current = pendingResult(matching: displayed) else { return }
        acknowledgeSession(current.id)
    }

    private func pendingResult(matching requested: DeckSession) -> DeckSession? {
        sessions.first { $0.id == requested.id && $0.hasSamePendingResult(as: requested) }
    }

    @discardableResult
    public func activateNextAttentionSession() -> DeckSession? {
        guard let chosen = attentionNavigator.nextSession(from: attentionQueue) else {
            return nil
        }
        selectSession(chosen.id, acknowledge: false)
        if chosen.host.supportsJump { openSession(chosen) }
        return chosen
    }

    public func inspectNextReadOnlyAttentionSession() {
        guard let target = AttentionQueueNavigator.nextMatchingSession(
            in: attentionQueue, currentSelectedID: selectedID, matching: { !$0.host.supportsJump }
        ) else { return }
        selectSession(target.id, acknowledge: false)
    }

    public func input(_ input: DeckInput) {
        switch input {
        case .command(let index):
            prepareCommand(at: index, for: selection)
        case .refresh:
            onSetupRefreshRequested?()
            refreshT3Availability()
            refreshMade90Detection()
            if !errors.isEmpty || (monitoringRequested && (!isMonitorConnected || monitorTask == nil)) {
                restartMonitoring()
            } else {
                scheduleRefreshDiscoveredProjects()
            }
        }
    }

    public func prioritize() {
        applyBoardMutation(engine.prioritize(favorites: preferences.favorites))
    }

    public func selectSession(_ id: String, acknowledge: Bool = true) {
        applyBoardMutation(engine.select(sessionID: id, acknowledge: acknowledge))
    }

    @discardableResult
    public func selectNextSession(matching predicate: (DeckSession) -> Bool) -> DeckSession? {
        guard let next = AttentionQueueNavigator.nextMatchingSession(
            in: sessions,
            currentSelectedID: selectedID,
            matching: predicate
        ) else {
            return nil
        }
        selectSession(next.id, acknowledge: false)
        return next
    }

    public func toggleFavorite(_ session: DeckSession) {
        let canonicalID = session.host.ownerThreadGroupKey ?? session.id
        edit(.toggleFavoriteKeys(canonicalID: canonicalID, matchingKeys: session.identityMatchKeys))
    }
    @discardableResult
    public func addProject(_ path: String) -> Bool { edit(.addProject(path)) }
    public func removeProject(_ id: UUID) { edit(.removeProject(id)) }

    package func retryCommandEdit(_ id: UUID) {
        guard let draft = preferencesSlice.unsavedCommands[id] else { return }
        if let title = draft.title { edit(.commandTitle(id, title)) }
        if let prompt = draft.prompt { edit(.commandPrompt(id, prompt)) }
    }

    @discardableResult
    public func edit(_ edit: PreferenceEdit) -> Bool {
        let previous = preferences
        do { preferences = try persistence.apply(edit, to: previous) }
        catch {
            let failure = "配置未保存：\(error.localizedDescription)"
            recordPreferenceEdit(edit, failure: failure)
            return false
        }
        recordPreferenceEdit(edit)
        let activeIDs = Set(preferences.projects.map(\.id))
        let removed = Set(previous.projects.map(\.id)).subtracting(activeIDs)
        let previousT3Enabled = previous.isT3Enabled(detectedAvailable: t3Availability.isAvailable)
        let currentT3Enabled = isT3Enabled
        if !currentT3Enabled {
            hostActionCoordinator.cancel()
        }
        syncPreferencesSlice()
        syncCommandGateSlice()

        var engineChanged = false
        let needsContextReapply = !removed.isEmpty
            || previous.favorites != preferences.favorites
            || previous.projects != preferences.projects
            || previousT3Enabled != currentT3Enabled
        if needsContextReapply {
            if previousT3Enabled != currentT3Enabled {
                cancelPendingScans()
                contextReapplyTask?.cancel()
                contextReapplyTask = nil
                hostResolutionGeneration &+= 1
            }
            let resolvedHosts: ResolvedSnapshotHosts? = (previousT3Enabled != currentT3Enabled)
                ? engine.lastSnapshot.map { hostResolution(for: $0, t3Enabled: currentT3Enabled)() }
                : nil
            let update = engine.reapplyContext(
                hosts: resolvedHosts,
                projects: configuredProjects,
                favorites: preferences.favorites,
                removedProjectIDs: removed,
                t3Enabled: currentT3Enabled,
                autoSort: true, now: reminderClock.now
            )
            applyEngineReadErrorAndTransitions(update, updateLastRefresh: engine.hasIngestedSnapshot)
            engineChanged = update.boardChanged
        }

        if engineChanged
            || !removed.isEmpty
            || previousT3Enabled != currentT3Enabled
            || previous.t3IntegrationEnabled != preferences.t3IntegrationEnabled
            || previous.hotkeyBindings != preferences.hotkeyBindings
            || previous.anchors != preferences.anchors
            || previous.favorites != preferences.favorites
            || previous.ambientEnabled != preferences.ambientEnabled
            || previous.nativeAmbient != preferences.nativeAmbient
            || previous.menuBarIconEnabled != preferences.menuBarIconEnabled
            || previous.menuBarStyle != preferences.menuBarStyle
            || previous.screenLight != preferences.screenLight
            || previous.lighting != preferences.lighting
            || previous.menuBarLighting != preferences.menuBarLighting
            || previous.colors != preferences.colors {
            publishBoardUpdate()
        }
        if previous.watchAllT3Projects != preferences.watchAllT3Projects || previousT3Enabled != currentT3Enabled {
            scheduleRefreshDiscoveredProjects()
        }
        preferencesChanged?()
        return true
    }

    // The dashboard may still display the previous selection while a snapshot is being rendered.
    package func prepareCommand(at index: Int, for displayedSession: DeckSession?) {
        guard let displayedSession, displayedSession.id == selectedID,
              canUseQuickCommandsOnSelection, preferences.commands.indices.contains(index) else { return }
        prepareSend(to: displayedSession, prompt: preferences.commands[index].prompt)
    }

    /// A menu row can outlive its session. If selection failed or the host remapped
    /// the session, never prepare the command for the fallback selection.
    public func prepareSend(to target: DeckSession, prompt: String) {
        if selectedID != target.id {
            selectSession(target.id, acknowledge: false)
        }
        guard let selection, selection.id == target.id,
              selection.project.id == target.project.id,
              selection.host.kind == target.host.kind,
              selection.host.hostActionTargetID == target.host.hostActionTargetID else {
            message = "目标会话已不可用，未发送。"
            return
        }
        prepareSend(prompt)
    }

    public func prepareSend(_ prompt: String) {
        do {
            try hostActionCoordinator.prepareSend(
                selection: selection,
                prompt: prompt,
                enabledActionHosts: enabledActionHosts
            )
        } catch {
            message = error.localizedDescription
        }
    }

    public func prepareNew(project: DeckProject, prompt: String, hostKind: DeckHostKind = .t3) {
        do {
            try hostActionCoordinator.prepareNew(
                project: project,
                prompt: prompt,
                projects: allProjects,
                hostKind: hostKind,
                enabledActionHosts: enabledActionHosts
            )
        } catch {
            message = error.localizedDescription
        }
    }

    public func cancelIntent() {
        hostActionCoordinator.cancel()
    }

    public func confirm(_ pending: ActionIntent) {
        hostActionCoordinator.confirm(
            pending,
            contextProvider: { [weak self] in
                guard let self else {
                    return HostActionCoordinator.ExecutionContext(
                        sessions: [],
                        allProjects: [],
                        preferences: DeckPreferences(projects: []),
                        t3Availability: .unavailable,
                        isT3Enabled: false
                    )
                }
                return HostActionCoordinator.ExecutionContext(
                    sessions: self.sessions,
                    allProjects: self.allProjects,
                    preferences: self.preferences,
                    t3Availability: self.t3Availability,
                    isT3Enabled: self.isT3Enabled
                )
            },
            onMessage: { [weak self] nextMessage in
                self?.message = nextMessage
            },
            onOutcome: { [weak self] deliveredIntent, succeeded in
                guard let self else { return }
                if succeeded {
                    self.lastDeliveredAction = deliveredIntent
                    self.syncCommandGateSlice()
                } else {
                    self.feedbackBannerSlice.retryActionIntent = deliveredIntent
                }
            }
        )
    }

    public func retryFailedAction() {
        guard let failed = feedbackBannerSlice.retryActionIntent, !isSending, intent == nil else { return }
        feedbackBannerSlice.retryActionIntent = nil
        do {
            switch failed.target {
            case .existing(let targetSessionID, _, let project):
                guard let targetSession = sessions.first(where: {
                    $0.host.kind == failed.hostKind
                        && $0.host.hostActionTargetID == targetSessionID
                        && $0.project.id == project.id
                        && $0.isMonitoringAvailable
                }) else {
                    message = "目标会话已不可用，未发送。"
                    return
                }
                try hostActionCoordinator.prepareSend(
                    selection: targetSession,
                    prompt: failed.prompt,
                    enabledActionHosts: enabledActionHosts
                )
            case .new(let project):
                try hostActionCoordinator.prepareNew(
                    project: project,
                    prompt: failed.prompt,
                    projects: allProjects,
                    hostKind: failed.hostKind,
                    enabledActionHosts: enabledActionHosts
                )
            }
        } catch {
            message = error.localizedDescription
            return
        }
        if let retryIntent = intent {
            confirm(retryIntent)
        }
    }

    // MARK: - Variable 0…N Spatial Anchors & T3 Shortcuts

    public func anchors(matching session: DeckSession) -> [DeckAnchor] {
        anchorCoordinator.anchors(matching: session, in: preferences.anchors, among: sessions)
    }

    public static func anchorUrgencyTier(for session: DeckSession) -> Int {
        AnchorCoordinator.urgencyTier(for: session)
    }

    public static func sortForAnchorPriority(_ sessions: [DeckSession]) -> [DeckSession] {
        AnchorCoordinator.sortForPriority(sessions)
    }

    public func matchingSessions(for anchor: DeckAnchor) -> [DeckSession] {
        anchorCoordinator.matchingSessions(for: anchor, in: sessions)
    }

    public func primarySession(for anchor: DeckAnchor) -> DeckSession? {
        anchorCoordinator.primarySession(for: anchor, in: sessions)
    }

    @discardableResult
    public func activateAnchor(_ anchor: DeckAnchor) async -> HostJumpOutcome? {
        switch anchorCoordinator.activationPlan(for: anchor, in: sessions) {
        case .jumpToSession(let chosen):
            selectSession(chosen.id, acknowledge: false)
            return await openInHost(session: chosen)
        case .openWorkspace(let path, let preferredHost):
            return await openNewSessionInHost(workspacePath: path, preferredHost: preferredHost)
        case .offlineSession(let offlineMessage):
            message = offlineMessage
            return nil
        }
    }

    public func triggerAnchor(id: UUID) {
        guard let anchor = preferences.anchors.first(where: { $0.id == id }) else { return }
        Task {
            _ = await activateAnchor(anchor)
        }
    }

    public func triggerT3SidebarShortcut(_ digit: Int) {
        guard isT3Enabled, (1...9).contains(digit) else { return }
        Task {
            if let warning = await t3Host.activateAndSelectShortcut(digit) {
                lastDesktopWarning = warning
                message = warning
            } else if let lastDesktopWarning, message == lastDesktopWarning {
                self.lastDesktopWarning = nil
                message = nil
            }
        }
    }

    @discardableResult
    public func triggerT3HostCommandShortcut(id: UUID) -> Bool {
        guard isT3Enabled,
              let command = preferences.commands.first(where: { $0.id == id }) else {
            return false
        }
        if intent != nil || isSending {
            message = "请先完成或取消当前指令。"
            return false
        }
        guard let targetSession = hostActionCoordinator.resolveShortcutTarget(
            selection: selection,
            attentionQueue: attentionQueue,
            sessions: sessions,
            preferences: preferences,
            isT3Enabled: isT3Enabled
        ) else {
            message = "没有可接收命令的 T3 会话。"
            return false
        }
        let previousIntentID = intent?.id
        prepareSend(to: targetSession, prompt: command.prompt)
        guard let activeIntent = intent, activeIntent.id != previousIntentID else {
            return false
        }
        return true
    }

    /// Confirmation-free workspace opener for empty-workspace new-session launch (Ticket #5 & Ticket #6 Anchors).
    @discardableResult
    public func openNewSessionInHost(
        workspacePath: String,
        preferredHost: DeckHostKind? = nil
    ) async -> HostJumpOutcome {
        let targetHost = preferredHost ?? (isT3Enabled ? .t3 : .codexDesktop)
        let outcome = await hostRouter.openNewSessionInHost(
            workspacePath: workspacePath,
            preferredHost: targetHost,
            t3Enabled: isT3Enabled
        )
        if let msg = outcome.userMessage {
            message = msg
        }
        return outcome
    }

    @discardableResult
    private func openInHost(session: DeckSession) async -> HostJumpOutcome {
        if feedbackBannerSlice.retrySessionID == session.id { message = nil }
        let outcome = await hostRouter.jump(to: session, t3Enabled: isT3Enabled)
        // A delivered link may already have produced a matching read receipt.
        // Reuse ordinary completion reconciliation without treating that receipt as an open.
        if case .jumped(let kind, _, .unconfirmed) = outcome, kind == .codexDesktop || kind == .t3,
           kind == session.host.kind, hostResolver is any ReminderHostResolving,
           pendingResult(matching: session)?.hasUnseenFinished == true {
            await reapplyEngineContextAsync(reResolveHosts: true)
        }
        // The host can finish opening after a newer turn has already reported an alert.
        if outcome.didJump, let current = pendingResult(matching: session) {
            if outcome.openedSession(session), outcome.openedSession(current) {
                acknowledgeSession(session.id)
            } else if current.host == session.host {
                message = outcome.userMessage ?? "未能确认已打开原会话，已保留提醒。"
                feedbackBannerSlice.retrySessionID = session.id
            }
        } else if let msg = outcome.userMessage {
            message = msg
            if case .failed = outcome { feedbackBannerSlice.retrySessionID = session.id }
        }
        return outcome
    }

    @discardableResult
    public func jumpSilently(to session: DeckSession) async -> HostJumpOutcome {
        await openInHost(session: session)
    }

    public func openSession(_ session: DeckSession) {
        Task { await openInHost(session: session) }
    }

    public func retryFailedJump() {
        guard let id = feedbackBannerSlice.retrySessionID else { return }
        guard let target = sessions.first(where: { $0.id == id }) else {
            message = "该会话已不在列表中，请刷新会话。"
            return
        }
        openSession(target)
    }

    public func openSelection() {
        guard let session = selection else { return }
        openSession(session)
    }
}

private extension DeckSession {
    func hasSamePendingResult(as requested: DeckSession) -> Bool {
        guard host.hasSameSessionTarget(as: requested.host),
              harness == requested.harness, nativeSessionId == requested.nativeSessionId,
              rootInstanceId == requested.rootInstanceId, groupId == requested.groupId,
              watermark == requested.watermark
                || (requested.isRetainedReminder && watermark.suppliesMissingCounter(for: requested.watermark)),
              (hasUnseenFinished && requested.hasUnseenFinished) || (hasUnseenError && requested.hasUnseenError)
        else { return false }
        // The matching watermarks already include the fork identity when either
        // side has no live root. T3 also owns its lineage independently of the root.
        if host.lineageMetadata != nil || isRetainedReminder || requested.isRetainedReminder { return true }
        let rootID = rootInstanceId ?? id
        let root = instances.first { $0.instanceId == rootID }
        let original = requested.instances.first { $0.instanceId == rootID }
        return root?.forkedFrom == original?.forkedFrom && (root?.role == "fork") == (original?.role == "fork")
    }
}
