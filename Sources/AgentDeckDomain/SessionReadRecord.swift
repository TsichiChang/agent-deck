import Foundation

/// One slot per visible Session. An observed result consumes its notification opportunity
/// even on a silent initial scan. This is independent of whether the user has read it.
public struct SessionReadRecord: Codable, Equatable, Sendable {
    var acknowledgement: SessionStateWatermark?
    var result: SavedSessionResult?

    package var pendingResult: SavedSessionResult? {
        guard let result, result.watermark.state == .finished || result.watermark.state == .error,
              !result.watermark.matchesAcknowledgement(acknowledgement) else { return nil }
        return result
    }

    var stateSince: String { result?.watermark.stateSince ?? acknowledgement?.stateSince ?? "" }

    init(acknowledgement: SessionStateWatermark? = nil) {
        self.acknowledgement = acknowledgement
    }

    // Keep the legacy acknowledgement fields at the top level. In particular an
    // unread result must never be decoded as a legacy acknowledgement.
    private enum CodingKeys: CodingKey { case result }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        acknowledgement = try? SessionStateWatermark(from: decoder)
        result = try fields.decodeIfPresent(SavedSessionResult.self, forKey: .result)
    }

    public func encode(to encoder: Encoder) throws {
        try acknowledgement?.encode(to: encoder)
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeIfPresent(result, forKey: .result)
    }
}

/// A confirmed turn, with only the identity needed to locate its original owner.
/// Never encode DeckSession, DeckHost, or monitor instances: they can contain user text and paths.
package struct SavedSessionResult: Codable, Equatable, Sendable {
    package let watermark: SessionStateWatermark
    package let harness: DeckHarness
    package let groupId: String?
    private let fallbackKind: DeckHostKind?

    init(_ session: DeckSession, watermark: SessionStateWatermark) {
        self.watermark = watermark
        harness = session.harness
        groupId = session.groupId
        fallbackKind = watermark.resultHost == nil ? session.host.kind : nil
    }

    package var host: DeckHost {
        switch watermark.resultHost {
        case let .t3(environment, parent, source):
            .t3(.init(threadId: watermark.hostThreadId, sourceThreadId: source,
                      forkedFromThreadId: parent, environmentId: environment))
        case .codexDesktop(let nativeID):
            .codexDesktop(nativeSessionId: nativeID, workspacePath: nil)
        case .other(let kind):
            .statusOnly(kind: kind)
        case nil:
            .statusOnly(kind: fallbackKind ?? .unknownTerminal)
        }
    }
}
