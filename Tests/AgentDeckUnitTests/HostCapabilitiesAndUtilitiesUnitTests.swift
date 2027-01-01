@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import Foundation
import XCTest

final class HostCapabilitiesAndUtilitiesUnitTests: XCTestCase {
    func testSharedExecutableLocatorAndDarwinProcessAncestry() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdeck-unit-exec-\(UUID().uuidString)", isDirectory: true)
        let fakeHome = sandbox.appendingPathComponent("home", isDirectory: true)
        let localBin = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        let pathBin = sandbox.appendingPathComponent("path-bin", isDirectory: true)
        try FileManager.default.createDirectory(at: localBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pathBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        func writeFile(_ url: URL, executable: Bool) throws {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.posixPermissions: executable ? 0o755 : 0o644],
                ofItemAtPath: url.path
            )
        }

        let nonExecLocal = localBin.appendingPathComponent("mytool")
        let execPathTool = pathBin.appendingPathComponent("mytool")
        try writeFile(nonExecLocal, executable: false)
        try writeFile(execPathTool, executable: true)

        let resolvedFromPath = ExecutableLocator.resolve(
            name: "mytool",
            candidates: ["~/.local/bin/mytool"],
            environment: ["PATH": pathBin.path],
            homeDirectory: fakeHome.path,
            includeDefaultSearchDirectories: false
        )
        XCTAssertEqual(resolvedFromPath, DeckProject.normalizePath(execPathTool.path))

        try writeFile(nonExecLocal, executable: true)
        let resolvedFromCandidate = ExecutableLocator.resolve(
            name: "mytool",
            candidates: ["~/.local/bin/mytool"],
            environment: ["PATH": pathBin.path],
            homeDirectory: fakeHome.path,
            includeDefaultSearchDirectories: false
        )
        XCTAssertEqual(resolvedFromCandidate, DeckProject.normalizePath(nonExecLocal.path))

        let overrideT3 = sandbox.appendingPathComponent("custom-override-t3")
        try writeFile(overrideT3, executable: true)
        let resolvedT3 = ExecutableLocator.resolve(
            for: .t3,
            environment: ["AGENTDECK_T3": overrideT3.path, "PATH": pathBin.path],
            homeDirectory: fakeHome.path,
            includeDefaultSearchDirectories: false
        )
        XCTAssertEqual(resolvedT3, DeckProject.normalizePath(overrideT3.path))

        let parents: [Int: Int] = [
            500: 400,
            400: 300,
            300: 1,
            700: 700,
            800: 801,
            801: 802,
            802: 800
        ]
        XCTAssertEqual(
            DarwinProcessAncestry.ancestorPIDs(startingAt: 500, parentPIDProvider: { parents[$0] }),
            [500, 400, 300]
        )
        XCTAssertEqual(
            DarwinProcessAncestry.ancestorPIDs(startingAt: 500, maxDepth: 2, parentPIDProvider: { parents[$0] }),
            [500, 400]
        )
        XCTAssertEqual(
            DarwinProcessAncestry.ancestorPIDs(startingAt: 700, parentPIDProvider: { parents[$0] }),
            [700]
        )
        XCTAssertEqual(
            DarwinProcessAncestry.ancestorPIDs(startingAt: 800, parentPIDProvider: { parents[$0] }),
            [800, 801, 802]
        )
        XCTAssertEqual(
            DarwinProcessAncestry.ancestorPIDs(startingAt: 1, parentPIDProvider: { parents[$0] }),
            []
        )

        let currentPID = Int(ProcessInfo.processInfo.processIdentifier)
        let expectedPPID = Int(getppid())
        XCTAssertEqual(DarwinProcessAncestry.parentPID(of: currentPID), expectedPPID)
        XCTAssertNil(DarwinProcessAncestry.parentPID(of: 0))
        XCTAssertNil(DarwinProcessAncestry.parentPID(of: 1))
        let liveChain = DarwinProcessAncestry.ancestorPIDs(startingAt: currentPID)
        XCTAssertEqual(liveChain.first, currentPID)
        if expectedPPID > 1 {
            XCTAssertTrue(liveChain.count >= 2 && liveChain[1] == expectedPPID)
        }
    }
}
