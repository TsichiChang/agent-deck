import Foundation

/// The v1 wire identifier is open-ended. A catalog entry adds presentation and
/// integration capabilities but is never a prerequisite for displaying a session.
public struct DeckHarness: RawRepresentable, Codable, Identifiable, Hashable, Sendable {
    public let rawValue: String
    public var id: String { rawValue }

    public init?(rawValue: String) {
        guard rawValue.utf8.count <= 32, rawValue.wholeMatch(of: /[a-z][a-z0-9_-]*/) != nil else { return nil }
        self.rawValue = rawValue
    }

    package var hostMetadata: DeckHarnessHostMetadata { DeckHarnessHostMetadata.forHarness(self) }
    package var usesProcessHost: Bool { hostMetadata.processHost }
    package var supportsT3AsyncQuestions: Bool { rawValue == "codex" }

    /// Reverse-maps a T3 `driver` value (including driver aliases such as `claudeAgent` and
    /// `antigravity`) back to its canonical T3-correlatable `DeckHarness`, or `nil` if unknown
    /// or ineligible for T3 correlation.
    package static func fromT3Driver(_ rawDriver: String?) -> DeckHarness? {
        guard let normalized = rawDriver?.nonEmptyTrimmed?.lowercased() else { return nil }
        return DeckHarnessHostMetadata.harnessByT3Driver[normalized]
    }

    package func definition(in catalog: HarnessCatalog) -> HarnessDefinition? { catalog[self] }
    public func displayName(in catalog: HarnessCatalog) -> String { catalog.displayName(for: self) }
    public func shortLabel(in catalog: HarnessCatalog) -> String { catalog.shortLabel(for: self) }
    public func requiresHostRestartAfterSetup(in catalog: HarnessCatalog = .bundledDefault) -> Bool {
        if hostMetadata.requiresHostRestartAfterSetup { return true }
        return catalog[self]?.requiresHostRestartAfterSetup ?? false
    }

    package var definition: HarnessDefinition? { HarnessCatalog.bundledDefault[self] }
    public var displayName: String { HarnessCatalog.bundledDefault.displayName(for: self) }
    public var shortLabel: String { HarnessCatalog.bundledDefault.shortLabel(for: self) }
}

/// AgentDeck-owned Host and routing metadata overlaid on top of `agent-monitor`'s
/// domain-neutral `src/harnesses.json`. Any newly discovered harness defaults to
/// observer-only presentation so unknown tools never hijack process or T3 routing.
package struct DeckHarnessHostMetadata: Equatable, Sendable {
    package enum NativeIDRule: String, Equatable, Sendable {
        case fullRemainder
        case firstSegment
        case omitPID
    }

    package enum ProcessHostPolicy: Equatable, Sendable {
        /// Observer-only harness (e.g. DSH Web/Desktop, unknown dynamic harnesses).
        /// Never inspects Darwin process ancestry, workspace probes, or T3 SQLite.
        case observerOnly
        /// Legacy process-backed harness (`claude`, `codex`, `agy`, `pi`).
        /// Preserves T3 SQLite correlation, desktop originators, workspace fallback,
        /// and shared-marked hook/scanner PIDs.
        case flexible
        /// Exclusive-process interactive TUI harness (`openclaw`, `hermes`) per ADR-0005.
        /// Host inference requires a live, non-shared ProcessFingerprint (`process != nil && process.shared != true`);
        /// shared or processless sessions strictly degrade to read-only observer.
        case exclusiveProcessOnly

        package var allowsT3Correlation: Bool { self == .flexible }
        package var allowsWorkspaceFallback: Bool { self == .flexible }

        package func eligibleProcessFingerprint(for aggregate: MonitorSessionAggregate) -> MonitorProcessFingerprint? {
            switch self {
            case .observerOnly: nil
            case .flexible: aggregate.activeProcessFingerprint
            case .exclusiveProcessOnly: aggregate.exclusiveActiveProcessFingerprint
            }
        }

        package func isHostResolutionEligible(for aggregate: MonitorSessionAggregate) -> Bool {
            switch self {
            case .observerOnly: false
            case .flexible: true
            case .exclusiveProcessOnly: aggregate.exclusiveActiveProcessFingerprint != nil
            }
        }

        package func fallbackHostKind(for aggregate: MonitorSessionAggregate) -> DeckHostKind {
            switch self {
            case .observerOnly: .observer
            case .flexible: .unknownTerminal
            case .exclusiveProcessOnly: aggregate.exclusiveActiveProcessFingerprint != nil ? .unknownTerminal : .observer
            }
        }
    }

    package let processHostPolicy: ProcessHostPolicy
    package var processHost: Bool { processHostPolicy != .observerOnly }
    package let nativeIDRule: NativeIDRule
    package let driverAliases: [String]
    package let desktopHost: DeckHostKind?
    package let requiresHostRestartAfterSetup: Bool
    package let requiresAsyncPairingVerification: Bool

    static let observerDefault = Self(
        processHostPolicy: .observerOnly,
        nativeIDRule: .fullRemainder,
        driverAliases: [],
        desktopHost: nil,
        requiresHostRestartAfterSetup: false,
        requiresAsyncPairingVerification: false
    )

    static let byHarnessID: [String: Self] = [
        "claude": .init(
            processHostPolicy: .flexible,
            nativeIDRule: .firstSegment,
            driverAliases: ["claudeagent"],
            desktopHost: nil,
            requiresHostRestartAfterSetup: false,
            requiresAsyncPairingVerification: false
        ),
        "codex": .init(
            processHostPolicy: .flexible,
            nativeIDRule: .fullRemainder,
            driverAliases: [],
            desktopHost: .codexDesktop,
            requiresHostRestartAfterSetup: false,
            requiresAsyncPairingVerification: false
        ),
        "agy": .init(
            processHostPolicy: .flexible,
            nativeIDRule: .fullRemainder,
            driverAliases: ["antigravity"],
            desktopHost: nil,
            requiresHostRestartAfterSetup: false,
            requiresAsyncPairingVerification: false
        ),
        "pi": .init(
            processHostPolicy: .flexible,
            nativeIDRule: .omitPID,
            driverAliases: [],
            desktopHost: nil,
            requiresHostRestartAfterSetup: false,
            requiresAsyncPairingVerification: false
        ),
        "dsh": .init(
            processHostPolicy: .observerOnly,
            nativeIDRule: .fullRemainder,
            driverAliases: [],
            desktopHost: nil,
            requiresHostRestartAfterSetup: true,
            requiresAsyncPairingVerification: false
        ),
        "dsh-desktop": .init(
            processHostPolicy: .observerOnly,
            nativeIDRule: .fullRemainder,
            driverAliases: [],
            desktopHost: nil,
            requiresHostRestartAfterSetup: true,
            requiresAsyncPairingVerification: false
        ),
        "openclaw": .init(
            processHostPolicy: .exclusiveProcessOnly,
            nativeIDRule: .fullRemainder,
            driverAliases: [],
            desktopHost: nil,
            requiresHostRestartAfterSetup: true,
            requiresAsyncPairingVerification: true
        ),
        "hermes": .init(
            processHostPolicy: .exclusiveProcessOnly,
            nativeIDRule: .fullRemainder,
            driverAliases: [],
            desktopHost: nil,
            requiresHostRestartAfterSetup: true,
            requiresAsyncPairingVerification: false
        )
    ]

    static let harnessByT3Driver: [String: DeckHarness] = {
        var map: [String: DeckHarness] = [:]
        for (harnessID, metadata) in byHarnessID where metadata.processHostPolicy.allowsT3Correlation {
            guard let harness = DeckHarness(rawValue: harnessID) else { continue }
            map[harnessID.lowercased()] = harness
            for alias in metadata.driverAliases {
                map[alias.lowercased()] = harness
            }
        }
        return map
    }()

    static func forHarness(_ harness: DeckHarness) -> Self {
        byHarnessID[harness.rawValue] ?? .observerDefault
    }
}

/// Combined harness definition built from `agent-monitor`'s `src/harnesses.json`
/// plus AgentDeck's local Host/UI metadata overlay.
public struct HarnessDefinition: Identifiable, Equatable, Sendable {
    public let id: DeckHarness
    public let displayName: String
    public let shortLabel: String?
    public let setupHint: String?
    public let launch: [String]?
    let hostMetadata: DeckHarnessHostMetadata

    public init(
        id: DeckHarness,
        displayName: String,
        shortLabel: String? = nil,
        setupHint: String? = nil,
        launch: [String]? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.shortLabel = shortLabel
        self.setupHint = setupHint
        self.launch = launch
        self.hostMetadata = DeckHarnessHostMetadata.forHarness(id)
    }

    init(
        id: DeckHarness,
        displayName: String,
        shortLabel: String?,
        setupHint: String?,
        launch: [String]?,
        hostMetadata: DeckHarnessHostMetadata
    ) {
        self.id = id
        self.displayName = displayName
        self.shortLabel = shortLabel
        self.setupHint = setupHint
        self.launch = launch
        self.hostMetadata = hostMetadata
    }

    public var requiresHostRestartAfterSetup: Bool {
        hostMetadata.requiresHostRestartAfterSetup || (setupHint?.nonEmptyTrimmed != nil)
    }

    package var processHost: Bool { hostMetadata.processHost }
    package var processHostPolicy: DeckHarnessHostMetadata.ProcessHostPolicy { hostMetadata.processHostPolicy }
    package var nativeIDRule: DeckHarnessHostMetadata.NativeIDRule { hostMetadata.nativeIDRule }
    package var driverAliases: [String] { hostMetadata.driverAliases }
    package var desktopHost: DeckHostKind? { hostMetadata.desktopHost }

    package static var catalog: [Self] { HarnessCatalog.bundledDefault.definitions }

    // Manual plugins are opt-in per launch. Never execute a command from the catalog.
    public func launchCommand(runtime: String) -> String? {
        guard var arguments = launch, let file = arguments.popLast() else { return nil }
        arguments.append(URL(fileURLWithPath: runtime).appendingPathComponent(file).path)
        return arguments.map { arg in
            if !arg.isEmpty && arg.allSatisfy({ $0.isLetter || $0.isNumber || "-_./".contains($0) }) { return arg }
            return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

/// Runtime-supplied catalog loaded from a prepared `agent-monitor` directory.
public struct HarnessCatalog: Equatable, Sendable {
    private struct MonitorCatalogEntry: Decodable {
        let id: DeckHarness
        let displayName: String
        let shortLabel: String?
        let setupHint: String?
        let launch: [String]?
    }

    public let definitions: [HarnessDefinition]
    private let definitionsByID: [DeckHarness: HarnessDefinition]

    public init(definitions: [HarnessDefinition]) {
        self.definitions = definitions
        self.definitionsByID = Dictionary(
            definitions.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    public subscript(harness: DeckHarness) -> HarnessDefinition? {
        definitionsByID[harness]
    }

    public func displayName(for harness: DeckHarness) -> String {
        definitionsByID[harness]?.displayName ?? harness.rawValue
    }

    public func shortLabel(for harness: DeckHarness) -> String {
        definitionsByID[harness]?.shortLabel ?? displayName(for: harness)
    }

    public static func load(fromRuntimeDirectory directory: URL) -> HarnessCatalog {
        let url = directory.appendingPathComponent("src/harnesses.json")
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([MonitorCatalogEntry].self, from: data) else {
            return HarnessCatalog(definitions: [])
        }
        return HarnessCatalog(definitions: entries.map { entry in
            HarnessDefinition(
                id: entry.id,
                displayName: entry.displayName,
                shortLabel: entry.shortLabel,
                setupHint: entry.setupHint,
                launch: entry.launch,
                hostMetadata: DeckHarnessHostMetadata.forHarness(entry.id)
            )
        })
    }

    /// Locates a bundled `agent-monitor` directory containing `src/harnesses.json` using pure
    /// `Foundation` lookup (`AGENTDECK_MONITOR_BUNDLE_DIR` -> `Bundle.main` resources -> upward
    /// walk from `sourceFilePath`), keeping `DeckHarness` decoupled from `AgentMonitorRuntime`.
    public static func locateBundledRuntimeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        startingFrom sourceFilePath: String = #filePath,
        fileManager: FileManager = .default
    ) -> URL? {
        if let override = environment["AGENTDECK_MONITOR_BUNDLE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if let bundled = bundleResourceURL?.appendingPathComponent("agent-monitor", isDirectory: true),
           fileManager.fileExists(atPath: bundled.appendingPathComponent("src/harnesses.json").path) {
            return bundled
        }
        var current = URL(fileURLWithPath: sourceFilePath).standardizedFileURL
        var isDirectory: ObjCBool = false
        if !fileManager.fileExists(atPath: current.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
            current = current.deletingLastPathComponent()
        }
        while true {
            let candidate = current.appendingPathComponent("Vendor/agent-monitor", isDirectory: true)
            if fileManager.fileExists(atPath: candidate.appendingPathComponent("src/harnesses.json").path) {
                return candidate
            }
            if current.path == "/" {
                return nil
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                return nil
            }
            current = parent
        }
    }

    public static func loadBundledDefault(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        startingFrom sourceFilePath: String = #filePath,
        fileManager: FileManager = .default
    ) -> HarnessCatalog {
        guard let directory = locateBundledRuntimeDirectory(
            environment: environment,
            bundleResourceURL: bundleResourceURL,
            startingFrom: sourceFilePath,
            fileManager: fileManager
        ) else {
            return HarnessCatalog(definitions: [])
        }
        return load(fromRuntimeDirectory: directory)
    }

    public static let bundledDefault: HarnessCatalog = loadBundledDefault()
}
