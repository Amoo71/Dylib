import SwiftUI

/// "Cartridges" view: all cartridges together in one case, grey slots, empty ones stay empty.
struct CardTray<MenuContent: View>: View {
    let games: [GameEntry]
    let art: [String: GameArt]
    let facts: [String: GameFacts]
    let captured: [String: Int]
    let width: CGFloat
    let opened: String?
    let tap: (GameEntry) -> Void
    @ViewBuilder let menu: (GameEntry) -> MenuContent

    private var columns: Int { max(3, min(8, Int((width - 56) / 116))) }
    /// At least four rows, otherwise the case looks empty; started rows are filled up
    private var slots: Int {
        let rows = max(4, (games.count + columns - 1) / columns)
        return rows * columns
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 12) {
            ForEach(games) { game in cell(game) }
            ForEach(games.count..<max(games.count, slots), id: \.self) { _ in
                VStack(spacing: 4) {
                    slot
                    Text(" ").font(.caption2)
                }
                .accessibilityHidden(true)
            }
        }
        .padding(14)
        .background { foam }
        .padding(9)
        .background { shell }
        .padding(.horizontal, 12)
    }

    private var slot: some View {
        Image(uiImage: CoverArt.slot).resizable().aspectRatio(340.0 / 480.0, contentMode: .fit)
    }

    private func cell(_ game: GameEntry) -> some View {
        VStack(spacing: 4) {
            Button { tap(game) } label: {
                slot
                    .overlay {
                        GeometryReader { geo in
                            // The cartridge sits in the slot (dimensions as in CoverArt.slot)
                            let w = geo.size.width * 284 / 340
                            if let art = art[game.titleID] {
                                Image(uiImage: art.card)
                                    .resizable()
                                    .frame(width: w, height: w * CoverArt.cardAspect)
                                    .overlay(alignment: .topTrailing) { badge(game) }
                                    .position(x: geo.size.width * 176 / 340, y: geo.size.height / 2)
                            }
                        }
                    }
            }
            .buttonStyle(CardPress())
            .opacity(opened == game.titleID ? 0.35 : 1)
            .contentShape(.contextMenuPreview, .rect(cornerRadius: 12))
            .contextMenu {
                menu(game)
            } preview: {
                CasePreview(game: game, art: art[game.titleID])
            }
            .accessibilityLabel(game.name)
            Text(game.name)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func badge(_ game: GameEntry) -> some View {
        switch game.state {
        case .building, .buildingFinal:
            ProgressView().controlSize(.small).tint(.white).padding(5).background(.black.opacity(0.65), in: .circle).padding(4)
        case .failed:
            dot("exclamationmark", Theme.danger)
        case .needsCapture:
            dot("camera.metering.center.weighted", .orange)
        case .ready:
            if let facts = facts[game.titleID], facts.shellOutdated || (game.builtShaders.map { (captured[game.titleID] ?? 0) > $0 } ?? false) {
                dot("sparkles", Theme.accent)
            }
        }
    }

    private func dot(_ icon: String, _ color: Color) -> some View {
        Image(systemName: icon)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 20, height: 20)
            .background(color, in: .circle)
            .padding(4)
    }

    private var foam: some View {
        RoundedRectangle(cornerRadius: 20)
            .fill(LinearGradient(colors: [Color(white: 0.50), Color(white: 0.38)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .strokeBorder(.white.opacity(0.18), lineWidth: 1)
    }

    private var shell: some View {
        RoundedRectangle(cornerRadius: 28)
            .fill(LinearGradient(colors: [Color(white: 0.20), Color(white: 0.07)], startPoint: .top, endPoint: .bottom))
            .strokeBorder(.white.opacity(0.14), lineWidth: 1)
            .shadow(color: .black.opacity(0.4), radius: 18, y: 10)
    }
}

/// A cartridge lifts slightly when tapped.
private struct CardPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 1.05 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.3), value: configuration.isPressed)
    }
}
