import AgentDeckDomain
import AgentDeckTestSupport
@testable import AgentDeckUI
import AppKit
import XCTest

typealias StubSetupService = AgentDeckTestSupport.StubSetupService
typealias StaticHostResolver = AgentDeckTestSupport.LayeredStaticHostResolver

extension OffscreenViewHost where Content == SettingsWindowView {
    func detailScrollView(
        containing label: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSScrollView {
        let control = try XCTUnwrap(findControl(exactLabel: label), "缺少控件「\(label)」", file: file, line: line)
        return try XCTUnwrap(control.enclosingScrollView, "找不到「\(label)」所在的滚动区域", file: file, line: line)
    }

    func commandScrollView(
        for command: DeckCommand,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSScrollView {
        let field = allViews().compactMap { $0 as? NSTextField }.first { $0.stringValue == command.title }
        return try XCTUnwrap(field?.enclosingScrollView, "找不到命令「\(command.title)」所在的滚动区域", file: file, line: line)
    }
}
