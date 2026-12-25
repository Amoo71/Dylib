import SwiftUI

/// Opened case: the sheet with the information on the left, the cartridge with Play on the right.
struct OpenCaseView<MenuContent: View>: View {
    let game: GameEntry
    let art: GameArt?
    let facts: GameFacts
    let captured: Int
    let progress: String?
    let busy: Bool
    /// Where the closed case is right now (global coordinates); nil = from the middle
    let start: CGRect?
    let play: () -> Void
    let showLog: () -> Void
    let cancelBuild: () -> Void
    let closed: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open: Double = 0
    @State private var settled = false
    @State private var closing = false
    /// 0 = cartridge lies in the slot, 1 = lifted, 2 = clicked in (the game starts)
    @State private var lift = 0
    /// Also goes back if the system cancels the gesture (e.g. context menu)
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.35, bounce: 0.25))) private var drag: CGFloat = 0
    @State private var askCancel = false

    var body: some View {
        GeometryReader { geo in
            let page = Self.pageSize(in: geo.size)
            let middle = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.25))
                    .overlay { CoverGlow(tint: art?.tint, center: .center) }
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
                    .offset(y: drag)
                    .simultaneousGesture(swipe(from: middle.x))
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
        .sensoryFeedback(.impact(weight: .heavy), trigger: lift) { _, now in now == 2 }
        .confirmationDialog(L("Cancel this build?", "Bau abbrechen?"), isPresented: $askCancel, titleVisibility: .visible) {
            Button(L("Cancel build", "Bau abbrechen"), role: .destructive, action: cancelBuild)
            Button(L("Keep building", "Weiter bauen"), role: .cancel) {}
        }
    }

    /// Swipe the case down (or up) = close. Only to the right of the spine: on the left the finger scrolls the information sheet.
    private func swipe(from middle: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 14)
            .updating($drag) { value, drag, _ in
                guard settled, !closing, value.startLocation.x > middle, abs(value.translation.height) > abs(value.translation.width) else { return }
                drag = value.translation.height * 0.7
            }
            .onEnded { value in
                if settled, value.startLocation.x > middle, abs(value.translation.height) > abs(value.translation.width),
                   abs(value.predictedEndTranslation.height) > 170 {
                    close()
                }
            }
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

    /// Lift the cartridge, click it in, then the game starts.
    private func launch() {
        guard lift == 0 else { return }
        Task {
            if !reduceMotion {
                withAnimation(.spring(duration: 0.24, bounce: 0.1)) { lift = 1 }
                try? await Task.sleep(for: .milliseconds(210))
            }
            withAnimation(.spring(duration: 0.18, bounce: 0.35)) { lift = 2 }
            try? await Task.sleep(for: .milliseconds(170))
            play()
            try? await Task.sleep(for: .milliseconds(500))
            withAnimation(.spring(duration: 0.4)) { lift = 0 }
        }
    }

    // MARK: Structure

    /// Two pages side by side; the lid hangs on the spine in the middle.
    private func book(_ page: CGSize) -> some View {
        HStack(spacing: 0) {
            ZStack {
                if settled { infoPage(page) }   // open and at rest: without 3D so that scrolling and text are flawless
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
                    if let played = PlayTime.line(last: facts.lastPlayed, total: facts.playTime) {
                        Text(L("Played ", "Gespielt ") + played)
                    }
                    if let built = game.builtAt {
                        Text(L("Built ", "Gebaut ") + built.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: PlayTime.locale)))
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

    /// Right page: the slot with the cartridge. The whole cartridge is the button (play, cancel the build or logs).
    private func cardPage(_ page: CGSize) -> some View {
        let cardWidth = page.width * 0.72
        return VStack(spacing: page.height * 0.03) {
            ZStack {
                Image(uiImage: CoverArt.slot)
                    .resizable()
                    .frame(width: cardWidth * 340 / 284, height: cardWidth * 340 / 284 * 480 / 340)
                Button(action: act) { cartridge(cardWidth) }
                    .buttonStyle(CartridgePress())
                    .disabled(busy && !building)
                    .contentShape(.contextMenuPreview, .rect(cornerRadius: 14))
                    .contextMenu { menu() }
                    .accessibilityLabel(actionTitle)
                    .offset(x: cardWidth * 0.022)
            }
            Text(actionTitle)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(game.state == .failed ? Theme.danger : .secondary)
                .lineLimit(1)
                .accessibilityHidden(true)
        }
        .frame(width: page.width, height: page.height)
        .background { CasePlastic(spineOnRight: false) }
    }

    private func cartridge(_ width: CGFloat) -> some View {
        ZStack {
            if let art {
                Image(uiImage: art.card).resizable()
            } else {
                RoundedRectangle(cornerRadius: 12).fill(Color(white: 0.15))
            }
            CardFoil()
                .mask { if let art { Image(uiImage: art.card).resizable() } else { RoundedRectangle(cornerRadius: 12) } }
            // Middle of the title picture (45 % from the top, dimensions as in CoverArt.card) = almost exactly the middle of the cartridge
            actionMark(width * 0.36)
                .offset(y: width * 0.005)
                .scaleEffect(lift == 1 ? 1.12 : 1)
                .opacity(lift == 2 ? 0 : 1)
        }
        .frame(width: width, height: width * CoverArt.cardAspect)
        .contentShape(.rect)
        .shadow(color: .black.opacity(0.45), radius: lift == 1 ? 14 : 3, y: lift == 1 ? 12 : 2)
        .scaleEffect(lift == 1 ? 1.08 : lift == 2 ? 0.965 : 1)
        .offset(y: lift == 1 ? -width * 0.09 : 0)
        .brightness(lift == 2 ? 0.10 : 0)
    }

    @ViewBuilder
    private func actionMark(_ size: CGFloat) -> some View {
        if building {
            ZStack {
                Circle().fill(.black.opacity(0.55))
                ProgressView().controlSize(.large).tint(.white)
                Image(systemName: "xmark").font(.system(size: size * 0.20, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        } else {
            Image(systemName: game.state == .failed ? "doc.text.magnifyingglass" : "play.fill")
                .font(.system(size: size * 0.42, weight: .bold))
                .foregroundStyle(.white)
                .offset(x: game.state == .failed ? 0 : size * 0.035)   // a triangle otherwise looks shifted to the left
                .frame(width: size, height: size)
                .glassEffect(.regular.tint((game.state == .failed ? Theme.danger : Theme.accent).opacity(0.75)), in: .circle)
        }
    }

    private var building: Bool { game.state == .building || game.state == .buildingFinal }

    private var actionTitle: String {
        if building { return L("Cancel build", "Bau abbrechen") }
        return game.state == .failed ? L("Show logs", "Logs ansehen") : L("Play", "Spielen")
    }

    private func act() {
        if building { askCancel = true } else if game.state == .failed { showLog() } else { launch() }
    }
}

/// The cartridge gives way slightly when pressed.
private struct CartridgePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.spring(duration: 0.2, bounce: 0.3), value: configuration.isPressed)
    }
}

/// Soft light in the main colour of the title picture; changes gently with the game.
struct CoverGlow: View {
    let tint: Color?
    var center = UnitPoint(x: 0.5, y: 0.45)
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let color = tint ?? .clear
        GeometryReader { geo in
            RadialGradient(colors: [color.opacity(scheme == .light ? 0.42 : 0.50), color.opacity(0.14), color.opacity(0)],
                           center: center, startRadius: 0, endRadius: max(geo.size.width, geo.size.height) * 0.62)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.smooth(duration: 0.6), value: tint)
    }
}

/// Flight of the case: from its place in the carousel (closed, lying on the right half) to the middle.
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
        // Middle of the closed case = middle of the right page, that is, half a page to the right of the spine
        let x = (start.midX - page.width / 2 * scale) * (1 - p) + middle.x * p
        let y = start.midY * (1 - p) + middle.y * p
        content
            .scaleEffect(scale)
            .position(x: x, y: y)
    }
}

/// Lid that opens by 180° at its left edge: the cover outside, the information sheet inside.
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

/// Inside of the case: matt, translucent plastic with an edge, clips and a latch.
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
            // Shadow towards the spine
            LinearGradient(colors: [.black.opacity(light ? 0.16 : 0.40), .clear], startPoint: spineOnRight ? .trailing : .leading, endPoint: .center)
                .clipShape(shape)
            shape.strokeBorder(.white.opacity(light ? 0.9 : 0.28), lineWidth: 2)
            shape.inset(by: 5).strokeBorder(.white.opacity(light ? 0.5 : 0.09), lineWidth: 1)
            // Latch at the outer edge
            HStack {
                if !spineOnRight { Spacer() }
                Capsule().fill(.white.opacity(light ? 0.8 : 0.22)).frame(width: 4).frame(maxHeight: .infinity).padding(.vertical, 90)
                if spineOnRight { Spacer() }
            }
            .padding(.horizontal, 3)
        }
    }
}
