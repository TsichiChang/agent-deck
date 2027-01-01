import AgentDeckDomain
import AgentDeckRuntime
import AgentDeckUI
import AppKit
import Darwin
import Foundation

@main
struct AgentDeckTestAppMain {
    @MainActor
    static func main() {
        let config: TestAppLaunchConfig
        do {
            config = try TestAppLaunchConfig.loadFromEnvironment()
        } catch {
            FileHandle.standardError.write(Data("[AgentDeckTestApp] \(error.localizedDescription)\n".utf8))
            Darwin.exit(2)
        }

        let fm = FileManager.default
        let profileDir = URL(fileURLWithPath: config.profileDirectory, isDirectory: true).standardizedFileURL
        let isolatedHomeDir = profileDir.appendingPathComponent("home", isDirectory: true)
        let preferencesURL = profileDir.appendingPathComponent("preferences.json")
        let defaultsFileURL = profileDir.appendingPathComponent("defaults.plist")

        do {
            try fm.createDirectory(at: profileDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: isolatedHomeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if let initialPrefs = config.initialPreferences, !fm.fileExists(atPath: preferencesURL.path) {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(initialPrefs)
                try data.write(to: preferencesURL, options: .atomic)
            }
        } catch {
            FileHandle.standardError.write(Data("[AgentDeckTestApp] Failed to prepare isolated profile dir: \(error.localizedDescription)\n".utf8))
            Darwin.exit(3)
        }

        let safeRunToken = config.runID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let suiteName = "com.agentdeck.testapp.profile.\(safeRunToken.isEmpty ? UUID().uuidString.lowercased() : safeRunToken)"
        guard let ephemeralDefaults = UserDefaults(suiteName: suiteName) else {
            FileHandle.standardError.write(Data("[AgentDeckTestApp] Failed to allocate isolated UserDefaults suite.\n".utf8))
            Darwin.exit(4)
        }
        ephemeralDefaults.removePersistentDomain(forName: suiteName)
        if fm.fileExists(atPath: defaultsFileURL.path),
           let persisted = NSDictionary(contentsOf: defaultsFileURL) as? [String: Any],
           !persisted.isEmpty {
            ephemeralDefaults.setPersistentDomain(persisted, forName: suiteName)
        }

        let flushDefaults: @Sendable () -> Void = {
            let domain = UserDefaults(suiteName: suiteName)?.persistentDomain(forName: suiteName) ?? [:]
            if domain.isEmpty && !FileManager.default.fileExists(atPath: defaultsFileURL.path) {
                return
            }
            if let data = try? PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0) {
                try? data.write(to: defaultsFileURL, options: .atomic)
            }
        }

        let observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: ephemeralDefaults,
            queue: nil
        ) { _ in
            flushDefaults()
        }

        let recorder = TestRequestRecorder(path: config.recordedRequestsPath)
        let monitorStream = PresetMonitorStream(snapshot: config.presetSnapshot)
        let setupService = MockSetupService(
            detectedHarnesses: config.detectedHarnesses,
            isolatedHomeDir: isolatedHomeDir.path
        )
        let hostResolver = PresetHostResolver(specs: config.presetHosts ?? [:])
        let hostRouter = RecordingHostRouter(
            rules: config.jumpRules,
            recorder: recorder,
            monitorStream: monitorStream
        )
        let actionPerformer = RecordingHostActionPerformer(
            hostKind: .t3,
            isActionAvailable: config.t3Available,
            rules: config.actionRules,
            recorder: recorder
        )
        let ambientController = RecordingAmbientController(recorder: recorder)
        let preferenceStore = PreferenceStore(url: preferencesURL, writeMode: .synchronous)

        let dependencies = DeckAppRuntimeDependencies(
            isIsolatedProfile: true,
            autoUpdateEnabled: false,
            loginItemMutationEnabled: false,
            settingsWindowFrameAutosaveName: "",
            userDefaults: ephemeralDefaults,
            homeDirectory: isolatedHomeDir.path,
            defaultProjectPath: config.defaultProjectPath,
            monitorService: monitorStream,
            setT3AcpScanEnabled: { _ in },
            setupService: setupService,
            prepareOnboardingCatalog: { .bundledDefault },
            t3Host: .noop(),
            hostResolver: hostResolver,
            hostRouter: hostRouter,
            actionPerformers: [actionPerformer],
            preferenceStore: preferenceStore,
            harnessCatalog: .bundledDefault,
            harnessCatalogProvider: nil,
            made90PresenceProbe: .constant(config.made90Detected),
            hotkeyBackend: NoopHotkeyPlatformBackend(),
            systemPermissionsEnabled: false,
            allowTCCReset: false,
            activationPolicyOverride: .regular,
            makeUpdater: { _ in AppUpdater.disabled(defaults: ephemeralDefaults) },
            ambientController: ambientController,
            cleanup: {
                NotificationCenter.default.removeObserver(observer)
                flushDefaults()
                ephemeralDefaults.removePersistentDomain(forName: suiteName)
                UserDefaults.standard.removePersistentDomain(forName: suiteName)
                let plistURL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Preferences/\(suiteName).plist")
                try? FileManager.default.removeItem(at: plistURL)
            }
        )

        let app = NSApplication.shared
        let delegate = DeckAppDelegate(dependencies: dependencies)
        delegate.installTerminationSignalHandlers()
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
