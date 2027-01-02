import AgentDeckDomain
import AgentDeckRuntime
import Foundation
import SwiftUI

// MARK: - Timestamp Formatter

@MainActor package enum DeckTimeFormatter {
    package static var referenceDateOverride: Date?
    package static var timeZoneOverride: TimeZone? {
        didSet {
            let tz = timeZoneOverride ?? .current
            clockFormatter.timeZone = tz
            dayClockFormatter.timeZone = tz
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dayClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    nonisolated static func parse(_ raw: String?) -> Date? {
        DeckSession.parseISO8601(raw)
    }

    package static func compact(_ raw: String?, now: Date? = nil) -> String {
        let effectiveNow = now ?? referenceDateOverride ?? Date()
        guard let date = parse(raw) else { return raw ?? "—" }
        let delta = max(0, effectiveNow.timeIntervalSince(date))
        let clock = clockFormatter.string(from: date)
        if delta < 60 { return "刚刚 · \(clock)" }
        if delta < 3600 { return "\(Int(delta / 60)) 分钟前 · \(clock)" }
        if delta < 86_400 { return "\(Int(delta / 3600)) 小时前 · \(clock)" }
        if delta < 172_800 { return "昨天 \(clock)" }
        return dayClockFormatter.string(from: date)
    }

    package static func shortRelative(_ raw: String?, now: Date? = nil) -> String? {
        let effectiveNow = now ?? referenceDateOverride ?? Date()
        guard let date = parse(raw) else { return nil }
        let delta = max(0, effectiveNow.timeIntervalSince(date))
        if delta < 60 { return "刚刚" }
        if delta < 3600 { return "\(Int(delta / 60))m" }
        if delta < 86_400 { return "\(Int(delta / 3600))h" }
        return "\(Int(delta / 86_400))d"
    }
}

// MARK: - Semantic Session Signal Presentation

/// Shared semantic status presentation for a `DeckSession` across Dashboard cards,
/// Inspector badges, Quick Switcher rows, and Menu Bar popover rows so color/label semantics stay unified.
struct DeckSessionSignal {
    let dotColor: Color
    let textColor: Color
    let compactLabel: String
    let detailLabel: String
    let hasActiveSignal: Bool

    init(session: DeckSession, mutedTextColor: Color = DeckPalette.textSecondary) {
        let attentionState = session.effectiveAttentionState
        let displayState = session.displayState
        let loss = session.isRetainedReminder ? " · 失去监控" : ""
        switch displayState {
        case .stale:
            dotColor = DeckPalette.statusIdleDot
            textColor = DeckPalette.textTertiary
            compactLabel = displayState.title
            detailLabel = compactLabel
            hasActiveSignal = false
        case .error:
            let unseen = (attentionState == .error)
            dotColor = DeckPalette.signalRed
            textColor = unseen ? DeckPalette.signalRed : mutedTextColor
            compactLabel = unseen ? "异常" + loss : "异常（已读）"
            detailLabel = compactLabel
            hasActiveSignal = unseen
        case .waitingInput:
            dotColor = DeckPalette.signalAmber
            textColor = DeckPalette.signalAmber
            let pending = session.pendingRequestCount
            let approvals = session.pendingBlockers.count { $0.kind == "permission_approval" }
            let questions = session.pendingHostQuestions.count + session.pendingBlockers.count { $0.kind == "user_question" }
            if approvals > 0 && questions > 0 {
                compactLabel = "提问 \(questions) · 审批 \(approvals)"
                detailLabel = "\(questions) 个提问 · \(approvals) 项审批"
            } else {
                compactLabel = pending > 0 ? "等待回复 \(pending)" : displayState.title
                detailLabel = pending > 0 ? "\(pending) 项请求需要回复" : "等待你的回复"
            }
            hasActiveSignal = true
        case .working:
            dotColor = DeckPalette.signalBlue
            textColor = DeckPalette.textPrimary
            compactLabel = displayState.title
            detailLabel = displayState.title
            hasActiveSignal = true
        case .finished:
            if attentionState == .finished {
                dotColor = DeckPalette.signalGreen
                textColor = DeckPalette.signalGreen
                compactLabel = "待验收" + loss
                detailLabel = compactLabel
                hasActiveSignal = true
            } else {
                dotColor = DeckPalette.statusIdleDot
                textColor = mutedTextColor
                compactLabel = displayState.title
                detailLabel = displayState.title
                hasActiveSignal = false
            }
        case .idle:
            dotColor = DeckPalette.statusIdleDot
            textColor = mutedTextColor
            compactLabel = session.displayStateTitle
            detailLabel = compactLabel
            hasActiveSignal = false
        }
    }
}
