import CoreMotion
import SwiftUI

/// Neigung des Handys (Schwerkraft, geglättet) für die Glitzerfolie. Läuft nur, solange eine Hülle offen ist.
@MainActor
final class PhoneTilt: ObservableObject {
    /// x: nach links/rechts gekippt, y: nach vorn/hinten; je −1 … 1
    @Published private(set) var value = CGPoint(x: 0, y: -0.7)
    private let motion = CMMotionManager()

    func start() {
        #if targetEnvironment(simulator)
        value = CGPoint(x: 0.22, y: -0.62)   // kein Bewegungssensor: ruhige Folie für die Bildschirmfotos
        #else
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 60
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let gravity = data?.gravity else { return }
            let now = CGPoint(x: gravity.x, y: gravity.z)
            MainActor.assumeIsolated { self?.follow(now) }
        }
        #endif
    }

    func stop() {
        motion.stopDeviceMotionUpdates()
    }

    private func follow(_ now: CGPoint) {
        let next = CGPoint(x: value.x + (now.x - value.x) * 0.22, y: value.y + (now.y - value.y) * 0.22)
        // Liegt das Handy still, wird nichts neu gezeichnet
        if abs(next.x - value.x) + abs(next.y - value.y) > 0.0008 { value = next }
    }
}

/// Glitzerfolie auf der Spielkarte: Regenbogenstreifen, ein Lichtstreif und Funken, die mit der Neigung des Handys wandern.
/// Schwarz heißt „kein Licht“: der Aufrufer legt sie mit .plusLighter über die Karte.
struct CardFoil: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var tilt = PhoneTilt()

    var body: some View {
        let t = tilt.value
        ZStack {
            rainbow(t).opacity(0.25).blendMode(.plusLighter)
            sheen(t).opacity(0.32).blendMode(.plusLighter)
            sparkles(t).blendMode(.plusLighter)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { if !reduceMotion { tilt.start() } }
        .onDisappear { tilt.stop() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !reduceMotion { tilt.start() } else { tilt.stop() }
        }
    }

    // MARK: Streifen

    /// Zwei volle Durchläufe; dazwischen klar, damit das Titelbild erkennbar bleibt.
    private static let stripes: [Gradient.Stop] = {
        let hues: [Double?] = [nil, 0.92, 0.08, 0.16, nil, 0.40, 0.52, 0.62, nil, 0.76]
        let count = hues.count * 2
        return (0...count).map { i in
            let color = hues[i % hues.count].map { Color(hue: $0, saturation: 0.75, brightness: 1) } ?? .black
            return Gradient.Stop(color: color, location: Double(i) / Double(count))
        }
    }()

    /// Der Verlauf ist doppelt so lang wie nötig und wiederholt sich: verschoben um den Nachkommateil läuft er endlos weiter.
    private func rainbow(_ t: CGPoint) -> some View {
        let shift = Self.fraction(t.x * 1.5 + t.y * 1.1)
        return LinearGradient(stops: Self.stripes,
                              startPoint: UnitPoint(x: -shift * 1.2, y: -shift),
                              endPoint: UnitPoint(x: 2.4 - shift * 1.2, y: 2 - shift))
    }

    private func sheen(_ t: CGPoint) -> some View {
        let at = Self.fraction(t.x * 0.9 + t.y * 0.7 + 0.2) * 2.6 - 0.8
        return LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .white, location: 0.5), .init(color: .black, location: 1)],
                              startPoint: UnitPoint(x: at - 0.22, y: at - 0.12), endPoint: UnitPoint(x: at + 0.22, y: at + 0.12))
    }

    private static func fraction(_ v: CGFloat) -> CGFloat { v - v.rounded(.down) }

    // MARK: Funken

    private struct Spark {
        let x, y, size, phase, dx, dy, hue: CGFloat
    }

    /// Feste, gleichmäßig wirkende Verteilung (immer dieselbe Folie)
    private static let sparks: [Spark] = {
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> CGFloat {
            seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
            return CGFloat(seed % 10_000) / 10_000
        }
        return (0..<70).map { _ in
            Spark(x: 0.05 + next() * 0.90, y: 0.04 + next() * 0.92, size: 0.018 + next() * next() * 0.075, phase: next() * 2 * .pi,
                  dx: 14 + next() * 16, dy: (next() - 0.5) * 44, hue: next())
        }
    }()

    private func sparkles(_ t: CGPoint) -> some View {
        Canvas { context, size in
            for spark in Self.sparks {
                // Jeder Funke blitzt nur in einem schmalen Winkel auf
                let angle = cos(spark.phase + t.x * spark.dx + t.y * spark.dy)
                guard angle > 0.7 else { continue }
                let light = pow(angle, 12)
                let center = CGPoint(x: spark.x * size.width, y: spark.y * size.height)
                let radius = spark.size * size.width * (0.6 + 0.4 * light)
                let glow = Color(hue: spark.hue, saturation: 0.35, brightness: 1)
                context.fill(Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)),
                             with: .radialGradient(Gradient(colors: [glow.opacity(0.65 * light), glow.opacity(0)]), center: center, startRadius: 0, endRadius: radius))
                context.fill(Self.star(center, radius), with: .color(.white.opacity(light)))
            }
        }
    }

    /// Vierzackiger Stern
    private static func star(_ c: CGPoint, _ r: CGFloat) -> Path {
        var path = Path()
        let waist = r * 0.10
        for i in 0..<4 {
            let a = CGFloat(i) * .pi / 2
            let tip = CGPoint(x: c.x + cos(a) * r, y: c.y + sin(a) * r)
            let dent = CGPoint(x: c.x + cos(a + .pi / 4) * waist * 1.4, y: c.y + sin(a + .pi / 4) * waist * 1.4)
            if i == 0 { path.move(to: tip) } else { path.addLine(to: tip) }
            path.addLine(to: dent)
        }
        path.closeSubpath()
        return path
    }
}
