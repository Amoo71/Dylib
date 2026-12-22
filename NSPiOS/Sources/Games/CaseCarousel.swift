import SwiftUI
import UIKit

/// Echte 3D-Hülle aus Core-Animation-Flächen (Vorderseite, Rücken, Kante) mit gemeinsamer Perspektive. Beim Scrollen
/// ändert sich nur die Drehung der fertigen Bitmaps: das macht der Grafikchip, ohne dass SwiftUI etwas neu zeichnet.
final class CaseBoxView: UIView {
    private let world = CATransformLayer()
    private let front = CALayer(), spine = CALayer(), edge = CAGradientLayer(), gloss = CAGradientLayer(), shadow = CAGradientLayer()
    private var shown: ObjectIdentifier?
    /// Drehung in Ruhe: ein Stück Rücken ist immer zu sehen
    private static let rest: CGFloat = 0.30
    var flat = false {
        didSet { if flat != oldValue { updatePose(animated: true) } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        shadow.type = .radial
        shadow.colors = [UIColor.black.withAlphaComponent(0.55).cgColor, UIColor.black.withAlphaComponent(0).cgColor]
        shadow.startPoint = CGPoint(x: 0.5, y: 0.5)
        shadow.endPoint = CGPoint(x: 1, y: 1)
        layer.addSublayer(shadow)
        layer.addSublayer(world)
        edge.colors = [UIColor(white: 0.62, alpha: 1).cgColor, UIColor(white: 0.90, alpha: 1).cgColor, UIColor(white: 0.55, alpha: 1).cgColor]
        edge.startPoint = CGPoint(x: 0, y: 0.5)
        edge.endPoint = CGPoint(x: 1, y: 0.5)
        gloss.colors = [UIColor(white: 1, alpha: 0).cgColor, UIColor(white: 1, alpha: 0.26).cgColor, UIColor(white: 1, alpha: 0).cgColor]
        for side in [front, spine, edge] {
            side.isDoubleSided = false
            side.allowsEdgeAntialiasing = true
            side.contentsGravity = .resize
            side.minificationFilter = .trilinear
            world.addSublayer(side)
        }
        front.addSublayer(gloss)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:)") }

    func show(_ art: GameArt?) {
        let id = art.map { ObjectIdentifier($0.front) }
        guard id != shown else { return }
        shown = id
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        front.contents = art?.front.cgImage
        spine.contents = art?.spine.cgImage
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let h = bounds.height, w = h / CoverArt.aspect, d = w * CoverArt.depth
        guard h > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / (h * 3.2)
        layer.sublayerTransform = perspective
        world.position = CGPoint(x: bounds.midX, y: bounds.midY)
        for side in [front, spine, edge] { side.position = .zero }
        front.bounds = CGRect(x: 0, y: 0, width: w, height: h)
        front.transform = CATransform3DMakeTranslation(0, 0, d / 2)
        gloss.frame = front.bounds.insetBy(dx: w * 0.02, dy: h * 0.012)
        spine.bounds = CGRect(x: 0, y: 0, width: d, height: h)
        spine.transform = CATransform3DRotate(CATransform3DMakeTranslation(-w / 2, 0, 0), -.pi / 2, 0, 1, 0)
        edge.bounds = spine.bounds
        edge.transform = CATransform3DRotate(CATransform3DMakeTranslation(w / 2, 0, 0), .pi / 2, 0, 1, 0)
        // Hinter der Hülle: sonst schneidet die gedrehte Vorderseite durch den Schatten (Kante unten rechts). Größe und Lage
        // gleichen aus, dass Entferntes kleiner erscheint
        let back = w * 0.75, far = 1 + back / (h * 3.2)
        shadow.zPosition = -back
        shadow.bounds = CGRect(x: 0, y: 0, width: w * 1.25 * far, height: h * 0.10 * far)
        shadow.position = CGPoint(x: bounds.midX, y: bounds.midY + h * 0.52 * far)
        CATransaction.commit()
        updatePose()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updatePose()
    }

    /// Drehung aus der Lage im Karussell: die Mitte schaut nach vorn, die Nachbarn drehen sich zur Mitte.
    func updatePose(animated: Bool = false) {
        guard let window, bounds.width > 1 else { return }
        let x = convert(CGPoint(x: bounds.midX, y: 0), to: window).x
        let t = (x - window.bounds.midX) / (bounds.width * 1.1)
        guard abs(t) < 4 else { return }
        let bent = tanh(t * 1.1)
        let angle = flat ? 0 : Self.rest * (1 - min(abs(t), 1) * 0.4) - bent * 0.78
        let scale = 1 - min(abs(t), 1.6) * 0.11
        var pose = CATransform3DMakeScale(scale, scale, scale)
        pose = CATransform3DRotate(pose, angle, 0, 1, 0)
        CATransaction.begin()
        if animated {
            CATransaction.setAnimationDuration(0.2)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        world.transform = pose
        // Lichtstreifen wandert mit der Drehung
        let shine = 0.5 + angle * 0.9
        gloss.startPoint = CGPoint(x: shine - 0.45, y: 0)
        gloss.endPoint = CGPoint(x: shine + 0.35, y: 0.7)
        CATransaction.commit()
    }
}

/// Meldet den sichtbaren Hüllen jede Scroll-Bewegung, ohne den Umweg über SwiftUI-Zustände.
@MainActor
final class CarouselDriver {
    private let boxes = NSHashTable<CaseBoxView>.weakObjects()
    func add(_ box: CaseBoxView) { boxes.add(box) }
    func tick() { for box in boxes.allObjects { box.updatePose() } }
}

private struct CaseBox: UIViewRepresentable {
    let art: GameArt?
    let driver: CarouselDriver
    let flat: Bool

    func makeUIView(context: Context) -> CaseBoxView {
        let view = CaseBoxView()
        driver.add(view)
        return view
    }

    func updateUIView(_ view: CaseBoxView, context: Context) {
        view.show(art)
        view.flat = flat
    }
}

/// Ansicht „Hüllen“: waagerechtes Karussell. Tippen öffnet, Halten zeigt alle Optionen.
struct CaseCarousel<MenuContent: View>: View {
    let games: [GameEntry]
    let art: [String: GameArt]
    let caseSize: CGSize
    /// Breite des Bildschirmbereichs (für den Rand links und rechts)
    let width: CGFloat
    @Binding var centered: String?
    /// Diese Hülle ist gerade offen (die Attrappe im Karussell macht solange Platz)
    let opened: String?
    /// Gleich geht sie auf: dreht sich flach nach vorn
    let opening: String?
    let tap: (GameEntry) -> Void
    @ViewBuilder let menu: (GameEntry) -> MenuContent

    @State private var driver = CarouselDriver()

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: caseSize.width * 0.06) {
                ForEach(games) { game in
                    CaseBox(art: art[game.titleID], driver: driver, flat: opening == game.titleID)
                        .frame(width: caseSize.width, height: caseSize.height)
                        .opacity(opened == game.titleID ? 0 : 1)
                        .contentShape(.rect)
                        .contentShape(.contextMenuPreview, .rect(cornerRadius: 12))
                        .onTapGesture { tap(game) }
                        .contextMenu {
                            menu(game)
                        } preview: {
                            CasePreview(game: game, art: art[game.titleID])
                        }
                        .accessibilityElement()
                        .accessibilityLabel(game.name)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { tap(game) }
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, max(0, (width - caseSize.width) / 2), for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $centered, anchor: .center)
        .scrollIndicators(.hidden)
        .scrollClipDisabled()
        .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.x }, action: { _, _ in driver.tick() })
        .sensoryFeedback(.selection, trigger: centered)
        .frame(height: caseSize.height)
    }
}

/// Was beim Gedrückthalten groß erscheint: die geschlossene Hülle von vorn.
struct CasePreview: View {
    let game: GameEntry
    let art: GameArt?

    var body: some View {
        if let art {
            Image(uiImage: art.front).resizable().frame(width: 200, height: 200 * CoverArt.aspect)
        } else {
            Text(game.name).font(.headline).padding(24)
        }
    }
}
