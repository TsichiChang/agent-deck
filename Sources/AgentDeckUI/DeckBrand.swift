import AgentDeckDomain
import AppKit
import SwiftUI

/// Use the same multi-resolution artwork as Finder and the Dock.
struct BrandEmblem: View {
    let size: CGFloat

    private static let artwork: NSImage = {
        if let url = Bundle.main.url(forResource: "AgentDeck", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        #if DEBUG
        // SwiftPM runs and offscreen tests don't have the app bundle assembled by build.sh.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        if let image = NSImage(contentsOf: root.appendingPathComponent("Resources/AgentDeck.icns")) {
            return image
        }
        #endif
        return NSApplication.shared.applicationIconImage
    }()

    var body: some View {
        Image(nsImage: Self.artwork)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct DeckWordmark: View {
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            BrandEmblem(size: compact ? 32 : 38)
            Text("AgentDeck")
                .font(.system(size: compact ? 14 : 15.5, weight: .bold, design: .rounded))
                .foregroundStyle(DeckPalette.textPrimary)
        }
    }
}

/// Carry the two tilted cards into section headers, with the section glyph on the front.
struct DeckStackSymbol: View {
    let systemName: String
    let size: CGFloat

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .fill(DeckPalette.cobalt)
                .frame(width: size * 0.75, height: size * 0.58)
                .rotationEffect(.degrees(-14))
                .offset(x: -size * 0.075, y: -size * 0.30)
            RoundedRectangle(cornerRadius: size * 0.17, style: .continuous)
                .fill(DeckPalette.azure)
                .frame(width: size * 0.82, height: size * 0.61)
                .rotationEffect(.degrees(-5.5))
                .offset(x: size * 0.04, y: -size * 0.16)
            RoundedRectangle(cornerRadius: size * 0.21, style: .continuous)
                .fill(LinearGradient(
                    colors: [DeckPalette.ink, Color(deckHex: "08090D")],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ))
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.21, style: .continuous)
                        .strokeBorder(DeckPalette.border, lineWidth: 0.8)
                }
                .frame(width: size * 0.94, height: size * 0.64)
                .overlay {
                    Image(systemName: systemName)
                        .font(.system(size: size * 0.36, weight: .semibold))
                        .foregroundStyle(DeckPalette.ivory)
                }
        }
        .frame(width: size, height: size, alignment: .bottom)
        .accessibilityHidden(true)
    }
}

/// A compact version of Mark.svg. Separate strokes keep both cards legible at menu-bar size.
enum DeckMenuBarMark {
    static func image(
        tone: MenuBarSemanticTone,
        style: MenuBarDisplayStyle,
        foreground: NSColor = .labelColor
    ) -> NSImage {
        let dot = style.showsDot ? tone.dotColor : nil
        let filled = tone == .error || tone == .waiting
        let size = NSSize(width: dot == nil ? 18 : 21, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            let ink: NSColor = dot == nil ? .black : foreground
            context.setStrokeColor(ink.cgColor)
            context.setFillColor(ink.cgColor)
            context.setLineWidth(1.5)
            context.setLineCap(.round)

            context.move(to: CGPoint(x: 2.25, y: 13.75))
            context.addLine(to: CGPoint(x: 11.5, y: 16.25))
            context.move(to: CGPoint(x: 4, y: 11.8))
            context.addLine(to: CGPoint(x: 14.5, y: 13.25))
            context.strokePath()

            let face = CGRect(x: 1, y: 1, width: 16, height: 9.5)
            let rect = filled ? face : face.insetBy(dx: 0.75, dy: 0.75)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: 4, cornerHeight: 4, transform: nil))
            context.drawPath(using: filled ? .fill : .stroke)
            if filled { context.setBlendMode(.clear) }
            for x in [6.5, 11.5] {
                let eye = CGRect(x: x - 1, y: 3.75, width: 2, height: 4)
                context.addPath(CGPath(roundedRect: eye, cornerWidth: 1, cornerHeight: 1, transform: nil))
                context.fillPath()
            }

            if let dot {
                let badge = CGRect(x: 14.1, y: 11.3, width: 5.2, height: 5.2)
                context.setBlendMode(.clear)
                context.fillEllipse(in: badge.insetBy(dx: -1.1, dy: -1.1))
                context.setBlendMode(.normal)
                context.setFillColor(dot.cgColor)
                context.fillEllipse(in: badge)
            }
            context.endTransparencyLayer()
            return true
        }
        image.isTemplate = dot == nil
        image.accessibilityDescription = "AgentDeck"
        return image
    }
}

struct MenuBarMarkPreview: View {
    @Environment(\.colorScheme) private var scheme
    let tone: MenuBarSemanticTone
    let style: MenuBarDisplayStyle
    let height: CGFloat

    var body: some View {
        // SwiftUI can rasterize a non-template NSImage outside the window's AppKit appearance.
        let ink = scheme == .dark ? DeckPalette.textPrimaryToken.dark : DeckPalette.textPrimaryToken.light
        Image(nsImage: DeckMenuBarMark.image(tone: tone, style: style, foreground: ink))
            .resizable()
            .scaledToFit()
            .frame(height: height)
            .foregroundStyle(DeckPalette.textPrimary)
            .accessibilityHidden(true)
    }
}
