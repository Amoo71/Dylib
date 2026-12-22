import SwiftUI

/// Aufgeklappte Hülle: links das Blatt mit den Infos, rechts die Spielkarte mit Play.
struct OpenCaseView: View {
    let game: GameEntry
    let art: GameArt?
    let facts: GameFacts
    let captured: Int
    let progress: String?
    let busy: Bool
    /// Wo die geschlossene Hülle gerade liegt (globale Koordinaten); nil = aus der Mitte
    let start: CGRect?
    let play: () -> Void
    let showLog: () -> Void
    let cancelBuild: () -> Void
    let closed: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open: Double = 0
    @State private var settled = false
    @State private var closing = false
    @State private var launching = false

    var body: some View {
        GeometryReader { geo in
            let page = Self.pageSize(in: geo.size)
            let middle = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.25))
                    .opacity(open)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { close() }
                    .accessibilityLabel(L("Close case", "Hülle schließen"))
                    .accessibilityAddTraits(.isButton)

                book(page)
                    .modifier(CaseFlight(progress: reduceMotion ? 1 : open, page: page, middle: middle,
                                         start: startRect(in: geo, page: page, middle: middle)))
                    .opacity(reduceMotion ? open : 1)
            }
        }
        .onAppear {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.72, bounce: 0.10)) {
                open = 1
            } completion: {
                if !closing { settled = true }
            }
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: settled)
        .sensoryFeedback(.impact(weight: .heavy), trigger: launching) { _, now in now }
    }

    static func pageSize(in size: CGSize) -> CGSize {
        let width = min((size.width - 20) / 2, (size.height * 0.80) / CoverArt.aspect, 330)
        return CGSize(width: max(width, 60), height: max(width, 60) * CoverArt.aspect)
    }

    private func startRect(in geo: GeometryProxy, page: CGSize, middle: CGPoint) -> CGRect {
        guard let start else {
            return CGRect(x: middle.x - page.width / 2, y: middle.y - page.height / 2, width: page.width, height: page.height)
        }
        let origin = geo.frame(in: .global).origin
        return start.offsetBy(dx: -origin.x, dy: -origin.y)
    }

    private func close() {
        guard !closing else { return }
        closing = true
        settled = false
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0)) {
            open = 0
        } completion: {
            closed()
        }
    }

    private func launch() {
        guard !launching else { return }
        withAnimation(.spring(duration: 0.28, bounce: 0.2)) { launching = true }
        Task {
            try? await Task.sleep(for: .milliseconds(260))
            play()
            withAnimation(.spring(duration: 0.4)) { launching = false }
        }
    }

    // MARK: Aufbau

    /// Zwei Seiten nebeneinander; der Deckel hängt am Rücken in der Mitte.
    private func book(_ page: CGSize) -> some View {
        HStack(spacing: 0) {
            ZStack {
                if settled { infoPage(page) }   // offen und ruhig: ohne 3D, damit Scrollen und Text einwandfrei sind
            }
            .frame(width: page.width, height: page.height)
            ZStack {
                cardPage(page)
                if !settled {
                    HingedCover(progress: reduceMotion ? 1 : open, front: frontFace(page), inside: infoPage(page))
                        .allowsHitTesting(false)
                }
            }
            .frame(width: page.width, height: page.height)
        }
        .shadow(color: .black.opacity(0.35), radius: 24, y: 14)
    }

    @ViewBuilder
    private func frontFace(_ page: CGSize) -> some View {
        if let art {
            Image(uiImage: art.front).resizable().frame(width: page.width, height: page.height)
        } else {
            RoundedRectangle(cornerRadius: 8).fill(Theme.accent.gradient).frame(width: page.width, height: page.height)
        }
    }

    private func infoPage(_ page: CGSize) -> some View {
        let line = game.versionLine(dlc: facts.dlc)
        let hints = GameHint.all(game, facts, captured: captured)
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let icon = art?.icon {
                    Image(uiImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: page.width * 0.32)
                        .clipShape(.rect(cornerRadius: 10))
                }
                Text(game.name)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if !line.isEmpty {
                    Text(line).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                GameStatusView(game: game, captured: captured, progress: progress, prepared: facts.prepared, errorLines: 6)
                GameHintList(hints: hints)
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    if let built = game.builtAt {
                        Text(L("Built \(built.formatted(date: .abbreviated, time: .shortened))", "Gebaut \(built.formatted(date: .abbreviated, time: .shortened))"))
                    }
                    if let shaders = game.builtShaders, shaders > 0 {
                        Text("\(shaders) \(L("shaders", "Shader"))")
                    }
                    Text(game.titleID).monospaced()
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: page.width, height: page.height)
        .background { CasePlastic(spineOnRight: true) }
        .clipShape(CasePlastic.shape(spineOnRight: true))
    }

    private func cardPage(_ page: CGSize) -> some View {
        let cardWidth = page.width * 0.56
        return VStack(spacing: page.height * 0.045) {
            ZStack {
                Image(uiImage: CoverArt.slot)
                    .resizable()
                    .frame(width: cardWidth * 340 / 284, height: cardWidth * 340 / 284 * 480 / 340)
                if let art {
                    Image(uiImage: art.card)
                        .resizable()
                        .frame(width: cardWidth, height: cardWidth * CoverArt.cardAspect)
                        .offset(x: cardWidth * 0.022)
                        .shadow(color: .black.opacity(0.45), radius: launching ? 12 : 3, y: launching ? 10 : 2)
                        .scaleEffect(launching ? 1.12 : 1)
                        .offset(y: launching ? -page.height * 0.06 : 0)
                }
            }
            action
        }
        .frame(width: page.width, height: page.height)
        .background { CasePlastic(spineOnRight: false) }
    }

    @ViewBuilder
    private var action: some View {
        switch game.state {
        case .building, .buildingFinal:
            VStack(spacing: 8) {
                ProgressView()
                Button(L("Cancel build", "Bau abbrechen"), role: .destructive, action: cancelBuild)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
            }
        case .ready, .needsCapture:
            Button(action: launch) {
                Label(L("Play", "Spielen"), systemImage: "play.fill")
                    .font(.headline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.accent)
            .disabled(busy)
        case .failed:
            Button(action: showLog) {
                Label("Logs", systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.danger)
        }
    }
}

/// Flug der Hülle: von ihrem Platz im Karussell (geschlossen, liegt auf der rechten Buchhälfte) zur Mitte.
private struct CaseFlight: ViewModifier, Animatable {
    var progress: Double
    let page: CGSize
    let middle: CGPoint
    let start: CGRect

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = CGFloat(progress)
        let scale = (start.height / page.height) * (1 - p) + p
        // Mitte der geschlossenen Hülle = Mitte der rechten Seite, also eine halbe Seite rechts vom Buchrücken
        let x = (start.midX - page.width / 2 * scale) * (1 - p) + middle.x * p
        let y = start.midY * (1 - p) + middle.y * p
        content
            .scaleEffect(scale)
            .position(x: x, y: y)
    }
}

/// Deckel, der sich am linken Rand um 180° aufklappt: außen das Cover, innen das Info-Blatt.
private struct HingedCover<Front: View, Inside: View>: View, Animatable {
    var progress: Double
    let front: Front
    let inside: Inside

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        ZStack {
            front.opacity(progress < 0.5 ? 1 : 0)
            inside.scaleEffect(x: -1).opacity(progress < 0.5 ? 0 : 1)
        }
        .rotation3DEffect(.degrees(-180 * progress), axis: (x: 0, y: 1, z: 0), anchor: .leading, perspective: 0.35)
    }
}

/// Innenseite der Hülle: mattes, durchscheinendes Plastik mit Rand, Clips und Verschluss.
private struct CasePlastic: View {
    let spineOnRight: Bool
    @Environment(\.colorScheme) private var scheme

    static func shape(spineOnRight: Bool) -> UnevenRoundedRectangle {
        spineOnRight
            ? UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12, bottomTrailingRadius: 2, topTrailingRadius: 2)
            : UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: 2, bottomTrailingRadius: 12, topTrailingRadius: 12)
    }

    var body: some View {
        let shape = Self.shape(spineOnRight: spineOnRight)
        let light = scheme == .light
        ZStack {
            shape.fill(LinearGradient(colors: light ? [Color(white: 0.96), Color(white: 0.86)] : [Color(white: 0.27), Color(white: 0.17)],
                                      startPoint: spineOnRight ? .topLeading : .topTrailing, endPoint: spineOnRight ? .bottomTrailing : .bottomLeading))
            // Schatten zum Rücken hin
            LinearGradient(colors: [.black.opacity(light ? 0.16 : 0.40), .clear], startPoint: spineOnRight ? .trailing : .leading, endPoint: .center)
                .clipShape(shape)
            shape.strokeBorder(.white.opacity(light ? 0.9 : 0.28), lineWidth: 2)
            shape.inset(by: 5).strokeBorder(.white.opacity(light ? 0.5 : 0.09), lineWidth: 1)
            // Verschluss an der Außenkante
            HStack {
                if !spineOnRight { Spacer() }
                Capsule().fill(.white.opacity(light ? 0.8 : 0.22)).frame(width: 4).frame(maxHeight: .infinity).padding(.vertical, 90)
                if spineOnRight { Spacer() }
            }
            .padding(.horizontal, 3)
        }
    }
}
