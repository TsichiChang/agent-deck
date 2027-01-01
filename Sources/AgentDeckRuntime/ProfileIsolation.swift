import AgentDeckDomain
import Darwin
import Foundation

// MARK: - Profile Isolation Errors

public enum ProfileIsolationError: LocalizedError, Equatable, Sendable {
    case invalidProfileDirectory(path: String, reason: String)
    case invalidSocketPath(path: String, reason: String)
    case profileAlreadyInUse(active: ProfileInstanceIdentity)
    case ambiguousInstanceIdentity(path: String, reason: String)
    case filesystemError(operation: String, path: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .invalidProfileDirectory(let path, let reason):
            return "独立配置目录无效（\(path)）：\(reason)"
        case .invalidSocketPath(let path, let reason):
            return "独立监控通信通道路径无效（\(path)）：\(reason)"
        case .profileAlreadyInUse(let active):
            return "独立配置目录正由另一运行实例使用（PID \(active.pid)，runID \(active.runID)，包来源 \(active.bundlePath)），已拒绝接管。"
        case .ambiguousInstanceIdentity(let path, let reason):
            return "无法确认独立配置目录的实例身份（\(path)）：\(reason)。已停止操作以保护现有文件与日常实例。"
        case .filesystemError(let operation, let path, let detail):
            return "独立配置目录\(operation)失败（\(path)）：\(detail)"
        }
    }
}

// MARK: - Instance Identity & Created Resources

public struct ProfileCreatedResources: Codable, Equatable, Sendable {
    public let socketFile: String
    public let temporaryDirectories: [String]
    public let createdRunContainerDirectory: String?
    public let instanceFile: String

    public init(
        socketFile: String,
        temporaryDirectories: [String],
        createdRunContainerDirectory: String?,
        instanceFile: String
    ) {
        self.socketFile = socketFile
        self.temporaryDirectories = temporaryDirectories
        self.createdRunContainerDirectory = createdRunContainerDirectory
        self.instanceFile = instanceFile
    }
}

public struct ProfileInstanceIdentity: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let runID: String
    public let pid: Int32
    public let processStartTimestamp: Double
    public let bundlePath: String
    public let executablePath: String
    public let profileDirectory: String
    public let projectPath: String?
    public let socketPath: String
    public let monitorRuntimeDirectory: String
    public let monitorHomeDirectory: String
    public let userDefaultsSuiteName: String
    public var monitorChildPID: Int32?
    public var monitorChildExecutablePath: String?
    public let createdResources: ProfileCreatedResources
    public let startedAt: Date

    public init(
        schemaVersion: Int = ProfileInstanceIdentity.currentSchemaVersion,
        runID: String,
        pid: Int32,
        processStartTimestamp: Double,
        bundlePath: String,
        executablePath: String,
        profileDirectory: String,
        projectPath: String?,
        socketPath: String,
        monitorRuntimeDirectory: String,
        monitorHomeDirectory: String,
        userDefaultsSuiteName: String,
        monitorChildPID: Int32? = nil,
        monitorChildExecutablePath: String? = nil,
        createdResources: ProfileCreatedResources,
        startedAt: Date
    ) {
        self.schemaVersion = schemaVersion
        self.runID = runID
        self.pid = pid
        self.processStartTimestamp = processStartTimestamp
        self.bundlePath = bundlePath
        self.executablePath = executablePath
        self.profileDirectory = profileDirectory
        self.projectPath = projectPath
        self.socketPath = socketPath
        self.monitorRuntimeDirectory = monitorRuntimeDirectory
        self.monitorHomeDirectory = monitorHomeDirectory
        self.userDefaultsSuiteName = userDefaultsSuiteName
        self.monitorChildPID = monitorChildPID
        self.monitorChildExecutablePath = monitorChildExecutablePath
        self.createdResources = createdResources
        self.startedAt = startedAt
    }

    public static func load(from url: URL) throws -> ProfileInstanceIdentity {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ProfileIsolationError.ambiguousInstanceIdentity(
                path: url.path,
                reason: "无法读取实例身份文件：\(error.localizedDescription)"
            )
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded: ProfileInstanceIdentity
        do {
            decoded = try decoder.decode(ProfileInstanceIdentity.self, from: data)
        } catch {
            throw ProfileIsolationError.ambiguousInstanceIdentity(
                path: url.path,
                reason: "实例身份文件格式损坏或字段缺失：\(error.localizedDescription)"
            )
        }
        guard decoded.schemaVersion == currentSchemaVersion,
              !decoded.runID.isEmpty,
              decoded.pid > 0,
              !decoded.bundlePath.isEmpty,
              !decoded.profileDirectory.isEmpty,
              !decoded.socketPath.isEmpty else {
            throw ProfileIsolationError.ambiguousInstanceIdentity(
                path: url.path,
                reason: "实例身份记录版本或核心标识无效（schemaVersion=\(decoded.schemaVersion)）"
            )
        }
        return decoded
    }

    public func writeAtomically(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

// MARK: - Process Inspection Seam

public struct ProfileProcessInspector: Sendable {
    public let isProcessAlive: @Sendable (Int32) -> Bool
    public let executablePathForPID: @Sendable (Int32) -> String?
    public let processStartTimestamp: @Sendable (Int32) -> Double?
    public let terminateProcess: @Sendable (Int32) -> Void

    public init(
        isProcessAlive: @escaping @Sendable (Int32) -> Bool,
        executablePathForPID: @escaping @Sendable (Int32) -> String?,
        processStartTimestamp: @escaping @Sendable (Int32) -> Double?,
        terminateProcess: @escaping @Sendable (Int32) -> Void
    ) {
        self.isProcessAlive = isProcessAlive
        self.executablePathForPID = executablePathForPID
        self.processStartTimestamp = processStartTimestamp
        self.terminateProcess = terminateProcess
    }

    public static let live = ProfileProcessInspector(
        isProcessAlive: { pid in
            guard pid > 0 else { return false }
            if Darwin.kill(pid, 0) == 0 {
                return true
            }
            return errno == EPERM
        },
        executablePathForPID: { pid in
            guard pid > 0 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return nil }
            let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
            return String(decoding: bytes, as: UTF8.self)
        },
        processStartTimestamp: { pid in
            guard pid > 0 else { return nil }
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            let status = mib.withUnsafeMutableBufferPointer { ptr in
                sysctl(ptr.baseAddress, u_int(ptr.count), &info, &size, nil, 0)
            }
            guard status == 0, size > 0 else { return nil }
            let tv = info.kp_proc.p_starttime
            return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0
        },
        terminateProcess: { pid in
            guard pid > 0 else { return }
            _ = Darwin.kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(0.35)
            while Date() < deadline {
                if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
                    return
                }
                usleep(10_000)
            }
            if Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    )
}

// MARK: - Cleanup Report

public struct ProfileCleanupReport: Equatable, Sendable {
    public enum Status: Equatable, Sendable {
        case cleaned
        case alreadyCleaned
        case refusedAmbiguousIdentity(reason: String)
    }

    public let status: Status
    public let removedPaths: [String]
    public let preservedPaths: [String]
    public let terminatedChildPID: Int32?
    public let removedUserDefaultsSuite: String?

    public init(
        status: Status,
        removedPaths: [String] = [],
        preservedPaths: [String] = [],
        terminatedChildPID: Int32? = nil,
        removedUserDefaultsSuite: String? = nil
    ) {
        self.status = status
        self.removedPaths = removedPaths
        self.preservedPaths = preservedPaths
        self.terminatedChildPID = terminatedChildPID
        self.removedUserDefaultsSuite = removedUserDefaultsSuite
    }
}

// MARK: - Isolated Profile Session

/// Owns all per-profile storage paths, per-run socket path allocation, isolated `UserDefaults`
/// persistence, instance identity metadata, and identity-verified teardown for `--profile <dir>`.
public final class IsolatedProfileSession: @unchecked Sendable {
    /// macOS `sockaddr_un.sun_path` max byte length (`transport.js` enforces `Buffer.byteLength(path) < 104`).
    public static let maxDarwinSocketPathBytes = 104

    private let lock = NSLock()
    private let processInspector: ProfileProcessInspector
    private var currentIdentity: ProfileInstanceIdentity
    private var isCleanedUp = false
    private var defaultsObserver: NSObjectProtocol?

    public let profileDirectory: URL
    public let preferencesURL: URL
    public let readStateURL: URL
    public let defaultsFileURL: URL
    public let monitorRuntimeDirectory: URL
    public let monitorHomeDirectory: URL
    public let instanceFileURL: URL
    public let socketPath: String
    public let userDefaults: UserDefaults

    public var identity: ProfileInstanceIdentity {
        lock.withLock { currentIdentity }
    }

    private init(
        identity: ProfileInstanceIdentity,
        profileDirectory: URL,
        preferencesURL: URL,
        readStateURL: URL,
        defaultsFileURL: URL,
        monitorRuntimeDirectory: URL,
        monitorHomeDirectory: URL,
        instanceFileURL: URL,
        socketPath: String,
        userDefaults: UserDefaults,
        processInspector: ProfileProcessInspector
    ) {
        self.currentIdentity = identity
        self.profileDirectory = profileDirectory
        self.preferencesURL = preferencesURL
        self.readStateURL = readStateURL
        self.defaultsFileURL = defaultsFileURL
        self.monitorRuntimeDirectory = monitorRuntimeDirectory
        self.monitorHomeDirectory = monitorHomeDirectory
        self.instanceFileURL = instanceFileURL
        self.socketPath = socketPath
        self.userDefaults = userDefaults
        self.processInspector = processInspector

        self.defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: userDefaults,
            queue: nil
        ) { [weak self] _ in
            self?.flushUserDefaults()
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    public static func prepare(
        profileDirectory rawProfileDirectory: URL,
        projectPath: String? = nil,
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        runID: String = UUID().uuidString.lowercased(),
        processInspector: ProfileProcessInspector = .live,
        fallbackSocketParentDirectory: URL = URL(fileURLWithPath: "/tmp", isDirectory: true)
    ) throws -> IsolatedProfileSession {
        let fm = FileManager.default
        let standardizedRaw = rawProfileDirectory.standardizedFileURL

        // 1. Validate profile directory without touching pre-existing regular files.
        var isDir: ObjCBool = false
        let preExisted = fm.fileExists(atPath: standardizedRaw.path, isDirectory: &isDir)
        if preExisted && !isDir.boolValue {
            throw ProfileIsolationError.invalidProfileDirectory(
                path: standardizedRaw.path,
                reason: "目标路径已存在且不是目录"
            )
        }

        // Track every resource created during this call so any subsequent error rolls back cleanly.
        var rollbackDirs: [URL] = []
        var rollbackEmptyContainerDir: URL?
        var rollbackSuiteName: String?
        func rollbackPartialCreation() {
            if let suite = rollbackSuiteName {
                UserDefaults.standard.removePersistentDomain(forName: suite)
                Self.removePreferencesPlistIfPresent(suiteName: suite, fileManager: fm)
            }
            for dir in rollbackDirs.reversed() {
                try? fm.removeItem(at: dir)
            }
            if let container = rollbackEmptyContainerDir {
                _ = Darwin.rmdir(container.path)
            }
        }

        do {
            if !preExisted {
                try fm.createDirectory(
                    at: standardizedRaw,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }

            let resolvedProfileDir = standardizedRaw.resolvingSymlinksInPath().standardizedFileURL
            let instanceFileURL = resolvedProfileDir.appendingPathComponent("instance.json")

            // 2. Check for existing instance identity so we never hijack an active run or corrupt unknown state.
            if fm.fileExists(atPath: instanceFileURL.path) {
                let existing = try ProfileInstanceIdentity.load(from: instanceFileURL)
                if Self.isIdentityActivelyRunning(existing, using: processInspector) {
                    throw ProfileIsolationError.profileAlreadyInUse(active: existing)
                }
            }

            // 3. Ensure isolated home directory exists inside profileDir (keeps scanners off user's real ~/).
            let monitorHomeDir = resolvedProfileDir.appendingPathComponent("home", isDirectory: true)
            if !fm.fileExists(atPath: monitorHomeDir.path) {
                try fm.createDirectory(
                    at: monitorHomeDir,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }

            // 4. Resolve and prepare per-run Unix socket path (< 104 UTF-8 bytes + exact 0700 parent dir).
            let socketAllocation = try allocateSocketPath(
                profileDirectory: resolvedProfileDir,
                runID: runID,
                environment: environment,
                fallbackParentDirectory: fallbackSocketParentDirectory,
                fileManager: fm
            )
            rollbackDirs.append(contentsOf: socketAllocation.createdTempDirs)
            rollbackEmptyContainerDir = socketAllocation.createdRunContainerDir

            // 5. Prepare ephemeral UserDefaults suite seeded from <profileDir>/defaults.plist.
            let sanitizedRunToken = runID.filter { $0.isLetter || $0.isNumber || $0 == "-" }
            let suiteName = "org.agentdeck.profile.\(sanitizedRunToken.isEmpty ? UUID().uuidString.lowercased() : sanitizedRunToken)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                throw ProfileIsolationError.filesystemError(
                    operation: "创建独立偏好存储域",
                    path: suiteName,
                    detail: "UserDefaults(suiteName:) 返回 nil"
                )
            }
            rollbackSuiteName = suiteName
            defaults.removePersistentDomain(forName: suiteName)

            let defaultsFileURL = resolvedProfileDir.appendingPathComponent("defaults.plist")
            if fm.fileExists(atPath: defaultsFileURL.path),
               let persisted = NSDictionary(contentsOf: defaultsFileURL) as? [String: Any],
               !persisted.isEmpty {
                defaults.setPersistentDomain(persisted, forName: suiteName)
            }

            let preferencesURL = resolvedProfileDir.appendingPathComponent("preferences.json")
            let readStateURL = FileSessionReadStateStore(preferencesURL: preferencesURL).url
            let monitorRuntimeDir = resolvedProfileDir.appendingPathComponent("agent-monitor", isDirectory: true)

            let resolvedBundlePath = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedExecPath = (executableURL ?? bundleURL).resolvingSymlinksInPath().standardizedFileURL.path
            let startTS = processInspector.processStartTimestamp(currentPID) ?? Date().timeIntervalSince1970

            let createdResources = ProfileCreatedResources(
                socketFile: socketAllocation.socketPath,
                temporaryDirectories: socketAllocation.createdTempDirs.map(\.path),
                createdRunContainerDirectory: socketAllocation.createdRunContainerDir?.path,
                instanceFile: instanceFileURL.path
            )

            let identity = ProfileInstanceIdentity(
                runID: runID,
                pid: currentPID,
                processStartTimestamp: startTS,
                bundlePath: resolvedBundlePath,
                executablePath: resolvedExecPath,
                profileDirectory: resolvedProfileDir.path,
                projectPath: projectPath,
                socketPath: socketAllocation.socketPath,
                monitorRuntimeDirectory: monitorRuntimeDir.path,
                monitorHomeDirectory: monitorHomeDir.path,
                userDefaultsSuiteName: suiteName,
                createdResources: createdResources,
                startedAt: Date()
            )
            try identity.writeAtomically(to: instanceFileURL)

            return IsolatedProfileSession(
                identity: identity,
                profileDirectory: resolvedProfileDir,
                preferencesURL: preferencesURL,
                readStateURL: readStateURL,
                defaultsFileURL: defaultsFileURL,
                monitorRuntimeDirectory: monitorRuntimeDir,
                monitorHomeDirectory: monitorHomeDir,
                instanceFileURL: instanceFileURL,
                socketPath: socketAllocation.socketPath,
                userDefaults: defaults,
                processInspector: processInspector
            )
        } catch {
            rollbackPartialCreation()
            throw error
        }
    }

    public func recordMonitorChildPID(_ pid: Int32?, executablePath: String? = nil) {
        let updated: ProfileInstanceIdentity? = lock.withLock {
            guard !isCleanedUp else { return nil }
            guard currentIdentity.monitorChildPID != pid || currentIdentity.monitorChildExecutablePath != executablePath else {
                return nil
            }
            currentIdentity.monitorChildPID = pid
            currentIdentity.monitorChildExecutablePath = executablePath
            return currentIdentity
        }
        if let updated {
            try? updated.writeAtomically(to: instanceFileURL)
        }
    }

    public func flushUserDefaults() {
        let suiteName = lock.withLock { isCleanedUp ? nil : currentIdentity.userDefaultsSuiteName }
        guard let suiteName else { return }
        let domain = userDefaults.persistentDomain(forName: suiteName) ?? [:]
        let fm = FileManager.default
        if domain.isEmpty && !fm.fileExists(atPath: defaultsFileURL.path) {
            return
        }
        if let data = try? PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0) {
            try? data.write(to: defaultsFileURL, options: .atomic)
        }
    }

    public func makePreferenceStore(writeMode: PreferenceStore.WriteMode = .asynchronous) -> PreferenceStore {
        PreferenceStore(url: preferencesURL, writeMode: writeMode)
    }

    public func makeMonitorRuntime(
        sourceDirectory: URL = AgentMonitorRuntimeSync.defaultBundledRuntimeDirectory(),
        fallbackNodeHomeDir: String = FileManager.default.homeDirectoryForCurrentUser.path,
        nodeOverride: ResolvedNodeRuntime? = nil,
        probeLoginShellPath: Bool = true
    ) -> AgentMonitorRuntime {
        let runtimeSync = AgentMonitorRuntimeSync(
            sourceDirectory: sourceDirectory,
            destinationDirectory: monitorRuntimeDirectory
        )
        return AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: runtimeSync,
                homeDir: monitorHomeDirectory.path,
                nodeOverride: nodeOverride,
                probeLoginShellPath: probeLoginShellPath
            ),
            nodeResolver: { runtimeDir, bundledDir, _, probeShell in
                NodeRuntimeResolver.resolve(
                    runtimeDirectory: runtimeDir,
                    bundledRuntimeDirectory: bundledDir,
                    homeDir: fallbackNodeHomeDir,
                    probeLoginShellPath: probeShell
                )
            }
        )
    }

    public func makeMonitorOptions(
        watchedHarnesses: [DeckHarness]? = nil,
        scanIntervalMilliseconds: Int = 5000,
        enableT3AcpScan: Bool = true
    ) -> AgentMonitorRuntime.MonitorOptions {
        AgentMonitorRuntime.MonitorOptions(
            socketPath: socketPath,
            watchedHarnesses: watchedHarnesses,
            scanIntervalMilliseconds: scanIntervalMilliseconds,
            enableT3AcpScan: enableT3AcpScan
        )
    }

    @discardableResult
    public func cleanup() -> ProfileCleanupReport {
        let expected: ProfileInstanceIdentity? = lock.withLock {
            guard !isCleanedUp else { return nil }
            return currentIdentity
        }
        guard let expected else {
            return ProfileCleanupReport(status: .alreadyCleaned)
        }

        // Detach observer before mutating/purging defaults.
        if let observer = lock.withLock({ () -> NSObjectProtocol? in
            defer { defaultsObserver = nil }
            return defaultsObserver
        }) {
            NotificationCenter.default.removeObserver(observer)
        }

        let fm = FileManager.default

        // Re-verify on-disk instance identity BEFORE deleting any file or signaling any child process.
        guard fm.fileExists(atPath: instanceFileURL.path) else {
            return ProfileCleanupReport(
                status: .refusedAmbiguousIdentity(
                    reason: "实例身份文件缺失（\(instanceFileURL.path)），无法确认当前目录归属本轮运行，已停止清理。"
                )
            )
        }

        let onDisk: ProfileInstanceIdentity
        do {
            onDisk = try ProfileInstanceIdentity.load(from: instanceFileURL)
        } catch {
            return ProfileCleanupReport(
                status: .refusedAmbiguousIdentity(reason: error.localizedDescription)
            )
        }

        guard onDisk.runID == expected.runID,
              onDisk.pid == expected.pid,
              onDisk.bundlePath == expected.bundlePath,
              onDisk.profileDirectory == expected.profileDirectory,
              onDisk.socketPath == expected.socketPath else {
            return ProfileCleanupReport(
                status: .refusedAmbiguousIdentity(
                    reason: "实例身份不匹配（期望 runID=\(expected.runID) pid=\(expected.pid) bundle=\(expected.bundlePath)，磁盘记录 runID=\(onDisk.runID) pid=\(onDisk.pid) bundle=\(onDisk.bundlePath)），已停止清理以防误伤其他实例。"
                )
            )
        }

        // Flush profile defaults into <profileDir>/defaults.plist before removing the ephemeral suite.
        flushUserDefaults()
        userDefaults.removePersistentDomain(forName: expected.userDefaultsSuiteName)
        UserDefaults.standard.removePersistentDomain(forName: expected.userDefaultsSuiteName)
        Self.removePreferencesPlistIfPresent(suiteName: expected.userDefaultsSuiteName, fileManager: fm)

        // Terminate only this run's recorded monitor child if still alive and matching its executable.
        var terminatedChild: Int32?
        if let childPID = onDisk.monitorChildPID ?? expected.monitorChildPID,
           childPID > 0,
           processInspector.isProcessAlive(childPID) {
            let liveExec = processInspector.executablePathForPID(childPID)
            let expectedExec = onDisk.monitorChildExecutablePath ?? expected.monitorChildExecutablePath
            let execMatches = expectedExec == nil
                || liveExec == nil
                || URL(fileURLWithPath: liveExec!).resolvingSymlinksInPath().standardizedFileURL.path
                    == URL(fileURLWithPath: expectedExec!).resolvingSymlinksInPath().standardizedFileURL.path
            if execMatches {
                processInspector.terminateProcess(childPID)
                terminatedChild = childPID
            }
        }

        var removedPaths: [String] = []
        var preservedPaths: [String] = []

        // 1. Remove per-run socket file if present.
        let socketFile = expected.createdResources.socketFile
        if fm.fileExists(atPath: socketFile) {
            if (try? fm.removeItem(atPath: socketFile)) != nil {
                removedPaths.append(socketFile)
            }
        }

        // 2. Remove ONLY per-run temporary directories created by this run.
        for tempDir in expected.createdResources.temporaryDirectories.reversed() {
            guard fm.fileExists(atPath: tempDir) else { continue }
            if (try? fm.removeItem(atPath: tempDir)) != nil {
                removedPaths.append(tempDir)
            }
        }

        // 3. Remove `<profileDir>/run` container ONLY if this run created it AND it is now empty.
        if let runContainer = expected.createdResources.createdRunContainerDirectory,
           fm.fileExists(atPath: runContainer) {
            if let contents = try? fm.contentsOfDirectory(atPath: runContainer), contents.isEmpty {
                if Darwin.rmdir(runContainer) == 0 {
                    removedPaths.append(runContainer)
                }
            } else {
                preservedPaths.append(runContainer)
            }
        }

        // 4. Remove instance.json for this run.
        if fm.fileExists(atPath: instanceFileURL.path) {
            if (try? fm.removeItem(at: instanceFileURL)) != nil {
                removedPaths.append(instanceFileURL.path)
            }
        }

        // Record persistent profile artifacts preserved for recovery.
        for keep in [preferencesURL.path, readStateURL.path, defaultsFileURL.path, profileDirectory.path] where fm.fileExists(atPath: keep) {
            preservedPaths.append(keep)
        }

        lock.withLock { isCleanedUp = true }

        return ProfileCleanupReport(
            status: .cleaned,
            removedPaths: removedPaths,
            preservedPaths: preservedPaths,
            terminatedChildPID: terminatedChild,
            removedUserDefaultsSuite: expected.userDefaultsSuiteName
        )
    }

    // MARK: - Helpers

    private struct SocketAllocation {
        let socketPath: String
        let createdTempDirs: [URL]
        let createdRunContainerDir: URL?
    }

    private static func allocateSocketPath(
        profileDirectory: URL,
        runID: String,
        environment: [String: String],
        fallbackParentDirectory: URL,
        fileManager fm: FileManager
    ) throws -> SocketAllocation {
        if let rawOverride = environment["AGENT_MONITOR_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOverride.isEmpty {
            try validateSocketPathSyntax(rawOverride)
            let socketURL = URL(fileURLWithPath: rawOverride)
            let parentDir = socketURL.deletingLastPathComponent()
            var isDir: ObjCBool = false
            let parentExists = fm.fileExists(atPath: parentDir.path, isDirectory: &isDir)
            if parentExists {
                guard isDir.boolValue else {
                    throw ProfileIsolationError.invalidSocketPath(
                        path: rawOverride,
                        reason: "通信通道的父路径不是目录：\(parentDir.path)"
                    )
                }
                try verifyPrivateDirectory0700(parentDir.path, socketPath: rawOverride)
                return SocketAllocation(socketPath: rawOverride, createdTempDirs: [], createdRunContainerDir: nil)
            } else {
                try createPrivateDirectory0700(at: parentDir, fileManager: fm)
                return SocketAllocation(socketPath: rawOverride, createdTempDirs: [parentDir], createdRunContainerDir: nil)
            }
        }

        let shortToken = String(runID.filter(\.isHexDigit).prefix(10))
        let runToken = shortToken.isEmpty ? String(UUID().uuidString.prefix(8)).lowercased() : shortToken

        // Prefer `<profileDir>/run/<runToken>/ingest.sock` when within Darwin's 104-byte sun_path limit.
        let runContainer = profileDirectory.appendingPathComponent("run", isDirectory: true)
        let inProfileRunDir = runContainer.appendingPathComponent(runToken, isDirectory: true)
        let inProfileSocket = inProfileRunDir.appendingPathComponent("ingest.sock").path

        if inProfileSocket.utf8.count < maxDarwinSocketPathBytes {
            let runContainerExisted = fm.fileExists(atPath: runContainer.path)
            if !runContainerExisted {
                try createPrivateDirectory0700(at: runContainer, fileManager: fm)
            }
            try createPrivateDirectory0700(at: inProfileRunDir, fileManager: fm)
            return SocketAllocation(
                socketPath: inProfileSocket,
                createdTempDirs: [inProfileRunDir],
                createdRunContainerDir: runContainerExisted ? nil : runContainer
            )
        }

        // Fallback to a short private `0700` directory under `/tmp` (always well below 104 bytes).
        let fallbackDir = fallbackParentDirectory
            .standardizedFileURL
            .appendingPathComponent("ad-\(runToken)", isDirectory: true)
        let fallbackSocket = fallbackDir.appendingPathComponent("ingest.sock").path
        try validateSocketPathSyntax(fallbackSocket)
        try createPrivateDirectory0700(at: fallbackDir, fileManager: fm)
        return SocketAllocation(
            socketPath: fallbackSocket,
            createdTempDirs: [fallbackDir],
            createdRunContainerDir: nil
        )
    }

    private static func validateSocketPathSyntax(_ path: String) throws {
        guard path.hasPrefix("/") else {
            throw ProfileIsolationError.invalidSocketPath(path: path, reason: "通信通道必须使用绝对路径")
        }
        guard !path.contains("\0") else {
            throw ProfileIsolationError.invalidSocketPath(path: path, reason: "通信通道路径包含非法空字符")
        }
        guard path.utf8.count < maxDarwinSocketPathBytes else {
            throw ProfileIsolationError.invalidSocketPath(
                path: path,
                reason: "路径长度 \(path.utf8.count) 字节超出 macOS Unix Socket 上限（< \(maxDarwinSocketPathBytes) 字节）"
            )
        }
    }

    private static func createPrivateDirectory0700(at url: URL, fileManager fm: FileManager) throws {
        do {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            // Enforce exact 0700 regardless of process umask (required by transport/endpoint.js).
            if Darwin.chmod(url.path, 0o700) != 0 {
                throw ProfileIsolationError.filesystemError(
                    operation: "设置目录权限 0700",
                    path: url.path,
                    detail: String(cString: strerror(errno))
                )
            }
        } catch let error as ProfileIsolationError {
            throw error
        } catch {
            throw ProfileIsolationError.filesystemError(
                operation: "创建私有目录",
                path: url.path,
                detail: error.localizedDescription
            )
        }
    }

    private static func verifyPrivateDirectory0700(_ dirPath: String, socketPath: String) throws {
        var st = stat()
        guard Darwin.lstat(dirPath, &st) == 0 else {
            throw ProfileIsolationError.invalidSocketPath(
                path: socketPath,
                reason: "无法检查父目录状态：\(String(cString: strerror(errno)))"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw ProfileIsolationError.invalidSocketPath(
                path: socketPath,
                reason: "父路径不是真实目录（拒绝符号链接或普通文件）：\(dirPath)"
            )
        }
        guard st.st_uid == Darwin.getuid() else {
            throw ProfileIsolationError.invalidSocketPath(
                path: socketPath,
                reason: "父目录不属于当前用户：\(dirPath)"
            )
        }
        let perms = st.st_mode & 0o777
        guard perms == 0o700 else {
            throw ProfileIsolationError.invalidSocketPath(
                path: socketPath,
                reason: "父目录权限必须严格为 0700（当前为 \(String(format: "%04o", perms))）：\(dirPath)"
            )
        }
    }

    static func isIdentityActivelyRunning(
        _ identity: ProfileInstanceIdentity,
        using inspector: ProfileProcessInspector
    ) -> Bool {
        guard inspector.isProcessAlive(identity.pid) else {
            return false
        }
        if let liveStart = inspector.processStartTimestamp(identity.pid),
           abs(liveStart - identity.processStartTimestamp) > 2.0 {
            // PID has been recycled by the OS for a newer unrelated process.
            return false
        }
        if let liveExec = inspector.executablePathForPID(identity.pid) {
            let normalizedLive = URL(fileURLWithPath: liveExec).resolvingSymlinksInPath().standardizedFileURL.path
            let normalizedExpected = URL(fileURLWithPath: identity.executablePath).resolvingSymlinksInPath().standardizedFileURL.path
            if normalizedLive != normalizedExpected {
                return false
            }
        }
        return true
    }

    private static func removePreferencesPlistIfPresent(suiteName: String, fileManager fm: FileManager) {
        guard suiteName.hasPrefix("org.agentdeck.profile.") else { return }
        let plistURL = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName).plist")
        if fm.fileExists(atPath: plistURL.path) {
            try? fm.removeItem(at: plistURL)
        }
    }
}

// MARK: - 5-Tuple Instance Identity Verification (Bundle, Process, Project, Session, Run)

public struct ProfileInstanceClaim: Equatable, Sendable {
    public let bundlePath: String
    public let pid: Int32
    public let projectPath: String
    public let sessionID: String
    public let runID: String

    public init(
        bundlePath: String,
        pid: Int32,
        projectPath: String,
        sessionID: String,
        runID: String
    ) {
        self.bundlePath = bundlePath
        self.pid = pid
        self.projectPath = projectPath
        self.sessionID = sessionID
        self.runID = runID
    }
}

public enum ProfileIdentityMismatch: Equatable, Sendable {
    case bundleMismatch(expected: String, actual: String)
    case processMismatch(expectedPID: Int32, actualPID: Int32, liveExecutablePath: String?)
    case processNotAlive(pid: Int32)
    case projectMismatch(expected: String, actual: String?)
    case sessionMismatch(expectedSessionID: String, observedSessionIDs: [String])
    case runIDMismatch(expected: String, actual: String)
}

public enum ProfileIdentityVerificationResult: Equatable, Sendable {
    case verified
    case rejected(mismatches: [ProfileIdentityMismatch])

    public var isVerified: Bool {
        if case .verified = self { return true }
        return false
    }
}

public enum ProfileIdentityVerifier {
    private static func normalizedPath(_ raw: String) -> String {
        URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public static func verify(
        identity: ProfileInstanceIdentity,
        claim: ProfileInstanceClaim,
        observedSessions: [DeckSession],
        processInspector: ProfileProcessInspector = .live
    ) -> ProfileIdentityVerificationResult {
        var mismatches: [ProfileIdentityMismatch] = []

        // 1. Bundle source
        let expectedBundle = normalizedPath(claim.bundlePath)
        let actualBundle = normalizedPath(identity.bundlePath)
        if expectedBundle != actualBundle {
            mismatches.append(.bundleMismatch(expected: expectedBundle, actual: actualBundle))
        }

        // 2. Process (PID + liveness + executable match)
        let liveExec = processInspector.executablePathForPID(identity.pid)
        if claim.pid != identity.pid {
            mismatches.append(.processMismatch(
                expectedPID: claim.pid,
                actualPID: identity.pid,
                liveExecutablePath: liveExec
            ))
        } else if !processInspector.isProcessAlive(identity.pid) {
            mismatches.append(.processNotAlive(pid: identity.pid))
        } else if let liveExec {
            let normalizedLive = normalizedPath(liveExec)
            let normalizedExpectedExec = normalizedPath(identity.executablePath)
            if normalizedLive != normalizedExpectedExec {
                mismatches.append(.processMismatch(
                    expectedPID: claim.pid,
                    actualPID: identity.pid,
                    liveExecutablePath: normalizedLive
                ))
            }
        }

        // 3. Project
        let expectedProject = normalizedPath(claim.projectPath)
        let actualProject = identity.projectPath.map(normalizedPath)
        if let actualProject, actualProject != expectedProject {
            mismatches.append(.projectMismatch(expected: expectedProject, actual: actualProject))
        }

        // 4. Session (must exist in observedSessions AND belong to the claimed project if session carries a project)
        if let matchedSession = observedSessions.first(where: { $0.sessionId == claim.sessionID }) {
            if let sessionProject = matchedSession.project.path.nonEmptyTrimmed {
                let normalizedSessionProject = normalizedPath(sessionProject)
                if normalizedSessionProject != expectedProject {
                    mismatches.append(.projectMismatch(expected: expectedProject, actual: normalizedSessionProject))
                }
            }
        } else {
            mismatches.append(.sessionMismatch(
                expectedSessionID: claim.sessionID,
                observedSessionIDs: observedSessions.map(\.sessionId)
            ))
        }

        // 5. Run ID
        if claim.runID.isEmpty || claim.runID != identity.runID {
            mismatches.append(.runIDMismatch(expected: claim.runID, actual: identity.runID))
        }

        return mismatches.isEmpty ? .verified : .rejected(mismatches: mismatches)
    }
}

// MARK: - App Launch Context (Default vs Isolated Profile Composition Policy)

/// Unifies runtime policy & dependency factories for default launches and `--profile <dir>` launches
/// so the formal `AgentDeck` app cleanly isolates storage, IPC, defaults, hardware, hotkeys, updater,
/// login items, and scanner home directories without introducing any mock or test-scenario hooks.
public final class AppLaunchContext: @unchecked Sendable {
    public let options: AgentDeckCLI.LaunchOptions
    public let resolvedProjectPath: String?
    public let profileSession: IsolatedProfileSession?
    public let environment: [String: String]

    public var isIsolatedProfile: Bool { profileSession != nil }
    public var globalHotkeysEnabled: Bool { !isIsolatedProfile }
    public var hardwareLightingEnabled: Bool { !isIsolatedProfile }
    public var autoUpdateEnabled: Bool { !isIsolatedProfile }
    public var loginItemMutationEnabled: Bool { !isIsolatedProfile }
    public var tccResetEnabled: Bool { !isIsolatedProfile }

    public var settingsWindowFrameAutosaveName: String {
        isIsolatedProfile ? "" : "AgentDeckSettingsWindow"
    }

    public var userDefaults: UserDefaults {
        profileSession?.userDefaults ?? .standard
    }

    public var homeDirectory: String {
        profileSession?.monitorHomeDirectory.path ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    public var made90PresenceProbe: Made90PresenceProbe {
        isIsolatedProfile ? .constant(false) : .live
    }

    private init(
        options: AgentDeckCLI.LaunchOptions,
        resolvedProjectPath: String?,
        profileSession: IsolatedProfileSession?,
        environment: [String: String]
    ) {
        self.options = options
        self.resolvedProjectPath = resolvedProjectPath
        self.profileSession = profileSession
        self.environment = environment
    }

    public static func prepare(
        options: AgentDeckCLI.LaunchOptions,
        bundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier,
        runID: String = UUID().uuidString.lowercased(),
        processInspector: ProfileProcessInspector = .live
    ) throws -> AppLaunchContext {
        let resolvedProject = options.resolvedProjectPath(environment: environment)
        let profileSession: IsolatedProfileSession?
        if let profileDir = options.profileDirectory {
            profileSession = try IsolatedProfileSession.prepare(
                profileDirectory: profileDir,
                projectPath: resolvedProject,
                bundleURL: bundleURL,
                executableURL: executableURL,
                environment: environment,
                currentPID: currentPID,
                runID: runID,
                processInspector: processInspector
            )
        } else {
            profileSession = nil
        }
        return AppLaunchContext(
            options: options,
            resolvedProjectPath: resolvedProject,
            profileSession: profileSession,
            environment: environment
        )
    }

    public func makePreferenceStore(writeMode: PreferenceStore.WriteMode = .asynchronous) -> PreferenceStore {
        if let profileSession {
            return profileSession.makePreferenceStore(writeMode: writeMode)
        }
        if writeMode == .asynchronous {
            return PreferenceStore.standard()
        }
        let standard = PreferenceStore.standard()
        return PreferenceStore(url: standard.url, writeMode: writeMode)
    }

    public func makeMonitorRuntime(
        sourceDirectory: URL = AgentMonitorRuntimeSync.defaultBundledRuntimeDirectory(),
        probeLoginShellPath: Bool = true
    ) -> AgentMonitorRuntime {
        if let profileSession {
            return profileSession.makeMonitorRuntime(
                sourceDirectory: sourceDirectory,
                probeLoginShellPath: probeLoginShellPath
            )
        }
        return AgentMonitorRuntime(
            configuration: .init(
                runtimeSync: AgentMonitorRuntimeSync(sourceDirectory: sourceDirectory),
                probeLoginShellPath: probeLoginShellPath
            )
        )
    }

    public func makeMonitorOptions(
        watchedHarnesses: [DeckHarness]? = nil,
        scanIntervalMilliseconds: Int = 5000,
        enableT3AcpScan: Bool = true
    ) -> AgentMonitorRuntime.MonitorOptions {
        guard let profileSession else {
            return AgentMonitorRuntime.MonitorOptions(
                watchedHarnesses: watchedHarnesses,
                scanIntervalMilliseconds: scanIntervalMilliseconds,
                enableT3AcpScan: enableT3AcpScan
            )
        }
        var opts = profileSession.makeMonitorOptions(
            watchedHarnesses: watchedHarnesses,
            scanIntervalMilliseconds: scanIntervalMilliseconds,
            enableT3AcpScan: enableT3AcpScan
        )
        opts.onChildProcessChanged = { [weak profileSession] pid, executablePath in
            profileSession?.recordMonitorChildPID(pid, executablePath: executablePath)
        }
        return opts
    }

    public func makeT3HostAdapter(environment envOverride: [String: String]? = nil) -> T3HostAdapter {
        T3HostAdapter.live(
            homeDirectory: homeDirectory,
            environment: envOverride ?? environment
        )
    }

    public func makeHostResolver(
        t3Host: T3HostAdapter,
        environment envOverride: [String: String]? = nil
    ) -> HostResolver {
        HostResolver.live(
            t3Host: t3Host,
            environment: envOverride ?? environment,
            homeDirectory: homeDirectory
        )
    }

    @MainActor
    public func makeHotkeyBackend() -> any HotkeyPlatformBackend {
        globalHotkeysEnabled ? MacHotkeyPlatformBackend() : NoopHotkeyPlatformBackend()
    }

    @MainActor
    public func makeUpdater(
        bundle: Bundle = .main,
        onTerminateForInstall: @escaping @MainActor () -> Void = {}
    ) -> AppUpdater {
        if autoUpdateEnabled {
            return AppUpdater.live(bundle: bundle, onTerminateForInstall: onTerminateForInstall)
        }
        return AppUpdater.disabled(bundle: bundle, defaults: userDefaults)
    }

    @MainActor
    package func makePermissionsMonitor() -> DeckPermissionsMonitor {
        DeckPermissionsMonitor(allowTCCReset: tccResetEnabled)
    }

    @discardableResult
    public func cleanup() -> ProfileCleanupReport? {
        profileSession?.cleanup()
    }
}
