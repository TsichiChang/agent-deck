@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import AppKit
import CryptoKit
import Foundation
import SnapshotTesting
import SwiftUI
#if canImport(XCTest)
import XCTest
#endif

// MARK: - Determinism Contract & Environment Metadata

/// Fixed rendering environment contract checked before pixel comparison so visual baselines
/// never silently pass or silently overwrite across mismatched OS/architecture/scale hosts.
package struct VisualEnvironmentContract: Codable, Equatable, Sendable {
    package static let defaultReferenceTimestamp = "2026-12-21T07:00:00.000Z"
    package static let defaultBackingScale: CGFloat = 2.0
    package static let defaultColorSpace = "sRGB"
    package static let defaultLocaleIdentifier = "zh_CN"
    package static let defaultTimeZoneIdentifier = "UTC"

    package let osName: String
    package let osMajorVersion: Int
    package let architecture: String
    package let backingScale: Double
    package let colorSpace: String
    package let localeIdentifier: String
    package let timeZoneIdentifier: String
    package let referenceTimestamp: String
    package let animationsDisabled: Bool

    package init(
        osName: String = "macOS",
        osMajorVersion: Int,
        architecture: String,
        backingScale: Double = Double(Self.defaultBackingScale),
        colorSpace: String = Self.defaultColorSpace,
        localeIdentifier: String = Self.defaultLocaleIdentifier,
        timeZoneIdentifier: String = Self.defaultTimeZoneIdentifier,
        referenceTimestamp: String = Self.defaultReferenceTimestamp,
        animationsDisabled: Bool = true
    ) {
        self.osName = osName
        self.osMajorVersion = osMajorVersion
        self.architecture = architecture
        self.backingScale = backingScale
        self.colorSpace = colorSpace
        self.localeIdentifier = localeIdentifier
        self.timeZoneIdentifier = timeZoneIdentifier
        self.referenceTimestamp = referenceTimestamp
        self.animationsDisabled = animationsDisabled
    }

    package static func currentHost(
        backingScale: Double = Double(Self.defaultBackingScale),
        referenceTimestamp: String = Self.defaultReferenceTimestamp
    ) -> VisualEnvironmentContract {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        return VisualEnvironmentContract(
            osName: "macOS",
            osMajorVersion: osVersion.majorVersion,
            architecture: arch,
            backingScale: backingScale,
            colorSpace: Self.defaultColorSpace,
            localeIdentifier: Self.defaultLocaleIdentifier,
            timeZoneIdentifier: Self.defaultTimeZoneIdentifier,
            referenceTimestamp: referenceTimestamp,
            animationsDisabled: true
        )
    }

    package var osProfileKey: String {
        String(osMajorVersion)
    }

    package func mismatchReasons(against expected: VisualEnvironmentContract) -> [String] {
        var mismatches: [String] = []
        if osName != expected.osName {
            mismatches.append("osName(expected=\(expected.osName), actual=\(osName))")
        }
        if osMajorVersion != expected.osMajorVersion {
            mismatches.append("osMajorVersion(expected=\(expected.osMajorVersion), actual=\(osMajorVersion))")
        }
        if architecture != expected.architecture {
            mismatches.append("architecture(expected=\(expected.architecture), actual=\(architecture))")
        }
        if abs(backingScale - expected.backingScale) > 0.001 {
            mismatches.append("backingScale(expected=\(expected.backingScale), actual=\(backingScale))")
        }
        if colorSpace != expected.colorSpace {
            mismatches.append("colorSpace(expected=\(expected.colorSpace), actual=\(colorSpace))")
        }
        if localeIdentifier != expected.localeIdentifier {
            mismatches.append("localeIdentifier(expected=\(expected.localeIdentifier), actual=\(localeIdentifier))")
        }
        if timeZoneIdentifier != expected.timeZoneIdentifier {
            mismatches.append("timeZoneIdentifier(expected=\(expected.timeZoneIdentifier), actual=\(timeZoneIdentifier))")
        }
        if referenceTimestamp != expected.referenceTimestamp {
            mismatches.append("referenceTimestamp(expected=\(expected.referenceTimestamp), actual=\(referenceTimestamp))")
        }
        if animationsDisabled != expected.animationsDisabled {
            mismatches.append("animationsDisabled(expected=\(expected.animationsDisabled), actual=\(animationsDisabled))")
        }
        return mismatches
    }
}

package struct VisualBaselineSpec: Sendable, Equatable {
    package let id: String
    package let surface: String
    package let variant: String
    package let logicalWidth: Int
    package let logicalHeight: Int
    package let appearanceName: String
    package let description: String

    package init(
        id: String,
        surface: String,
        variant: String,
        logicalWidth: Int,
        logicalHeight: Int,
        appearance: NSAppearance.Name,
        description: String = ""
    ) {
        self.id = id
        self.surface = surface
        self.variant = variant
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.appearanceName = appearance == .darkAqua ? "dark" : "light"
        self.description = description
    }

    package var fileName: String { "\(surface).\(variant).png" }
}

package struct VisualBaselineManifestEntry: Codable, Equatable, Sendable {
    package let id: String
    package let surface: String
    package let variant: String
    package let file: String
    package let logicalWidth: Int
    package let logicalHeight: Int
    package let pixelWidth: Int
    package let pixelHeight: Int
    package let backingScale: Double
    package let appearance: String
    package let sha256: String
    package let description: String
}

package struct VisualBaselineEnvironmentProfile: Codable, Equatable, Sendable {
    package let environment: VisualEnvironmentContract
    package let directory: String?
    package let approvedBy: String
    package let approvedAt: String
    package let note: String?
    package let baselines: [VisualBaselineManifestEntry]

    package init(
        environment: VisualEnvironmentContract,
        directory: String? = ".",
        approvedBy: String,
        approvedAt: String,
        note: String? = nil,
        baselines: [VisualBaselineManifestEntry]
    ) {
        self.environment = environment
        self.directory = directory
        self.approvedBy = approvedBy
        self.approvedAt = approvedAt
        self.note = note
        self.baselines = baselines
    }
}

package struct VisualBaselineManifest: Codable, Equatable, Sendable {
    package let schemaVersion: Int
    package let environment: VisualEnvironmentContract
    package let approvedBy: String
    package let approvedAt: String
    package let note: String?
    package let baselines: [VisualBaselineManifestEntry]
    package let environments: [String: VisualBaselineEnvironmentProfile]?

    package init(
        schemaVersion: Int,
        environment: VisualEnvironmentContract,
        approvedBy: String,
        approvedAt: String,
        note: String?,
        baselines: [VisualBaselineManifestEntry],
        environments: [String: VisualBaselineEnvironmentProfile]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.environment = environment
        self.approvedBy = approvedBy
        self.approvedAt = approvedAt
        self.note = note
        self.baselines = baselines
        self.environments = environments
    }
}

package struct VisualCandidateEntry: Codable, Equatable, Sendable {
    package let id: String
    package let surface: String
    package let variant: String
    package let status: String // "new" | "changed" | "unchanged"
    package let candidateFile: String
    package let baselineFile: String
    package let diffFile: String?
    package let logicalWidth: Int
    package let logicalHeight: Int
    package let pixelWidth: Int
    package let pixelHeight: Int
    package let backingScale: Double
    package let appearance: String
    package let candidateSha256: String
    package let baselineSha256: String?
    package let changedPixels: Int
    package let totalPixels: Int
    package let description: String
}

package struct VisualCandidatesManifest: Codable, Equatable, Sendable {
    package let schemaVersion: Int
    package let generatedAt: String
    package let environment: VisualEnvironmentContract
    package let promoteCommand: String
    package let candidates: [VisualCandidateEntry]
}

// MARK: - Frozen Clock & Isolated UI Fixtures

@MainActor
package enum VisualBaselineTestClock {
    package static func withFrozenClock<T>(
        now: Date,
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
        body: () throws -> T
    ) rethrows -> T {
        let prevNow = DeckTimeFormatter.referenceDateOverride
        let prevTZ = DeckTimeFormatter.timeZoneOverride
        DeckTimeFormatter.referenceDateOverride = now
        DeckTimeFormatter.timeZoneOverride = timeZone
        defer {
            DeckTimeFormatter.referenceDateOverride = prevNow
            DeckTimeFormatter.timeZoneOverride = prevTZ
        }
        return try body()
    }
}

package enum VisualAppearanceChoice: String, Sendable {
    case light
    case dark

    package var nsAppearanceName: NSAppearance.Name {
        switch self {
        case .light: return .aqua
        case .dark: return .darkAqua
        }
    }
}

package struct VisualStubUpdateTransport: AppUpdateTransport {
    package init() {}
    package func fetch(url: URL, accept: String?, ifNoneMatch: String?) async throws -> AppUpdateHTTPResponse {
        AppUpdateHTTPResponse(statusCode: 304, data: Data(), etag: ifNoneMatch)
    }
    package func download(
        url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> Int {
        0
    }
}

package struct VisualStubUpdateInstaller: AppUpdateInstaller {
    package init() {}
    package func stagingDirectory() throws -> URL {
        FileManager.default.temporaryDirectory
    }
    package func extractAndValidate(
        archiveURL: URL,
        stagingRootURL: URL,
        expectedVersion: AppVersion,
        expectedBundleID: String
    ) async throws -> StagedAppUpdate {
        StagedAppUpdate(
            stagingRootURL: stagingRootURL,
            appBundleURL: archiveURL,
            version: expectedVersion,
            buildNumber: "100"
        )
    }
    package func scheduleReplacementAndRelaunch(
        stagedAppURL: URL,
        targetAppURL: URL,
        stagingRootURL: URL,
        currentPID: Int32
    ) throws {}
}

@MainActor
package enum VisualBaselineFixtures {
    /// Creates a brand-new isolated `UserDefaults` suite locked to the requested Light/Dark
    /// appearance so tests never inherit or mutate `UserDefaults.standard`.
    package static func makeIsolatedDefaults(appearance: VisualAppearanceChoice) -> UserDefaults {
        let suiteName = "agentdeck.visual-baseline.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(appearance.rawValue, forKey: DeckAppearance.storageKey)
        return defaults
    }

    package static func makeDeterministicUpdater(
        defaults: UserDefaults,
        fixedDate: Date
    ) -> AppUpdater {
        AppUpdater(
            currentVersion: AppVersion(major: 0, minor: 2, patch: 0),
            currentBuildNumber: "100",
            bundleURL: URL(fileURLWithPath: "/Applications/AgentDeck.app"),
            architecture: .arm64,
            transport: VisualStubUpdateTransport(),
            installer: VisualStubUpdateInstaller(),
            defaults: defaults,
            isDisabled: true,
            now: { fixedDate }
        )
    }
}

// MARK: - Deterministic Image Decoding, Pixel Comparison & Diff Rendering

package struct VisualImageDimensions: Equatable, Sendable {
    package let pixelWidth: Int
    package let pixelHeight: Int
}

package struct VisualImageComparison: Equatable, Sendable {
    package let baselineDimensions: VisualImageDimensions
    package let actualDimensions: VisualImageDimensions
    package let changedPixels: Int
    package let totalPixels: Int
    package let diffPNG: Data?

    package var isMatch: Bool {
        changedPixels == 0 && baselineDimensions == actualDimensions
    }

    package var changedRatio: Double {
        guard totalPixels > 0 else { return 0 }
        return Double(changedPixels) / Double(totalPixels)
    }
}

package enum VisualImageCodecError: Error, LocalizedError {
    case invalidImageData(String)
    case encodingFailed(String)

    package var errorDescription: String? {
        switch self {
        case .invalidImageData(let detail): return "Invalid PNG image data: \(detail)"
        case .encodingFailed(let detail): return "Failed to encode PNG image: \(detail)"
        }
    }
}

package enum VisualImageCodec {
    private struct DecodedRGBA {
        let width: Int
        let height: Int
        let bytes: [UInt8]
    }

    package static func dimensions(of pngData: Data) -> VisualImageDimensions? {
        guard let image = NSImage(data: pngData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        return VisualImageDimensions(pixelWidth: cgImage.width, pixelHeight: cgImage.height)
    }

    package static func compare(
        baselinePNG: Data,
        actualPNG: Data,
        perChannelTolerance: UInt8 = 0
    ) throws -> VisualImageComparison {
        let base = try decodeRGBA(baselinePNG, label: "baseline")
        let actual = try decodeRGBA(actualPNG, label: "actual")

        let baseDim = VisualImageDimensions(pixelWidth: base.width, pixelHeight: base.height)
        let actualDim = VisualImageDimensions(pixelWidth: actual.width, pixelHeight: actual.height)

        let outWidth = max(base.width, actual.width)
        let outHeight = max(base.height, actual.height)
        let totalPixels = outWidth * outHeight

        var changedPixels = 0
        var diffBytes = [UInt8](repeating: 0, count: outWidth * outHeight * 4)

        for y in 0..<outHeight {
            for x in 0..<outWidth {
                let outIdx = (y * outWidth + x) * 4
                let inBase = x < base.width && y < base.height
                let inActual = x < actual.width && y < actual.height

                if inBase && inActual {
                    let bIdx = (y * base.width + x) * 4
                    let aIdx = (y * actual.width + x) * 4
                    let dr = abs(Int(base.bytes[bIdx]) - Int(actual.bytes[aIdx]))
                    let dg = abs(Int(base.bytes[bIdx + 1]) - Int(actual.bytes[aIdx + 1]))
                    let db = abs(Int(base.bytes[bIdx + 2]) - Int(actual.bytes[aIdx + 2]))
                    let da = abs(Int(base.bytes[bIdx + 3]) - Int(actual.bytes[aIdx + 3]))
                    let tol = Int(perChannelTolerance)
                    if dr > tol || dg > tol || db > tol || da > tol {
                        changedPixels += 1
                        // Vivid magenta highlight (#FF0055) for changed pixels
                        diffBytes[outIdx] = 255
                        diffBytes[outIdx + 1] = 0
                        diffBytes[outIdx + 2] = 85
                        diffBytes[outIdx + 3] = 255
                    } else {
                        // Dimmed grayscale context of unchanged baseline pixel
                        let rWeight: Int = Int(base.bytes[bIdx]) * 77
                        let gWeight: Int = Int(base.bytes[bIdx + 1]) * 150
                        let bWeight: Int = Int(base.bytes[bIdx + 2]) * 29
                        let lum = UInt8((rWeight + gWeight + bWeight) >> 8)
                        let dimmed = UInt8(min(255, (Int(lum) / 2) + 28))
                        diffBytes[outIdx] = dimmed
                        diffBytes[outIdx + 1] = dimmed
                        diffBytes[outIdx + 2] = dimmed
                        diffBytes[outIdx + 3] = 255
                    }
                } else {
                    changedPixels += 1
                    // Dimension overflow highlighted in vivid red-orange (#FF3B00)
                    diffBytes[outIdx] = 255
                    diffBytes[outIdx + 1] = 59
                    diffBytes[outIdx + 2] = 0
                    diffBytes[outIdx + 3] = 255
                }
            }
        }

        let diffPNG: Data? = changedPixels > 0
            ? try encodeRGBA(bytes: diffBytes, width: outWidth, height: outHeight)
            : nil

        return VisualImageComparison(
            baselineDimensions: baseDim,
            actualDimensions: actualDim,
            changedPixels: changedPixels,
            totalPixels: totalPixels,
            diffPNG: diffPNG
        )
    }

    private static func decodeRGBA(_ pngData: Data, label: String) throws -> DecodedRGBA {
        guard let image = NSImage(data: pngData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              cgImage.width > 0, cgImage.height > 0 else {
            throw VisualImageCodecError.invalidImageData("Unable to decode \(label) PNG")
        }
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &bytes,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw VisualImageCodecError.invalidImageData("Unable to allocate sRGB context for \(label)")
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return DecodedRGBA(width: width, height: height, bytes: bytes)
    }

    private static func encodeRGBA(bytes: [UInt8], width: Int, height: Int) throws -> Data {
        var mutableBytes = bytes
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &mutableBytes,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: srgb,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let cgImage = ctx.makeImage() else {
            throw VisualImageCodecError.encodingFailed("Unable to build CGImage for diff")
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw VisualImageCodecError.encodingFailed("Unable to encode diff PNG")
        }
        return data
    }
}

// MARK: - Visual Baseline Verifier (Point-Free SnapshotTesting Integration)

package enum VisualVerificationMode: String, Sendable {
    case verify
    case recordCandidates

    package static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> VisualVerificationMode {
        if let raw = env["AGENTDECK_SNAPSHOT_RECORD_CANDIDATES"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["1", "true", "yes"].contains(raw) {
            return .recordCandidates
        }
        return .verify
    }
}

package struct VisualMismatchReport: Equatable, Sendable {
    package let specID: String
    package let message: String
    package let changedPixels: Int
    package let totalPixels: Int
    package let baselineArtifactPath: String
    package let actualArtifactPath: String
    package let diffArtifactPath: String
    package let metadataPath: String
    package let reproduceCommand: String
}

package struct VisualEnvironmentMismatchReport: Equatable, Sendable {
    package let specID: String
    package let reason: String
    package let expected: VisualEnvironmentContract
    package let actual: VisualEnvironmentContract
    package let actualArtifactPath: String
    package let reproduceCommand: String
}

package struct VisualCandidateRecordedReport: Equatable, Sendable {
    package let specID: String
    package let status: String
    package let candidatePath: String
    package let diffPath: String?
    package let changedPixels: Int
    package let totalPixels: Int
}

package enum VisualVerificationOutcome: Equatable, Sendable {
    case matched(specID: String, totalPixels: Int)
    case mismatch(VisualMismatchReport)
    case missingBaseline(specID: String, expectedPath: String, actualArtifactPath: String, reproduceCommand: String)
    case environmentMismatch(VisualEnvironmentMismatchReport)
    case candidateRecorded(VisualCandidateRecordedReport)
}

package final class VisualBaselineVerifier {
    package static let defaultBaselinesRelativePath = "Tests/AgentDeckComponentTests/VisualBaselines"
    package static let defaultDiffsRelativePath = ".build/test-results/visual-diffs"
    package static let defaultCandidatesRelativePath = ".build/test-results/visual-candidates"

    package let baselinesDirectory: URL
    package let diffsDirectory: URL
    package let candidatesDirectory: URL
    package let repoRoot: URL?
    package let hostEnvironment: VisualEnvironmentContract
    package let mode: VisualVerificationMode

    package init(
        baselinesDirectory: URL,
        diffsDirectory: URL,
        candidatesDirectory: URL,
        repoRoot: URL? = nil,
        hostEnvironment: VisualEnvironmentContract = .currentHost(),
        mode: VisualVerificationMode = .fromEnvironment()
    ) {
        self.baselinesDirectory = baselinesDirectory
        self.diffsDirectory = diffsDirectory
        self.candidatesDirectory = candidatesDirectory
        self.repoRoot = repoRoot
        self.hostEnvironment = hostEnvironment
        self.mode = mode
    }

    package static func forRepository(
        callerFilePath: StaticString = #filePath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> VisualBaselineVerifier {
        let root = resolveRepositoryRoot(from: "\(callerFilePath)")
        let baselinesDir = root.appendingPathComponent(defaultBaselinesRelativePath, isDirectory: true)
        let diffsDir: URL
        if let customDiff = environment["AGENTDECK_VISUAL_DIFF_DIR"], !customDiff.isEmpty {
            diffsDir = URL(fileURLWithPath: customDiff, isDirectory: true)
        } else {
            diffsDir = root.appendingPathComponent(defaultDiffsRelativePath, isDirectory: true)
        }
        let candidatesDir: URL
        if let customCand = environment["AGENTDECK_VISUAL_CANDIDATES_DIR"], !customCand.isEmpty {
            candidatesDir = URL(fileURLWithPath: customCand, isDirectory: true)
        } else {
            candidatesDir = root.appendingPathComponent(defaultCandidatesRelativePath, isDirectory: true)
        }
        return VisualBaselineVerifier(
            baselinesDirectory: baselinesDir,
            diffsDirectory: diffsDir,
            candidatesDirectory: candidatesDir,
            repoRoot: root,
            hostEnvironment: .currentHost(),
            mode: .fromEnvironment(environment)
        )
    }

    package static func resolveRepositoryRoot(from filePath: String) -> URL {
        var dir = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        let fm = FileManager.default
        for _ in 0..<10 {
            if fm.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) {
                return dir
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
    }

    /// Test helper to seed a temporary baseline directory (used by controlled fault/contract tests).
    package static func seedBaselineFixture(
        spec: VisualBaselineSpec,
        pngData: Data,
        environment: VisualEnvironmentContract,
        baselinesDirectory: URL,
        approvedBy: String = "test-fixture",
        osSubdirectory: String? = nil
    ) throws {
        let fm = FileManager.default
        let targetDir: URL
        let normalizedDirectory: String
        if let osSubdirectory, !osSubdirectory.isEmpty, osSubdirectory != "." {
            targetDir = baselinesDirectory.appendingPathComponent(osSubdirectory, isDirectory: true)
            normalizedDirectory = osSubdirectory
        } else {
            targetDir = baselinesDirectory
            normalizedDirectory = "."
        }
        try fm.createDirectory(at: baselinesDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let baselineURL = targetDir.appendingPathComponent(spec.fileName)
        try pngData.write(to: baselineURL, options: .atomic)
        let dims = VisualImageCodec.dimensions(of: pngData)
        let entry = VisualBaselineManifestEntry(
            id: spec.id,
            surface: spec.surface,
            variant: spec.variant,
            file: spec.fileName,
            logicalWidth: spec.logicalWidth,
            logicalHeight: spec.logicalHeight,
            pixelWidth: dims?.pixelWidth ?? 0,
            pixelHeight: dims?.pixelHeight ?? 0,
            backingScale: environment.backingScale,
            appearance: spec.appearanceName,
            sha256: sha256Hex(pngData),
            description: spec.description
        )
        let manifestURL = baselinesDirectory.appendingPathComponent("manifest.json")
        var existingManifest: VisualBaselineManifest?
        if let existingData = try? Data(contentsOf: manifestURL) {
            existingManifest = try? JSONDecoder().decode(VisualBaselineManifest.self, from: existingData)
        }

        let osKey = environment.osProfileKey
        var profiles: [String: VisualBaselineEnvironmentProfile] = [:]
        if let existingProfiles = existingManifest?.environments, !existingProfiles.isEmpty {
            profiles = existingProfiles
        } else if let existingManifest {
            profiles[existingManifest.environment.osProfileKey] = VisualBaselineEnvironmentProfile(
                environment: existingManifest.environment,
                directory: ".",
                approvedBy: existingManifest.approvedBy,
                approvedAt: existingManifest.approvedAt,
                note: existingManifest.note,
                baselines: existingManifest.baselines
            )
        }

        var profileEntries = (profiles[osKey]?.baselines ?? []).filter { $0.id != spec.id }
        profileEntries.append(entry)
        profileEntries.sort { $0.id < $1.id }

        let updatedProfile = VisualBaselineEnvironmentProfile(
            environment: environment,
            directory: normalizedDirectory,
            approvedBy: approvedBy,
            approvedAt: environment.referenceTimestamp,
            note: "Seeded fixture",
            baselines: profileEntries
        )
        profiles[osKey] = updatedProfile

        let rootProfile = profiles.values.first(where: { ($0.directory ?? ".") == "." }) ?? updatedProfile
        let manifest = VisualBaselineManifest(
            schemaVersion: 1,
            environment: rootProfile.environment,
            approvedBy: rootProfile.approvedBy,
            approvedAt: rootProfile.approvedAt,
            note: rootProfile.note,
            baselines: rootProfile.baselines,
            environments: profiles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(manifest)
        try encoded.write(to: manifestURL, options: .atomic)
    }

    private static let candidateGenerationHint =
        "Generate candidates on this OS with './test.sh --layer L3 --generate-visual-candidates' and promote after human review via 'node scripts/testing/promote-visual-baselines.mjs --approved-by <human-reviewer>'."

    private func resolveProfileDirectory(_ directory: String?) -> URL {
        guard let directory, !directory.isEmpty, directory != "." else {
            return baselinesDirectory
        }
        return baselinesDirectory.appendingPathComponent(directory, isDirectory: true)
    }

    package func verify(
        spec: VisualBaselineSpec,
        actualPNG: Data,
        reproduceCommand: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> VisualVerificationOutcome {
        if mode == .recordCandidates {
            return recordCandidate(spec: spec, actualPNG: actualPNG, reproduceCommand: reproduceCommand)
        }

        let fm = FileManager.default
        let manifestURL = baselinesDirectory.appendingPathComponent("manifest.json")
        var resolvedBaselinesDir = baselinesDirectory

        // 1. Validate OS-keyed (or legacy) baseline environment contract FIRST (never silently pass or overwrite!)
        if let manifestData = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(VisualBaselineManifest.self, from: manifestData) {
            if let profiles = manifest.environments, !profiles.isEmpty {
                if let matchedProfile = profiles[hostEnvironment.osProfileKey] {
                    let mismatches = hostEnvironment.mismatchReasons(against: matchedProfile.environment)
                    if !mismatches.isEmpty {
                        let actualPath = writeSingleActualArtifact(spec: spec, actualPNG: actualPNG)
                        let candidateDir = resolveProfileDirectory(matchedProfile.directory)
                        let candidateBaseURL = candidateDir.appendingPathComponent(spec.fileName)
                        let reason = "AGENTDECK_ENV_ERROR: Visual baseline environment mismatch for '\(spec.id)' (OS profile \(hostEnvironment.osProfileKey)): \(mismatches.joined(separator: "; ")). Refusing to pass or overwrite baseline. \(Self.candidateGenerationHint)"
                        recordObserverEvent(
                            snapshotName: spec.id,
                            status: "environment_error",
                            baselinePath: fm.fileExists(atPath: candidateBaseURL.path) ? portablePath(candidateBaseURL) : nil,
                            actualPath: portablePath(URL(fileURLWithPath: actualPath)),
                            diffPath: nil,
                            changedPixels: 0,
                            totalPixels: 0,
                            environmentMismatch: reason,
                            reproduceCommand: reproduceCommand
                        )
                        return .environmentMismatch(
                            VisualEnvironmentMismatchReport(
                                specID: spec.id,
                                reason: reason,
                                expected: matchedProfile.environment,
                                actual: hostEnvironment,
                                actualArtifactPath: actualPath,
                                reproduceCommand: reproduceCommand
                            )
                        )
                    }
                    resolvedBaselinesDir = resolveProfileDirectory(matchedProfile.directory)
                } else {
                    let actualPath = writeSingleActualArtifact(spec: spec, actualPNG: actualPNG)
                    let availableKeys = profiles.keys.sorted().joined(separator: ", ")
                    let fallbackExpected = manifest.environment
                    let extraMismatches = hostEnvironment.mismatchReasons(against: fallbackExpected)
                    let detail = extraMismatches.isEmpty
                        ? "osMajorVersion(expected=[\(availableKeys)], actual=\(hostEnvironment.osMajorVersion))"
                        : extraMismatches.joined(separator: "; ")
                    let reason = "AGENTDECK_ENV_ERROR: No approved visual baseline profile for '\(spec.id)' on \(hostEnvironment.osName) \(hostEnvironment.osMajorVersion) (available OS profiles: [\(availableKeys)]; \(detail)). Refusing to pass or overwrite baseline. \(Self.candidateGenerationHint)"
                    recordObserverEvent(
                        snapshotName: spec.id,
                        status: "environment_error",
                        baselinePath: nil,
                        actualPath: portablePath(URL(fileURLWithPath: actualPath)),
                        diffPath: nil,
                        changedPixels: 0,
                        totalPixels: 0,
                        environmentMismatch: reason,
                        reproduceCommand: reproduceCommand
                    )
                    return .environmentMismatch(
                        VisualEnvironmentMismatchReport(
                            specID: spec.id,
                            reason: reason,
                            expected: fallbackExpected,
                            actual: hostEnvironment,
                            actualArtifactPath: actualPath,
                            reproduceCommand: reproduceCommand
                        )
                    )
                }
            } else {
                let mismatches = hostEnvironment.mismatchReasons(against: manifest.environment)
                if !mismatches.isEmpty {
                    let actualPath = writeSingleActualArtifact(spec: spec, actualPNG: actualPNG)
                    let legacyURL = baselinesDirectory.appendingPathComponent(spec.fileName)
                    let reason = "AGENTDECK_ENV_ERROR: Visual baseline environment mismatch for '\(spec.id)': \(mismatches.joined(separator: "; ")). Refusing to pass or overwrite baseline. \(Self.candidateGenerationHint)"
                    recordObserverEvent(
                        snapshotName: spec.id,
                        status: "environment_error",
                        baselinePath: fm.fileExists(atPath: legacyURL.path) ? portablePath(legacyURL) : nil,
                        actualPath: portablePath(URL(fileURLWithPath: actualPath)),
                        diffPath: nil,
                        changedPixels: 0,
                        totalPixels: 0,
                        environmentMismatch: reason,
                        reproduceCommand: reproduceCommand
                    )
                    return .environmentMismatch(
                        VisualEnvironmentMismatchReport(
                            specID: spec.id,
                            reason: reason,
                            expected: manifest.environment,
                            actual: hostEnvironment,
                            actualArtifactPath: actualPath,
                            reproduceCommand: reproduceCommand
                        )
                    )
                }
            }
        }

        let baselineURL = resolvedBaselinesDir.appendingPathComponent(spec.fileName)

        // 2. Check committed baseline existence BEFORE calling SnapshotTesting (record: .never guarantees no writes)
        guard fm.fileExists(atPath: baselineURL.path),
              let baselinePNG = try? Data(contentsOf: baselineURL) else {
            let actualPath = writeSingleActualArtifact(spec: spec, actualPNG: actualPNG)
            recordObserverEvent(
                snapshotName: spec.id,
                status: "missing_baseline",
                baselinePath: portablePath(baselineURL),
                actualPath: portablePath(URL(fileURLWithPath: actualPath)),
                diffPath: nil,
                changedPixels: 0,
                totalPixels: 0,
                environmentMismatch: nil,
                reproduceCommand: reproduceCommand
            )
            return .missingBaseline(
                specID: spec.id,
                expectedPath: baselineURL.path,
                actualArtifactPath: actualPath,
                reproduceCommand: reproduceCommand
            )
        }

        // 3. Verify through Point-Free SnapshotTesting with record: .never and our exact pixel diffing strategy.
        var capturedComparison: VisualImageComparison?
        let diffing: Diffing<Data> = .diff(
            toData: { $0 },
            fromData: { $0 },
            diffV2: { oldData, newData -> (String, [DiffAttachment])? in
                do {
                    let comparison = try VisualImageCodec.compare(baselinePNG: oldData, actualPNG: newData)
                    capturedComparison = comparison
                    if comparison.isMatch {
                        return nil
                    }
                    let pct = String(format: "%.3f%%", comparison.changedRatio * 100.0)
                    let msg = "Visual mismatch for '\(spec.id)': \(comparison.changedPixels)/\(comparison.totalPixels) pixels differ (\(pct)); baseline=\(comparison.baselineDimensions.pixelWidth)x\(comparison.baselineDimensions.pixelHeight), actual=\(comparison.actualDimensions.pixelWidth)x\(comparison.actualDimensions.pixelHeight)."
                    var attachments: [DiffAttachment] = [
                        .data(oldData, name: "baseline.png"),
                        .data(newData, name: "actual.png")
                    ]
                    if let diffPNG = comparison.diffPNG {
                        attachments.append(.data(diffPNG, name: "diff.png"))
                    }
                    return (msg, attachments)
                } catch {
                    return ("Visual comparison decode error for '\(spec.id)': \(error.localizedDescription)", [])
                }
            }
        )
        let strategy = Snapshotting<Data, Data>(pathExtension: "png", diffing: diffing)

        let failureMessage = verifySnapshot(
            of: actualPNG,
            as: strategy,
            named: spec.variant,
            record: .never,
            snapshotDirectory: resolvedBaselinesDir.path,
            file: file,
            testName: spec.surface,
            line: line
        )

        guard let failureMessage else {
            let dims = VisualImageCodec.dimensions(of: actualPNG)
            let total = (dims?.pixelWidth ?? 0) * (dims?.pixelHeight ?? 0)
            return .matched(specID: spec.id, totalPixels: total)
        }

        // 4. Persist baseline.png, actual.png, diff.png, and metadata.json into diffsDirectory/<spec.id>/
        let comparison = capturedComparison ?? (try? VisualImageCodec.compare(baselinePNG: baselinePNG, actualPNG: actualPNG))
        let caseDiffDir = diffsDirectory.appendingPathComponent(spec.id, isDirectory: true)
        try? fm.createDirectory(at: caseDiffDir, withIntermediateDirectories: true)

        let baselineOutURL = caseDiffDir.appendingPathComponent("baseline.png")
        let actualOutURL = caseDiffDir.appendingPathComponent("actual.png")
        let diffOutURL = caseDiffDir.appendingPathComponent("diff.png")
        let metaOutURL = caseDiffDir.appendingPathComponent("metadata.json")

        try? baselinePNG.write(to: baselineOutURL, options: .atomic)
        try? actualPNG.write(to: actualOutURL, options: .atomic)
        if let diffData = comparison?.diffPNG {
            try? diffData.write(to: diffOutURL, options: .atomic)
        }

        let changedPixels = comparison?.changedPixels ?? 0
        let totalPixels = comparison?.totalPixels ?? 0

        let metadata: [String: Any] = [
            "snapshotName": spec.id,
            "surface": spec.surface,
            "variant": spec.variant,
            "changedPixels": changedPixels,
            "totalPixels": totalPixels,
            "baselinePath": portablePath(baselineOutURL),
            "actualPath": portablePath(actualOutURL),
            "diffPath": portablePath(diffOutURL),
            "committedBaselinePath": portablePath(baselineURL),
            "reproduceCommand": reproduceCommand,
            "message": failureMessage
        ]
        if let metaJSON = try? JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys]) {
            try? metaJSON.write(to: metaOutURL, options: .atomic)
        }

        recordObserverEvent(
            snapshotName: spec.id,
            status: "mismatch",
            baselinePath: portablePath(baselineOutURL),
            actualPath: portablePath(actualOutURL),
            diffPath: portablePath(diffOutURL),
            changedPixels: changedPixels,
            totalPixels: totalPixels,
            environmentMismatch: nil,
            reproduceCommand: reproduceCommand
        )

        return .mismatch(
            VisualMismatchReport(
                specID: spec.id,
                message: failureMessage,
                changedPixels: changedPixels,
                totalPixels: totalPixels,
                baselineArtifactPath: baselineOutURL.path,
                actualArtifactPath: actualOutURL.path,
                diffArtifactPath: diffOutURL.path,
                metadataPath: metaOutURL.path,
                reproduceCommand: reproduceCommand
            )
        )
    }

    #if canImport(XCTest)
    @MainActor
    package func assertMatches(
        spec: VisualBaselineSpec,
        actualPNG: Data,
        reproduceCommand: String,
        testCase: XCTestCase,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let outcome = verify(
            spec: spec,
            actualPNG: actualPNG,
            reproduceCommand: reproduceCommand,
            file: file,
            line: line
        )
        switch outcome {
        case .matched, .candidateRecorded:
            return
        case .mismatch(let report):
            attachPNGIfExists(at: report.baselineArtifactPath, name: "\(spec.id)-baseline.png", to: testCase)
            attachPNGIfExists(at: report.actualArtifactPath, name: "\(spec.id)-actual.png", to: testCase)
            attachPNGIfExists(at: report.diffArtifactPath, name: "\(spec.id)-diff.png", to: testCase)
            XCTFail(
                """
                \(report.message)
                Baseline: \(portablePath(URL(fileURLWithPath: report.baselineArtifactPath)))
                Actual:   \(portablePath(URL(fileURLWithPath: report.actualArtifactPath)))
                Diff:     \(portablePath(URL(fileURLWithPath: report.diffArtifactPath)))
                Reproduce: \(report.reproduceCommand)
                To generate review candidates (without overwriting baselines):
                  ./test.sh --layer L3 --generate-visual-candidates
                """,
                file: file,
                line: line
            )
        case .missingBaseline(let specID, let expectedPath, let actualPath, let repro):
            attachPNGIfExists(at: actualPath, name: "\(specID)-actual.png", to: testCase)
            XCTFail(
                """
                Missing committed visual baseline for '\(specID)' at \(portablePath(URL(fileURLWithPath: expectedPath))).
                Normal test runs never auto-create or overwrite baselines.
                Actual rendered image saved to: \(portablePath(URL(fileURLWithPath: actualPath)))
                Reproduce: \(repro)
                To generate review candidates:
                  ./test.sh --layer L3 --generate-visual-candidates
                """,
                file: file,
                line: line
            )
        case .environmentMismatch(let mismatch):
            attachPNGIfExists(at: mismatch.actualArtifactPath, name: "\(mismatch.specID)-actual.png", to: testCase)
            XCTFail(
                """
                \(mismatch.reason)
                Actual rendered image saved to: \(portablePath(URL(fileURLWithPath: mismatch.actualArtifactPath)))
                Reproduce: \(mismatch.reproduceCommand)
                """,
                file: file,
                line: line
            )
        }
    }

    @MainActor
    private func attachPNGIfExists(at path: String, name: String, to testCase: XCTestCase) {
        let url = URL(fileURLWithPath: path)
        guard let data = try? Data(contentsOf: url) else { return }
        let attachment = XCTAttachment(uniformTypeIdentifier: "public.png", name: name, payload: data)
        attachment.lifetime = .keepAlways
        testCase.add(attachment)
    }
    #endif

    // MARK: - Candidate Generation (NEVER touches committed baselines)

    private func recordCandidate(
        spec: VisualBaselineSpec,
        actualPNG: Data,
        reproduceCommand: String
    ) -> VisualVerificationOutcome {
        let fm = FileManager.default
        try? fm.createDirectory(at: candidatesDirectory, withIntermediateDirectories: true)

        let candidateURL = candidatesDirectory.appendingPathComponent(spec.fileName)
        try? actualPNG.write(to: candidateURL, options: .atomic)

        let manifestURL = baselinesDirectory.appendingPathComponent("manifest.json")
        var baselineURLForCurrentOS: URL? = baselinesDirectory.appendingPathComponent(spec.fileName)
        if let manifestData = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(VisualBaselineManifest.self, from: manifestData) {
            if let profiles = manifest.environments, !profiles.isEmpty {
                if let matchedProfile = profiles[hostEnvironment.osProfileKey] {
                    baselineURLForCurrentOS = resolveProfileDirectory(matchedProfile.directory)
                        .appendingPathComponent(spec.fileName)
                } else {
                    baselineURLForCurrentOS = nil
                }
            } else if manifest.environment.osMajorVersion != hostEnvironment.osMajorVersion {
                baselineURLForCurrentOS = nil
            }
        }
        let dims = VisualImageCodec.dimensions(of: actualPNG)
        let candidateHash = Self.sha256Hex(actualPNG)

        var status = "new"
        var baselineHash: String? = nil
        var changedPixels = 0
        var totalPixels = (dims?.pixelWidth ?? 0) * (dims?.pixelHeight ?? 0)
        var diffFileRel: String? = nil
        var diffAbsPath: String? = nil

        if let baselineURLForCurrentOS, let baselineData = try? Data(contentsOf: baselineURLForCurrentOS) {
            baselineHash = Self.sha256Hex(baselineData)
            if let comparison = try? VisualImageCodec.compare(baselinePNG: baselineData, actualPNG: actualPNG) {
                changedPixels = comparison.changedPixels
                totalPixels = comparison.totalPixels
                if comparison.isMatch {
                    status = "unchanged"
                } else {
                    status = "changed"
                    if let diffPNG = comparison.diffPNG {
                        let diffDir = candidatesDirectory.appendingPathComponent("diffs", isDirectory: true)
                        try? fm.createDirectory(at: diffDir, withIntermediateDirectories: true)
                        let diffURL = diffDir.appendingPathComponent("\(spec.id).diff.png")
                        try? diffPNG.write(to: diffURL, options: .atomic)
                        diffFileRel = "diffs/\(spec.id).diff.png"
                        diffAbsPath = diffURL.path
                    }
                }
            } else {
                status = "changed"
            }
        }

        let entry = VisualCandidateEntry(
            id: spec.id,
            surface: spec.surface,
            variant: spec.variant,
            status: status,
            candidateFile: spec.fileName,
            baselineFile: spec.fileName,
            diffFile: diffFileRel,
            logicalWidth: spec.logicalWidth,
            logicalHeight: spec.logicalHeight,
            pixelWidth: dims?.pixelWidth ?? 0,
            pixelHeight: dims?.pixelHeight ?? 0,
            backingScale: hostEnvironment.backingScale,
            appearance: spec.appearanceName,
            candidateSha256: candidateHash,
            baselineSha256: baselineHash,
            changedPixels: changedPixels,
            totalPixels: totalPixels,
            description: spec.description
        )
        upsertCandidateManifest(entry: entry)

        _ = reproduceCommand
        return .candidateRecorded(
            VisualCandidateRecordedReport(
                specID: spec.id,
                status: status,
                candidatePath: candidateURL.path,
                diffPath: diffAbsPath,
                changedPixels: changedPixels,
                totalPixels: totalPixels
            )
        )
    }

    private func upsertCandidateManifest(entry: VisualCandidateEntry) {
        let manifestURL = candidatesDirectory.appendingPathComponent("candidates-manifest.json")
        var entries: [VisualCandidateEntry] = []
        if let existingData = try? Data(contentsOf: manifestURL),
           let existing = try? JSONDecoder().decode(VisualCandidatesManifest.self, from: existingData) {
            entries = existing.candidates.filter { $0.id != entry.id }
        }
        entries.append(entry)
        entries.sort { $0.id < $1.id }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let manifest = VisualCandidatesManifest(
            schemaVersion: 1,
            generatedAt: iso.string(from: Date()),
            environment: hostEnvironment,
            promoteCommand: "node scripts/testing/promote-visual-baselines.mjs --approved-by <your-name>",
            candidates: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
        }
    }

    private func writeSingleActualArtifact(spec: VisualBaselineSpec, actualPNG: Data) -> String {
        let fm = FileManager.default
        let caseDiffDir = diffsDirectory.appendingPathComponent(spec.id, isDirectory: true)
        try? fm.createDirectory(at: caseDiffDir, withIntermediateDirectories: true)
        let actualOutURL = caseDiffDir.appendingPathComponent("actual.png")
        try? actualPNG.write(to: actualOutURL, options: .atomic)
        return actualOutURL.path
    }

    private func portablePath(_ url: URL) -> String {
        guard let repoRoot else { return url.path }
        let rootPath = repoRoot.standardizedFileURL.path.hasSuffix("/")
            ? repoRoot.standardizedFileURL.path
            : repoRoot.standardizedFileURL.path + "/"
        let targetPath = url.standardizedFileURL.path
        if targetPath.hasPrefix(rootPath) {
            return String(targetPath.dropFirst(rootPath.count))
        }
        return targetPath
    }

    private func recordObserverEvent(
        snapshotName: String,
        status: String,
        baselinePath: String?,
        actualPath: String?,
        diffPath: String?,
        changedPixels: Int,
        totalPixels: Int,
        environmentMismatch: String?,
        reproduceCommand: String
    ) {
        #if canImport(XCTest)
        XCTestEventObserver.recordVisualArtifact(
            snapshotName: snapshotName,
            status: status,
            baselinePath: baselinePath,
            actualPath: actualPath,
            diffPath: diffPath,
            changedPixels: changedPixels,
            totalPixels: totalPixels,
            environmentMismatch: environmentMismatch,
            reproduceCommand: reproduceCommand
        )
        #endif
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
