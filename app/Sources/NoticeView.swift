// SPDX-License-Identifier: GPL-2.0-only
import AppKit
import SwiftUI

/// What the window shows while the Zune's own screen is dark: large thin
/// type, and while it starts, a light that runs along a line.
struct NoticeView: View {
    let text: String
    let isBusy: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The colours of the app's icon
    private static let colors = [Color(red: 0.96, green: 0.63, blue: 0.30), Color(red: 0.89, green: 0.32, blue: 0.42),
                                 Color(red: 0.55, green: 0.28, blue: 0.66)]

    var body: some View {
        GeometryReader { area in
            let unit = min(area.size.width, area.size.height)
            TimelineView(.animation(paused: !isBusy || reduceMotion)) { time in
                // 0 to 1 and back, slower at the ends
                let phase = time.date.timeIntervalSinceReferenceDate / 2.4
                let place = isBusy && !reduceMotion ? 0.5 - 0.5 * cos(phase * 2 * .pi) : 0.5
                VStack(alignment: .leading, spacing: unit * 0.055) {
                    Text(text)
                        .font(.system(size: unit * (isBusy ? 0.19 : 0.13), weight: .thin))
                        .tracking(-0.5)
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                        .fixedSize(horizontal: false, vertical: true)
                    if isBusy { line(at: place, unit: unit) }
                }
                .padding(.horizontal, unit * 0.11)
                .frame(width: area.size.width, height: area.size.height, alignment: .leading)
                .background {
                    // A faint glow that follows the light
                    RadialGradient(colors: [Self.colors[1].opacity(isBusy ? 0.24 : 0.10), .clear],
                                   center: UnitPoint(x: 0.2 + 0.6 * place, y: 0.62),
                                   startRadius: 0, endRadius: unit * 0.75)
                }
            }
        }
        .background(.black)
        .environment(\.colorScheme, .dark)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    private func line(at place: Double, unit: CGFloat) -> some View {
        Canvas { context, size in
            let y = size.height / 2, x = size.width * place, glow = size.width * 0.32
            let rule = Path(CGRect(x: 0, y: y - 0.5, width: size.width, height: 1))
            context.fill(rule, with: .color(.white.opacity(0.18)))
            let lit = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [.clear] + Self.colors + [.clear]),
                startPoint: CGPoint(x: x - glow, y: y), endPoint: CGPoint(x: x + glow, y: y))
            context.fill(Path(CGRect(x: 0, y: y - 1, width: size.width, height: 2)), with: lit)
            let r = unit * 0.045
            context.fill(Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)),
                         with: .radialGradient(Gradient(colors: [.white.opacity(0.95), Self.colors[0].opacity(0.45), .clear]),
                                               center: CGPoint(x: x, y: y), startRadius: 0, endRadius: r))
        }
        .frame(height: unit * 0.1)
    }
}

/// Lets clicks and dropped files through to the screen beneath.
final class NoticeHost: NSHostingView<NoticeView> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
