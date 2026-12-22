import SwiftUI
import UIKit

/// Bilder eines Spiels: Titelbild aus den Spieldateien und daraus gezeichnet Hülle (Vorderseite, Rücken) und Spielkarte.
struct GameArt: @unchecked Sendable {
    let icon: UIImage?
    let front: UIImage
    let spine: UIImage
    let card: UIImage
    /// Leitfarbe des Titelbilds für das Licht hinter der Hülle
    let tint: Color
}

/// Lädt und zeichnet die Bilder einmal im Hintergrund. Die Ansichten zeigen danach nur noch fertige Bitmaps –
/// früher las jede Karte ihr Titelbild bei jedem Neuzeichnen von der Festplatte.
@MainActor
final class ArtStore: ObservableObject {
    static let shared = ArtStore()

    @Published private(set) var art: [String: GameArt] = [:]
    private var stamps: [String: String] = [:]
    private var loading = false
    private var again: [GameEntry]?

    func load(_ games: [GameEntry]) async {
        if loading { again = games; return }
        loading = true
        for game in games {
            let old = art[game.titleID] == nil ? nil : stamps[game.titleID]
            let result = await Task.detached(priority: .userInitiated) { CoverArt.render(game, unless: old) }.value
            if let (stamp, new) = result {
                stamps[game.titleID] = stamp
                art[game.titleID] = new
            }
        }
        let known = Set(games.map(\.titleID))
        if art.keys.contains(where: { !known.contains($0) }) {
            art = art.filter { known.contains($0.key) }
            stamps = stamps.filter { known.contains($0.key) }
        }
        loading = false
        if let next = again { again = nil; await load(next) }
    }
}

enum CoverArt {
    /// Maße der Hülle: Breite : Höhe : Tiefe wie eine echte Spielhülle (105 × 170 × 11 mm)
    static let aspect: CGFloat = 170.0 / 105.0
    static let depth: CGFloat = 0.115
    static let cardAspect: CGFloat = 1.46
    private static let red = UIColor(red: 0.86, green: 0.10, blue: 0.13, alpha: 1)

    // MARK: Titelbild finden

    /// Titelbild-Dateien in einem entpackten Ordner (control/icon_<Sprache>.dat = JPEG), Englisch zuerst.
    static func icons(in folder: URL) -> [URL] {
        let fm = FileManager.default
        let controls = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.lowercased().hasPrefix("control") }.sorted()
        return controls.flatMap { name -> [URL] in
            let dir = folder.appendingPathComponent(name, isDirectory: true)
            return ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.lowercased().contains("icon_") }
                .sorted { rank($0) < rank($1) }
        }
    }

    private static func rank(_ url: URL) -> String {
        let name = url.lastPathComponent
        if name.contains("AmericanEnglish") { return "0" }
        if name.contains("BritishEnglish") { return "1" }
        return "2" + name
    }

    /// Bild lesen; nil, wenn die Datei fehlt oder kaputt ist (die Endung .dat sagt nichts über das Format).
    static func image(_ url: URL) -> UIImage? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty, let image = UIImage(data: data), image.size.width > 1 else { return nil }
        return image
    }

    /// Titelbild eines Spiels. Früher gab es nur icon.jpg, und das entstand erst beim Installieren: während des Baus, nach
    /// einem gescheiterten Bau oder wenn die erste Bilddatei unlesbar war, blieb das Cover leer.
    static func locate(_ game: GameEntry) -> (url: URL, image: UIImage)? {
        let own = URL(fileURLWithPath: game.exefsPath).deletingLastPathComponent()
        let saved = GameLibrary.iconURL(game.titleID)
        func first(_ urls: [URL]) -> (url: URL, image: UIImage)? {
            for url in urls { if let image = image(url) { return (url, image) } }
            return nil
        }
        if let hit = first(icons(in: own)) ?? first([saved]) { return hit }
        // irgendein anderer entpackter Ordner desselben Spiels (Basis oder Update)
        for program in GameLibrary.availablePrograms(in: GameLibrary.extractedDir, allVersions: true) where program.titleID == game.titleID {
            if let hit = first(icons(in: program.exefs.deletingLastPathComponent())) { return hit }
        }
        // zuletzt das kleine Symbol der installierten App
        if let app = LiveContainer.applicationsDir?.appendingPathComponent(game.bundleName, isDirectory: true) {
            return first([app.appendingPathComponent("AppIcon60x60@3x.png"), app.appendingPathComponent("AppIcon60x60@2x.png")])
        }
        return nil
    }

    /// Eigenes Cover (halten › Eigenes Cover): in den Spieldateien steckt nur das quadratische Titelbild, kein Hüllen-Cover.
    static func coverURL(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid).appendingPathComponent("cover.jpg")
    }

    /// Gewähltes Bild als Cover speichern (verkleinert); nil = wieder das Titelbild des Spiels.
    static func saveCover(_ data: Data?, for tid: String) -> Bool {
        let url = coverURL(tid)
        guard let data else { try? FileManager.default.removeItem(at: url); return true }
        guard let image = UIImage(data: data), image.size.width > 1 else { return false }
        let factor = min(1, 1400 / max(image.size.width * image.scale, image.size.height * image.scale))
        let size = CGSize(width: image.size.width * image.scale * factor, height: image.size.height * image.scale * factor)
        let small = canvas(size, opaque: true) { ctx, r in ctx.interpolationQuality = .high; image.draw(in: r) }
        guard let jpeg = small.jpegData(compressionQuality: 0.9) else { return false }
        return (try? jpeg.write(to: url, options: .atomic)) != nil
    }

    /// Alle Bilder eines Spiels; nil, wenn sich seit `unless` nichts geändert hat.
    static func render(_ game: GameEntry, unless old: String?) -> (String, GameArt)? {
        let found = locate(game)
        let attributes = found.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.url.path) }
        let own = image(coverURL(game.titleID))
        let ownDate = (try? FileManager.default.attributesOfItem(atPath: coverURL(game.titleID).path))?[.modificationDate]
        let stamp = "\(ownDate ?? 0)|\(game.name)|\(found?.url.path ?? "-")|\(attributes?[.size] ?? 0)|\(attributes?[.modificationDate] ?? 0)"
        guard stamp != old else { return nil }
        // Für später sichern: der entpackte Ordner wird nach dem Bau oft gelöscht
        let saved = GameLibrary.iconURL(game.titleID)
        if let found, found.url != saved, found.url.pathExtension != "png", image(saved) == nil {
            try? FileManager.default.createDirectory(at: saved.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: saved)
            try? FileManager.default.copyItem(at: found.url, to: saved)
        }
        let icon = found?.image ?? own
        return (stamp, GameArt(icon: icon, front: front(icon, cover: own, title: game.name), spine: spine(title: game.name), card: card(icon, title: game.name), tint: tint(own ?? icon)))
    }

    /// Leitfarbe: Mittel aus 12 × 12 Bildpunkten, kräftige Farben zählen mehr als graue, schwarze und weiße.
    static func tint(_ image: UIImage?) -> Color {
        let n = 12
        var pixels = [UInt8](repeating: 0, count: n * n * 4)
        guard let source = image?.cgImage,
              let ctx = CGContext(data: &pixels, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Color(red: 0.34, green: 0.40, blue: 0.85) }
        ctx.interpolationQuality = .medium
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let data = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return .gray }
        var sum = (r: 0.0, g: 0.0, b: 0.0), weight = 0.0
        for i in 0..<n * n {
            let r = Double(data[i * 4]) / 255, g = Double(data[i * 4 + 1]) / 255, b = Double(data[i * 4 + 2]) / 255
            let high = max(r, g, b), w = 0.02 + (high - min(r, g, b)) * high
            sum = (sum.r + r * w, sum.g + g * w, sum.b + b * w)
            weight += w
        }
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
        UIColor(red: sum.r / weight, green: sum.g / weight, blue: sum.b / weight, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
        // fast graue Titelbilder bleiben grau, alle anderen leuchten
        return Color(hue: hue, saturation: saturation < 0.12 ? saturation : max(saturation, 0.55), brightness: max(brightness, 0.70))
    }

    // MARK: Zeichnen

    private static func canvas(_ size: CGSize, opaque: Bool = false, _ draw: (CGContext, CGRect) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: size, format: format).image { draw($0.cgContext, CGRect(origin: .zero, size: size)) }
    }

    private static func gradient(_ ctx: CGContext, _ colors: [UIColor], _ stops: [CGFloat], from: CGPoint, to: CGPoint) {
        guard let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: stops) else { return }
        ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private static func fill(_ size: CGSize, in rect: CGRect) -> CGRect {
        let scale = max(rect.width / size.width, rect.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
    }

    /// Weichgezeichneter Hintergrund aus dem Titelbild: klein rechnen und wieder groß ziehen (billig, ohne Core Image).
    private static func soft(_ image: UIImage) -> UIImage {
        let tiny = canvas(CGSize(width: 7, height: 7), opaque: true) { ctx, r in ctx.interpolationQuality = .high; image.draw(in: r) }
        return canvas(CGSize(width: 56, height: 56), opaque: true) { ctx, r in ctx.interpolationQuality = .high; tiny.draw(in: r.insetBy(dx: -5, dy: -5)) }
    }

    private static func symbol(_ name: String, _ size: CGFloat, _ color: UIColor) -> UIImage? {
        UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .bold))?
            .withTintColor(color, renderingMode: .alwaysOriginal)
    }

    /// Das NSPiOS-Zeichen auf Hüllen und Karten: ein quer liegendes Handy
    private static func logo(_ size: CGFloat, _ color: UIColor) -> UIImage? {
        // Selbst gezeichnet: Apples Symbol sieht so klein eher nach Batterie aus
        let box = CGSize(width: size * 1.9, height: size * 0.98)
        return canvas(box) { _, bounds in
            let line = size * 0.12
            let body = UIBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2), cornerRadius: size * 0.24)
            color.setStroke()
            body.lineWidth = line
            body.stroke()
            color.setFill()
            // Kamera-Insel links, Play-Dreieck in der Mitte
            let island = CGRect(x: line + size * 0.09, y: bounds.midY - size * 0.15, width: size * 0.10, height: size * 0.30)
            UIBezierPath(roundedRect: island, cornerRadius: island.width / 2).fill()
            let play = UIBezierPath()
            play.move(to: CGPoint(x: bounds.midX - size * 0.13, y: bounds.midY - size * 0.20))
            play.addLine(to: CGPoint(x: bounds.midX + size * 0.22, y: bounds.midY))
            play.addLine(to: CGPoint(x: bounds.midX - size * 0.13, y: bounds.midY + size * 0.20))
            play.close()
            play.fill()
        }
    }

    private static func draw(_ text: String, in rect: CGRect, size: CGFloat, color: UIColor = .white, shadow: Bool = false, lines: Int = 1) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = lines > 1 ? .byWordWrapping : .byTruncatingTail
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style]
        if shadow {
            let s = NSShadow()
            s.shadowColor = UIColor.black.withAlphaComponent(0.6)
            s.shadowBlurRadius = 8
            s.shadowOffset = CGSize(width: 0, height: 2)
            attributes[.shadow] = s
        }
        // so groß wie möglich, höchstens `size`
        var points = size
        var height: CGFloat = 0
        while points > 10 {
            attributes[.font] = UIFont.systemFont(ofSize: points, weight: .heavy)
            let needed = (text as NSString).boundingRect(with: CGSize(width: lines > 1 ? rect.width : 10_000, height: 10_000),
                                                         options: [.usesLineFragmentOrigin], attributes: attributes, context: nil)
            height = needed.height
            if needed.height <= rect.height + 1, needed.width <= rect.width + 1 { break }
            points -= 2
        }
        let box = CGRect(x: rect.minX, y: rect.midY - min(height, rect.height) / 2, width: rect.width, height: min(height, rect.height) + 2)
        (text as NSString).draw(with: box, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes, context: nil)
    }

    /// Vorderseite: transparente Hülle, darin das Cover – das ganze Titelbild, nach oben und unten weich verlängert.
    static func front(_ titleIcon: UIImage?, cover: UIImage?, title: String) -> UIImage {
        // hochkantes eigenes Bild = fertiges Cover (füllt alles, ohne Ecke und Schrift); quadratisch wie ein Titelbild
        let full = cover.flatMap { $0.size.height > $0.size.width * 1.2 ? $0 : nil }
        let icon = cover ?? titleIcon
        let size = CGSize(width: 480, height: (480 * aspect).rounded())
        return canvas(size) { ctx, bounds in
            let shell = UIBezierPath(roundedRect: bounds, cornerRadius: 17)
            shell.addClip()
            gradient(ctx, [UIColor(white: 0.93, alpha: 1), UIColor(white: 0.70, alpha: 1)], [0, 1], from: .zero, to: CGPoint(x: size.width, y: size.height))

            let sheet = CGRect(x: 3, y: 10, width: size.width - 13, height: size.height - 20)
            ctx.saveGState()
            UIBezierPath(roundedRect: sheet, cornerRadius: 5).addClip()
            if let full {
                ctx.interpolationQuality = .high
                full.draw(in: fill(full.size, in: sheet))
            } else if let icon {
                let back = soft(icon)
                ctx.interpolationQuality = .high
                back.draw(in: fill(back.size, in: sheet))
                gradient(ctx, [UIColor(white: 0, alpha: 0.10), UIColor(white: 0, alpha: 0), UIColor(white: 0, alpha: 0.55)], [0, 0.45, 1],
                         from: sheet.origin, to: CGPoint(x: sheet.minX, y: sheet.maxY))
                let art = CGRect(x: sheet.minX, y: sheet.minY + 122, width: sheet.width, height: sheet.width)
                ctx.saveGState()
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                icon.draw(in: art)
                ctx.setBlendMode(.destinationIn)
                gradient(ctx, [.clear, .black, .black, .clear], [0, 0.07, 0.93, 1], from: art.origin, to: CGPoint(x: art.minX, y: art.maxY))
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            } else {
                gradient(ctx, [UIColor(red: 0.34, green: 0.28, blue: 0.75, alpha: 1), UIColor(red: 0.10, green: 0.45, blue: 0.70, alpha: 1)], [0, 1],
                         from: sheet.origin, to: CGPoint(x: sheet.maxX, y: sheet.maxY))
                if let pad = logo(150, UIColor(white: 1, alpha: 0.9)) {
                    pad.draw(at: CGPoint(x: sheet.midX - pad.size.width / 2, y: sheet.midY - pad.size.height / 2 - 20))
                }
            }
            if full == nil {
                draw(title, in: CGRect(x: sheet.minX + 24, y: sheet.maxY - 146, width: sheet.width - 48, height: 122), size: 38, shadow: true, lines: 2)

                // rote Ecke oben links
                red.setFill()
                ctx.fill(CGRect(x: sheet.minX, y: sheet.minY, width: 118, height: 112))
                if let pad = logo(44, .white) {
                    pad.draw(at: CGPoint(x: sheet.minX + 59 - pad.size.width / 2, y: sheet.minY + 45 - pad.size.height / 2))
                }
                draw("NSPiOS", in: CGRect(x: sheet.minX + 8, y: sheet.minY + 74, width: 102, height: 26), size: 20)
            }
            ctx.restoreGState()

            // Kunststoff: Lichtkante oben, Kante rechts, Glanz
            gradient(ctx, [UIColor(white: 1, alpha: 0.20), UIColor(white: 1, alpha: 0.02), UIColor(white: 1, alpha: 0), UIColor(white: 1, alpha: 0.07)],
                     [0, 0.33, 0.34, 1], from: .zero, to: CGPoint(x: size.width, y: size.height * 0.8))
            UIColor(white: 1, alpha: 0.65).setStroke()
            let rim = UIBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), cornerRadius: 16)
            rim.lineWidth = 3
            rim.stroke()
        }
    }

    /// Rücken: rot, Titel von oben nach unten.
    static func spine(title: String) -> UIImage {
        let size = CGSize(width: (480 * depth).rounded(), height: (480 * aspect).rounded())
        return canvas(size, opaque: true) { ctx, bounds in
            red.setFill()
            ctx.fill(bounds)
            gradient(ctx, [UIColor(white: 0, alpha: 0.30), UIColor(white: 1, alpha: 0.12), UIColor(white: 0, alpha: 0.12)], [0, 0.55, 1],
                     from: .zero, to: CGPoint(x: size.width, y: 0))
            if let pad = logo(22, .white) {
                pad.draw(at: CGPoint(x: bounds.midX - pad.size.width / 2, y: 26))
            }
            ctx.saveGState()
            ctx.translateBy(x: bounds.midX, y: bounds.midY)
            ctx.rotate(by: .pi / 2)
            draw(title, in: CGRect(x: -270, y: -bounds.width / 2, width: 540, height: bounds.width), size: 28)
            ctx.restoreGState()
            UIColor(white: 1, alpha: 0.75).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size.width, height: 7))
            ctx.fill(CGRect(x: 0, y: size.height - 7, width: size.width, height: 7))
        }
    }

    /// Spielkarte: schwarzes Gehäuse, roter Streifen, Titelbild als Aufkleber.
    static func card(_ icon: UIImage?, title: String) -> UIImage {
        let size = CGSize(width: 300, height: (300 * cardAspect).rounded())
        return canvas(size) { ctx, bounds in
            let body = UIBezierPath(roundedRect: bounds, byRoundingCorners: [.topLeft, .topRight], cornerRadii: CGSize(width: 24, height: 24))
            let base = UIBezierPath(roundedRect: bounds, cornerRadius: 12)
            ctx.saveGState()
            base.addClip()
            body.addClip()
            gradient(ctx, [UIColor(white: 0.23, alpha: 1), UIColor(white: 0.09, alpha: 1)], [0, 1], from: .zero, to: CGPoint(x: size.width * 0.4, y: size.height))
            // Griffrillen oben, Pfeil unten
            UIColor(white: 1, alpha: 0.10).setFill()
            for i in 0..<3 { UIBezierPath(roundedRect: CGRect(x: 100, y: 9 + CGFloat(i) * 7, width: 100, height: 3), cornerRadius: 1.5).fill() }
            let arrow = UIBezierPath()
            arrow.move(to: CGPoint(x: 134, y: size.height - 34))
            arrow.addLine(to: CGPoint(x: 166, y: size.height - 34))
            arrow.addLine(to: CGPoint(x: 150, y: size.height - 16))
            arrow.close()
            UIColor(white: 1, alpha: 0.16).setFill()
            arrow.fill()

            let label = CGRect(x: 20, y: 34, width: 260, height: size.height - 34 - 48)
            ctx.saveGState()
            UIBezierPath(roundedRect: label, cornerRadius: 12).addClip()
            red.setFill()
            ctx.fill(label)
            if let pad = logo(22, .white) {
                pad.draw(at: CGPoint(x: label.minX + 14, y: label.minY + 24 - pad.size.height / 2))
                draw("NSPiOS", in: CGRect(x: label.minX + 22 + pad.size.width, y: label.minY + 8, width: 96, height: 32), size: 22)
            }
            let art = CGRect(x: label.minX, y: label.minY + 48, width: label.width, height: label.height - 48)
            ctx.clip(to: art)
            if let icon {
                ctx.interpolationQuality = .high
                icon.draw(in: fill(icon.size, in: art))
            } else {
                gradient(ctx, [UIColor(red: 0.34, green: 0.28, blue: 0.75, alpha: 1), UIColor(red: 0.10, green: 0.45, blue: 0.70, alpha: 1)], [0, 1],
                         from: art.origin, to: CGPoint(x: art.maxX, y: art.maxY))
                draw(title, in: art.insetBy(dx: 14, dy: 14), size: 34, lines: 4)
            }
            ctx.restoreGState()
            gradient(ctx, [UIColor(white: 1, alpha: 0.14), UIColor(white: 1, alpha: 0.02), UIColor(white: 1, alpha: 0)], [0, 0.4, 0.41],
                     from: .zero, to: CGPoint(x: size.width, y: size.height))
            UIColor(white: 1, alpha: 0.22).setStroke()
            let rim = UIBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), cornerRadius: 20)
            rim.lineWidth = 2
            rim.stroke()
            ctx.restoreGState()
        }
    }

    /// Leeres Fach im Karten-Etui (grauer Schaumstoff mit Griffmulde links), für alle Fächer dasselbe Bild.
    static let slot: UIImage = {
        let size = CGSize(width: 340, height: 480)
        return canvas(size) { ctx, bounds in
            let hole = UIBezierPath(roundedRect: CGRect(x: 26, y: 14, width: 300, height: 452), cornerRadius: 26)
            let thumb = UIBezierPath(ovalIn: CGRect(x: 2, y: 170, width: 130, height: 140))
            for path in [thumb, hole] {
                UIColor(white: 0, alpha: 0.30).setFill()
                path.fill()
            }
            // Schatten oben, Licht unten: wirkt eingelassen
            for path in [thumb, hole] {
                ctx.saveGState()
                path.addClip()
                gradient(ctx, [UIColor(white: 0, alpha: 0.38), UIColor(white: 0, alpha: 0), UIColor(white: 1, alpha: 0.05)], [0, 0.14, 1],
                         from: CGPoint(x: 0, y: path.bounds.minY), to: CGPoint(x: 0, y: path.bounds.maxY))
                ctx.restoreGState()
            }
            UIColor(white: 1, alpha: 0.16).setStroke()
            hole.lineWidth = 2
            hole.stroke()
        }
    }()
}

// MARK: - Titelbilder in Listen (Pakete, Entpackt)

/// Kleines Titelbild zu einer Datei oder einem Ordner, falls es eins gibt.
enum CoverThumb {
    private final class Box { let image: UIImage?; init(_ image: UIImage?) { self.image = image } }
    nonisolated(unsafe) private static let cache = NSCache<NSString, Box>()

    private static func key(_ item: FileItem) -> NSString { "\(item.url.path)|\(item.size)" as NSString }

    static func cached(_ item: FileItem) -> UIImage? { cache.object(forKey: key(item))?.image }

    static func load(_ item: FileItem) async -> UIImage? {
        let key = key(item)
        if let hit = cache.object(forKey: key) { return hit.image }
        let image = await Task.detached(priority: .utility) { find(item) }.value
        cache.setObject(Box(image), forKey: key)
        return image
    }

    private static func find(_ item: FileItem) -> UIImage? {
        var sources: [URL] = []
        if item.isDirectory { sources = CoverArt.icons(in: item.url) }
        // Titel-ID im Namen ([0100…]): Titelbild des Spiels, wenn es schon in Games ist (Update und DLC zählen zum Spiel)
        if let range = item.name.range(of: "0100[0-9A-Fa-f]{12}", options: .regularExpression),
           let id = UInt64(item.name[range], radix: 16) {
            let update = id & ~UInt64(0xFFF), addOn = update &- 0x1000
            sources += [id, update, addOn].map { GameLibrary.iconURL(String(format: "%016llX", $0)) }
        }
        for url in sources {
            guard let image = CoverArt.image(url) else { continue }
            return image.preparingThumbnail(of: CGSize(width: 132, height: 132)) ?? image
        }
        return nil
    }
}

/// Bild aus dem Netz mit Zwischenspeicher und Wiederholung. AsyncImage bricht beim Scrollen ab und versucht es danach nie
/// wieder – Vorschaubilder blieben deshalb leer.
struct RemoteImage: View {
    let url: URL?
    @State private var image: UIImage?

    nonisolated(unsafe) private static let cache = NSCache<NSURL, UIImage>()

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").foregroundStyle(.tertiary)
            }
        }
        .task(id: url) {
            guard let url else { return }
            if let hit = Self.cache.object(forKey: url as NSURL) { image = hit; return }
            image = nil
            for attempt in 0..<4 {
                if attempt > 0 { try? await Task.sleep(for: .seconds(Double(attempt))) }
                if Task.isCancelled { return }
                guard let (data, response) = try? await URLSession.shared.data(from: url),
                      (response as? HTTPURLResponse).map({ $0.statusCode < 400 }) ?? true,
                      let full = UIImage(data: data) else { continue }
                let small = await full.byPreparingThumbnail(ofSize: CGSize(width: 260, height: 260 * full.size.height / max(full.size.width, 1))) ?? full
                Self.cache.setObject(small, forKey: url as NSURL)
                image = small
                return
            }
        }
    }
}
