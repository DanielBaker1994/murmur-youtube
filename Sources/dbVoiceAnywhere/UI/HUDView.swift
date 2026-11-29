import AppKit
import SwiftUI

/// Brand palette. Deliberately minimal for the skeleton — this is the surface the real
/// branding pass will replace.
enum Brand {
    static let accent = Color(red: 0.42, green: 0.55, blue: 1.0)
    static let accentWarm = Color(red: 0.76, green: 0.47, blue: 1.0)

    static var gradient: LinearGradient {
        LinearGradient(
            colors: [accent, accentWarm],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

struct HUDView: View {
    @Bindable var controller: DictationController

    var body: some View {
        HStack(spacing: 14) {
            Waveform(level: controller.level, isActive: controller.state == .listening)
                .frame(width: 76, height: 26)

            Text(label)
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(isError ? Color.red.opacity(0.9) : .primary.opacity(0.85))
                .lineLimit(2)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.12), value: controller.transcript)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(width: DS.HUD.pillSize.width, height: DS.HUD.pillSize.height)
        .background { backdrop }
        // The panel is larger than the pill so the shadow can fade to nothing inside it;
        // this centres the pill in that transparent margin.
        .frame(width: DS.HUD.panelSize.width, height: DS.HUD.panelSize.height)
    }

    /// Material, then the photo, then the hairline bevel.
    ///
    /// The photo hangs off the shape rather than sitting in a `ZStack` with it: a
    /// fill-aspect image there reports a size larger than the pill, which grows the stack,
    /// and `clipShape` then masks to *that* larger frame — leaving a square photo bleeding
    /// out past the rounded corners. An overlay never affects layout, so the clip is the
    /// pill exactly.
    private var backdrop: some View {
        // A capsule rather than a rounded rectangle with a hand-picked radius: the ends are
        // always true semicircles, and no literal needs to live in the view.
        let shape = Capsule(style: .continuous)
        return shape
            .fill(.ultraThinMaterial)
            .overlay {
                if let artwork = HUDArtwork.image {
                    Image(nsImage: artwork)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .opacity(DS.Material.artworkOpacity)
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.12), lineWidth: 1) }
            .shadow(
                color: DS.Shadow.hud.color,
                radius: DS.Shadow.hud.radius,
                x: DS.Shadow.hud.x,
                y: DS.Shadow.hud.y
            )
    }

    private var isError: Bool {
        if case .error = controller.state { return true }
        return false
    }

    private var label: String {
        switch controller.state {
        case .starting: "Listening…"
        case .listening: controller.transcript.isEmpty ? "Listening…" : controller.transcript
        // Parakeet transcribes in one pass on release, so there's nothing to show until
        // it lands — say what's happening instead of leaving an empty pill.
        case .finishing: controller.transcript.isEmpty ? "Transcribing…" : controller.transcript
        case .error(let message): message
        case .idle: ""
        }
    }
}

/// Level-reactive bars. Each bar gets a fixed phase offset so the group ripples rather
/// than pumping in unison.
private struct Waveform: View {
    let level: Float
    let isActive: Bool

    private static let barCount = 12
    private static let phases: [Double] = (0..<barCount).map { index in
        // Irrational multiplier keeps the offsets from lining up into a visible period.
        (Double(index) * 0.618).truncatingRemainder(dividingBy: 1)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isActive)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 3) {
                ForEach(0..<Self.barCount, id: \.self) { index in
                    Capsule()
                        .fill(Brand.gradient)
                        .frame(width: 3, height: height(for: index, at: t))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func height(for index: Int, at time: TimeInterval) -> CGFloat {
        let floorHeight: CGFloat = 3
        guard isActive else { return floorHeight }

        let phase = Self.phases[index]
        let wave = sin(time * 6.0 + phase * .pi * 2)
        let amplitude = CGFloat(max(0.04, level))
        // Wave rides on top of the level so bars still breathe during quiet passages.
        let scaled = amplitude * (0.55 + 0.45 * CGFloat(wave))
        return floorHeight + max(0, scaled) * 23
    }
}
