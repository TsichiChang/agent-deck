@testable import AgentDeckDomain
@testable import AgentDeckRuntime
import Foundation
import XCTest

final class DynamicHarnessUnitTests: XCTestCase {
    func testPluginCommandUsesSyncedPatchWithQuotedPath() throws {
        let plugin = try XCTUnwrap(HarnessDefinition.catalog.first { $0.id.rawValue == "dsh" })
        XCTAssertEqual(
            plugin.launchCommand(runtime: "/Users/O'Brien/Application Support/runtime"),
            #"dsh web --patch '/Users/O'\''Brien/Application Support/runtime/src/adapters/dsh.patch.yml'"#
        )
        let root = AgentMonitorRuntimeSync.defaultBundledRuntimeDirectory()
        for definition in HarnessDefinition.catalog {
            guard let file = definition.launch?.last else { continue }
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path))
        }
    }
}
