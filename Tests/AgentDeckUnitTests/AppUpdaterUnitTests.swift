@testable import AgentDeckDomain
@testable import AgentDeckRuntime
@testable import AgentDeckUI
import Foundation
import XCTest

final class AppUpdaterUnitTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-updater-unit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    func testAppVersionParsingAndOrdering() {
        let v010 = AppVersion(parsing: "0.1.0")
        let v020RC1 = AppVersion(parsing: "v0.2.0-rc.1")
        let v020RC2 = AppVersion(parsing: "v0.2.0-rc.2")
        let v020RC10 = AppVersion(parsing: "v0.2.0-rc.10")
        let v020 = AppVersion(parsing: "v0.2.0+build.60")
        let v100 = AppVersion(parsing: "1.0")

        XCTAssertNotNil(v010)
        XCTAssertNotNil(v020RC1)
        XCTAssertNotNil(v020RC2)
        XCTAssertNotNil(v020RC10)
        XCTAssertNotNil(v020)
        XCTAssertEqual(v100, AppVersion(major: 1, minor: 0, patch: 0))

        XCTAssertLessThan(v010!, v020RC1!)
        XCTAssertLessThan(v020RC1!, v020RC2!)
        XCTAssertLessThan(v020RC2!, v020RC10!)
        XCTAssertLessThan(v020RC10!, v020!)
        XCTAssertLessThan(v020!, v100!)

        XCTAssertNil(AppVersion(parsing: ""))
        XCTAssertNil(AppVersion(parsing: "vNext"))
        XCTAssertNil(AppVersion(parsing: "1.2.3-"))
    }

    func testParseLatestReleaseSelectsArchitectureAndChecksums() throws {
        let json = """
        {
          "tag_name": "v0.2.0",
          "name": "AgentDeck v0.2.0",
          "body": "### What's Changed\\n- Auto updater",
          "html_url": "https://github.com/TsichiChang/agent-deck/releases/tag/v0.2.0",
          "published_at": "2026-12-24T08:00:00Z",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "AgentDeck-v0.2.0-macos-x86_64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-x86_64.zip",
              "size": 21000000
            },
            {
              "name": "AgentDeck-v0.2.0-macos-arm64.zip",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/AgentDeck-v0.2.0-macos-arm64.zip",
              "size": 20000000
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/SHA256SUMS.txt",
              "size": 128
            }
          ]
        }
        """.data(using: .utf8)!

        let arm64 = try GitHubReleaseParser.parseLatestRelease(jsonData: json, architecture: .arm64)
        XCTAssertEqual(arm64.version, AppVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(arm64.archiveAsset?.name, "AgentDeck-v0.2.0-macos-arm64.zip")
        XCTAssertEqual(arm64.checksumAsset?.name, "SHA256SUMS.txt")
        XCTAssertNotNil(arm64.publishedAt)

        let intel = try GitHubReleaseParser.parseLatestRelease(jsonData: json, architecture: .x86_64)
        XCTAssertEqual(intel.archiveAsset?.name, "AgentDeck-v0.2.0-macos-x86_64.zip")
    }

    func testParseSHA256SumsAndHostValidation() {
        let validHashA = String(repeating: "a", count: 64)
        let validHashB = String(repeating: "F", count: 64)
        let text = """
        # comment line
        \(validHashA)  AgentDeck-v0.2.0-macos-arm64.zip
        \(validHashB) *./dist/AgentDeck-v0.2.0-macos-x86_64.zip
        short-hash  ignored.zip
        """
        let map = GitHubReleaseParser.parseSHA256Sums(text)
        XCTAssertEqual(map["AgentDeck-v0.2.0-macos-arm64.zip"], validHashA)
        XCTAssertEqual(map["AgentDeck-v0.2.0-macos-x86_64.zip"], validHashB.lowercased())
        XCTAssertNil(map["ignored.zip"])

        XCTAssertTrue(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "https://github.com/TsichiChang/agent-deck/releases/download/v0.2.0/a.zip")!))
        XCTAssertTrue(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/foo")!))
        XCTAssertTrue(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "https://release-assets.githubusercontent.com/asset")!))
        XCTAssertFalse(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "http://github.com/a.zip")!))
        XCTAssertFalse(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "https://github.com.evil.example/a.zip")!))
        XCTAssertFalse(GitHubReleaseParser.isTrustedDownloadHost(URL(string: "https://evil.example/a.zip")!))
    }

    func testResolveInstallTargetChecksBundleAndAppTranslocation() throws {
        let dir = try makeTempDir()
        let appURL = dir.appendingPathComponent("AgentDeck.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        XCTAssertEqual(GitHubReleaseParser.resolveInstallTarget(bundleURL: appURL), .replace(appURL.standardizedFileURL))

        let binaryURL = dir.appendingPathComponent("AgentDeck")
        if case .unsupported = GitHubReleaseParser.resolveInstallTarget(bundleURL: binaryURL) {
            // expected
        } else {
            XCTFail("Expected non-.app bundle path to be unsupported")
        }

        let translocated = URL(fileURLWithPath: "/private/var/folders/xx/T/AppTranslocation/ABC/d/AgentDeck.app")
        if case .unsupported = GitHubReleaseParser.resolveInstallTarget(bundleURL: translocated) {
            // expected
        } else {
            XCTFail("Expected AppTranslocation path to be unsupported")
        }
    }

    func testSettingsSearchFindsSoftwareUpdatesEntry() {
        let byChinese = SettingsSearchIndex.search("自动更新")
        XCTAssertTrue(byChinese.contains(where: { $0.id == "software-updates" && $0.pane == .general }))
        let byEnglish = SettingsSearchIndex.search("github release")
        XCTAssertTrue(byEnglish.contains(where: { $0.id == "software-updates" }))
    }
}
