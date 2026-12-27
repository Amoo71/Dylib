import SwiftUI
import PhotosUI

/// Three views of the same games
enum GamesLayout: String, CaseIterable, Identifiable {
    case cases, cards, list
    static let key = "gamesLayout"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .cases: return L("3D cases", "3D-Hüllen")
        case .cards: return L("Card case", "Karten-Etui")
        case .list: return L("List", "Liste")
        }
    }

    var icon: String {
        switch self {
        case .cases: return "square.stack.3d.down.right.fill"
        case .cards: return "square.grid.3x3.fill"
        case .list: return "list.bullet"
        }
    }
}

/// Everything that opens as a sheet in the Games tab
private enum GameSheet: Identifiable {
    case add, recomp
    case mods(GameEntry), otherFiles(GameEntry), settings(GameEntry), log(GameEntry), installUpdate(GameEntry), tv(GameEntry)

    var id: String {
        switch self {
        case .add: return "add"
        case .recomp: return "recomp"
        case .mods(let g): return "mods-\(g.titleID)"
        case .otherFiles(let g): return "files-\(g.titleID)"
        case .settings(let g): return "settings-\(g.titleID)"
        case .log(let g): return "log-\(g.titleID)"
        case .installUpdate(let g): return "update-\(g.titleID)"
        case .tv(let g): return "tv-\(g.titleID)"
        }
    }
}

/// "Games" tab: start and manage built games, settings per game.
struct GamesView: View {
    @EnvironmentObject private var store: FileStore
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var builder = GameBuilder.shared
    @ObservedObject private var artStore = ArtStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(GamesLayout.key) private var layoutRaw = GamesLayout.cases.rawValue

    @State private var facts: [String: GameFacts] = [:]
    @State private var sheet: GameSheet?
    @State private var deleteFor: GameEntry?
    @State private var coverFor: GameEntry?
    @State private var pickingCover = false
    @State private var pickedCover: PhotosPickerItem?
    @State private var centered: String?
    /// Case that is opening right now (turns to the front) or is open
    @State private var opening: String?
    @State private var opened: String?
    @State private var openFrom: CGRect?
    @State private var carouselFrame: CGRect = .zero

    private var layout: GamesLayout { GamesLayout(rawValue: layoutRaw) ?? .cases }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 14) {
                        if !LiveContainer.isAvailable { liveContainerNotice }
                        if !library.games.isEmpty { content(geo.size) }
                    }
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
            }
            .background {
                AmbientBackground().overlay {
                    if layout == .cases, let game = centeredGame { CoverGlow(tint: artStore.art[game.titleID]?.tint) }
                }
            }
            .overlay {
                if library.games.isEmpty {
                    EmptyState(icon: "gamecontroller", title: L("No games yet", "Noch keine Spiele")) {
                        Button { sheet = .add } label: {
                            Label(L("Add game", "Spiel hinzufügen"), systemImage: "plus")
                                .padding(.horizontal, 8)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                    }
                }
            }
            .navigationTitle("Games")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    NavigationLink {
                        SupportedGamesView()
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                    }
                    .accessibilityLabel(L("Game profiles", "Spielprofile"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker(L("View", "Ansicht"), selection: $layoutRaw.animation(.smooth)) {
                            ForEach(GamesLayout.allCases) { Label($0.title, systemImage: $0.icon).tag($0.rawValue) }
                        }
                    } label: {
                        Image(systemName: layout.icon)
                    }
                    .accessibilityLabel(L("View", "Ansicht"))
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { sheet = .add } label: { Image(systemName: "plus") }
                        .disabled(builder.running)
                }
            }
            .refreshable {
                await library.refresh()
                await reloadFacts()
            }
            .task { await library.refresh() }
            .task(id: library.games) { await reloadFacts() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await reloadFacts() } }   // back from LiveContainer: is the game signed now?
            }
            .onChange(of: library.message) { _, text in
                if let text { store.toast = text; library.message = nil }
            }
            .jobInset()
        }
        .overlay { openCase }
        .sheet(item: $sheet) { sheetContent($0) }
        .confirmationDialog(L("Delete game?", "Spiel löschen?"),
                            isPresented: Binding(get: { deleteFor != nil }, set: { if !$0 { deleteFor = nil } }),
                            titleVisibility: .visible, presenting: deleteFor) { game in
            Button(L("Delete, keep saves", "Löschen, Spielstände behalten"), role: .destructive) {
                library.delete(game, keepSaves: true)
            }
            Button(L("Delete everything", "Alles löschen"), role: .destructive) {
                library.delete(game, keepSaves: false)
            }
        }
        .photosPicker(isPresented: $pickingCover, selection: $pickedCover, matching: .images)
        .onChange(of: pickedCover) { _, item in
            guard let item, let game = coverFor else { return }
            coverFor = nil
            pickedCover = nil
            Task {
                let data = try? await item.loadTransferable(type: Data.self)
                if let data, CoverArt.saveCover(data, for: game.titleID) {
                    await artStore.load(library.games)
                } else {
                    library.errorMessage = L("This picture could not be read.", "Dieses Bild konnte nicht gelesen werden.")
                }
            }
        }
        .alert(L("Error", "Fehler"),
               isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(library.errorMessage ?? "")
        }
        .alert(L("Build once", "Einmal bauen"),
               isPresented: Binding(get: { library.fps60Rebuild != nil }, set: { if !$0 { library.fps60Rebuild = nil } }),
               presenting: library.fps60Rebuild) { request in
            Button(L("Build now", "Jetzt bauen")) {
                let tid = request.game.titleID
                Task { if let game = library.game(tid) { await library.rebuild(game, recapture: false) } }
            }
            Button(L("Later", "Später"), role: .cancel) {}
        } message: { request in
            Text(request.on
                 ? L("60 fps for \(request.game.name) changes the game's code. It works after one build – shaders already translated are kept.",
                     "60 fps für \(request.game.name) ändert den Code des Spiels. Es wirkt nach einmal Bauen – schon übersetzte Shader bleiben.")
                 : L("To take the 60 fps change out of \(request.game.name) again, build it once.",
                     "Damit die 60-fps-Änderung wieder aus \(request.game.name) verschwindet, einmal bauen."))
        }
        #if targetEnvironment(simulator)
        .task { await demoOpen() }
        #endif
    }

    // MARK: Content

    private var liveContainerNotice: some View {
        Label(L("Games run inside LiveContainer – install NSPiOS there.",
                "Spiele laufen in LiveContainer – installiere NSPiOS dort."),
              systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(radius: 20)
            .padding(.horizontal, 16)
    }

    @ViewBuilder
    private func content(_ size: CGSize) -> some View {
        switch layout {
        case .cases:
            let height = max(150, min(size.height * 0.66, size.width * 0.60 * CoverArt.aspect, 620))
            VStack(spacing: 24) {
                CaseCarousel(games: library.games, art: artStore.art,
                             caseSize: CGSize(width: height / CoverArt.aspect, height: height), width: size.width,
                             centered: $centered, opened: opened, opening: opening, tap: open) { menu(for: $0) }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { carouselFrame = $0 }
                if let game = centeredGame { caption(game) }
            }
            .padding(.top, 10)
        case .cards:
            CardTray(games: library.games, art: artStore.art, facts: facts, captured: library.captured, width: size.width,
                     opened: opened, tap: open) { menu(for: $0) }
        case .list:
            LazyVStack(spacing: 12) {
                ForEach(library.games) { game in
                    GameRow(game: game, icon: artStore.art[game.titleID]?.icon, facts: facts(game),
                            captured: captured(game), live: live(game))
                        .onTapGesture { tap(game) }
                        .contextMenu { menu(for: game) }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var centeredGame: GameEntry? { centered.flatMap { library.game($0) } ?? library.games.first }

    /// Name and state of the case in the middle
    private func caption(_ game: GameEntry) -> some View {
        let hints = GameHint.all(game, facts(game), captured: captured(game))
        return VStack(spacing: 8) {
            Text(game.name)
                .font(.title2.weight(.bold))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .contentTransition(.opacity)
            GameStatusView(game: game, captured: captured(game), live: live(game), prepared: facts(game).prepared)
                .frame(maxWidth: 260)
            if let played = PlayTime.line(last: facts(game).lastPlayed, total: facts(game).playTime) {
                Label(played, systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !hints.isEmpty {
                Label(L("\(hints.count) note(s) – tap to open", "\(hints.count) Hinweis\(hints.count == 1 ? "" : "e") – antippen zum Öffnen"), systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if library.games.count > 1, library.games.count <= 14 {
                HStack(spacing: 6) {
                    ForEach(library.games) { item in
                        Capsule()
                            .fill(item.id == game.id ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.2)))
                            .frame(width: item.id == game.id ? 18 : 6, height: 6)
                    }
                }
                .padding(.top, 4)
                .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 24)
        .animation(.smooth(duration: 0.25), value: game.id)
    }

    // MARK: Opening a case

    private func open(_ game: GameEntry) {
        guard opened == nil, opening == nil else { return }
        opening = game.titleID
        Task {
            if layout == .cases {
                if centeredGame?.titleID != game.titleID {
                    withAnimation(.smooth(duration: 0.35)) { centered = game.titleID }
                    try? await Task.sleep(for: .milliseconds(360))
                } else {
                    try? await Task.sleep(for: .milliseconds(200))   // turns flat to the front
                }
                let width = carouselFrame.height / CoverArt.aspect
                openFrom = carouselFrame.height > 10
                    ? CGRect(x: carouselFrame.midX - width / 2, y: carouselFrame.minY, width: width, height: carouselFrame.height) : nil
            } else {
                openFrom = nil
            }
            opened = game.titleID
        }
    }

    @ViewBuilder
    private var openCase: some View {
        if let id = opened {
            if let game = library.game(id) {
                OpenCaseView(game: game, art: artStore.art[id], facts: facts(game), captured: captured(game),
                             live: live(game), busy: isBuilding(game), start: openFrom,
                             play: { library.launch(library.game(id) ?? game) },
                             showLog: { sheet = game.isRecomp ? .recomp : .log(game) },
                             cancelBuild: { library.cancelBuild(game) },
                             closed: { opened = nil; opening = nil }) { menu(for: game) }
                    .id(id)
            } else {
                Color.clear.onAppear { opened = nil; opening = nil }   // deleted in the meantime
            }
        }
    }

    // MARK: Data

    private func facts(_ game: GameEntry) -> GameFacts { facts[game.titleID] ?? GameFacts() }
    private func captured(_ game: GameEntry) -> Int { library.captured[game.titleID] ?? 0 }
    private func live(_ game: GameEntry) -> Bool { builder.running && isBuilding(game) }

    private func reloadFacts() async {
        let games = library.games
        let fresh = await Task.detached(priority: .userInitiated) {
            Dictionary(games.map { ($0.titleID, GameFacts.collect($0)) }, uniquingKeysWith: { first, _ in first })
        }.value
        if fresh != facts { facts = fresh }
        // The first time, the game played last is at the front
        if centered == nil, let last = fresh.filter({ $0.value.lastPlayed != nil }).max(by: { $0.value.lastPlayed! < $1.value.lastPlayed! }) {
            centered = last.key
        }
        await artStore.load(games)
    }

    private func isBuilding(_ game: GameEntry) -> Bool {
        game.state == .building || game.state == .buildingFinal || builder.currentTitle == game.titleID
    }

    private func tap(_ game: GameEntry) {
        switch game.state {
        case .ready, .needsCapture: library.launch(game)
        case .failed: sheet = game.isRecomp ? .recomp : .log(game)
        case .building, .buildingFinal: break
        }
    }

    private func menu(for game: GameEntry) -> some View {
        GameMenu(game: game, building: isBuilding(game), sheet: $sheet, deleteFor: $deleteFor) {
            coverFor = game
            pickingCover = true
        }
    }

    @ViewBuilder
    private func sheetContent(_ item: GameSheet) -> some View {
        switch item {
        case .add:
            GamePicker(folder: store.extractedDir, recomp: { sheet = .recomp }) { program in Task { await library.add(program) } }
                .presentationDetents([.medium, .large])
        case .recomp:
            RecompSheet().presentationDetents([.large])
        case .mods(let game):
            ModsSheet(game: game).presentationDetents([.medium, .large])
        case .otherFiles(let game):
            GamePicker(folder: store.extractedDir, only: game.titleID, title: L("Use other files", "Andere Dateien verwenden")) { program in
                Task { await library.update(game, with: program) }
            }
            .presentationDetents([.medium])
        case .settings(let game):
            GameSettingsSheet(game: game).presentationDetents([.large])
        case .log(let game):
            GameLogSheet(game: game)
        case .installUpdate(let game):
            InstallUpdateSheet(game: game).presentationDetents([.medium, .large])
        case .tv(let game):
            TVPlaySheet(game: game).presentationDetents([.large])
        }
    }

    #if targetEnvironment(simulator)
    /// Only for simulator screenshots (scripts/ui_shots.sh): `-demoOpen YES` opens the first case.
    private func demoOpen() async {
        if let name = UserDefaults.standard.string(forKey: "demoSheet") {
            try? await Task.sleep(for: .seconds(2))
            if name == "recomp" { sheet = .recomp } else if let game = library.games.first { sheet = name == "log" ? .log(game) : .settings(game) }
            return
        }
        if UserDefaults.standard.bool(forKey: "demoBuild") {   // UITests/MenuTests.swift
            let id = UserDefaults.standard.string(forKey: "demoBuilding")
            Task { await builder.demoBuild(id) }
            try? await Task.sleep(for: .seconds(1))   // the build runs: the library does not take the state for an interrupted build
            if let id, var game = library.game(id) { game.state = .buildingFinal; library.store(game) }
        }
        guard UserDefaults.standard.bool(forKey: "demoOpen") else { return }
        try? await Task.sleep(for: .seconds(4))
        if let game = UserDefaults.standard.string(forKey: "demoGame").flatMap({ library.game($0) }) ?? centeredGame { open(game) }
    }
    #endif
}

// MARK: - All options (hold a case, cartridge or row)

/// A view of its own: its content is only created when the menu opens, not on every redraw of the game view.
private struct GameMenu: View {
    let game: GameEntry
    let building: Bool
    @Binding var sheet: GameSheet?
    @Binding var deleteFor: GameEntry?
    let pickCover: () -> Void

    var body: some View {
        let library = GameLibrary.shared
        let running = GameBuilder.shared.running
        let fresh = library.newShaders(game)
        if game.isRecomp { recompMenu } else {
        // Only what can be used right now; the rarer entries are in "More", so that the menu fits next to the cartridge
        Section {
            if !building, library.installedApp(game) != nil {
                Button { library.launch(game) } label: { Label(L("Play", "Spielen"), systemImage: "play.fill") }
                Button { sheet = .tv(game) } label: { Label(L("Play on TV (AirPlay)", "Auf TV spielen (AirPlay)"), systemImage: "airplayvideo") }
            }
            Button { sheet = .settings(game) } label: { Label(L("Settings", "Einstellungen"), systemImage: "slider.horizontal.3") }
            Button { sheet = .mods(game) } label: { Label("Mods", systemImage: "puzzlepiece.extension") }
        }
        Section {
            if !running, !building {
                if game.state == .needsCapture, (library.captured[game.titleID] ?? 0) > 0 {
                    Button { Task { await library.buildAndInstall(game, final: true) } } label: {
                        Label(L("Finish with captured shaders", "Mit aufgenommenen Shadern fertigstellen"), systemImage: "checkmark.seal")
                    }
                }
                if game.state == .ready, fresh > 0 || library.shellOutdated(game) {
                    Button { Task { await library.buildAndInstall(game, final: true) } } label: {
                        if fresh > 0 {
                            Label(L("Update shaders (+\(fresh))", "Shader aktualisieren (+\(fresh))"),
                                  systemImage: "sparkles")
                        } else {
                            Label(L("Update game shell", "Spiel-Shell aktualisieren"), systemImage: "sparkles")
                        }
                    }
                }
                Button { Task { await library.rebuild(game, recapture: false) } } label: {
                    Label(L("Rebuild", "Neu bauen"), systemImage: "arrow.triangle.2.circlepath")
                }
                if JIT.gameNeedsJIT(game), !JIT.enabled {
                    Button { JIT.request(rebuild: game.titleID) } label: {
                        Label(L("Enable JIT (StikDebug) & rebuild", "JIT aktivieren (StikDebug) & neu bauen"), systemImage: "bolt.fill")
                    }
                }
            }
            if building { covers } else { Menu { more } label: { Label(L("More", "Mehr"), systemImage: "ellipsis.circle") } }
            Button { sheet = .log(game) } label: { Label(L("Logs", "Logs"), systemImage: "doc.text.magnifyingglass") }
        }
        Section {
            if building {
                Button(role: .destructive) { library.cancelBuild(game) } label: {
                    Label(L("Cancel build", "Bau abbrechen"), systemImage: "xmark.circle")
                }
            } else {
                Button(role: .destructive) { deleteFor = game } label: { Label(L("Delete", "Löschen"), systemImage: "trash") }
            }
        }
        }
    }

    /// The game has its own settings page at its start
    @ViewBuilder
    private var recompMenu: some View {
        Section {
            if game.state == .ready {
                Button { GameLibrary.shared.launch(game) } label: { Label(L("Play", "Spielen"), systemImage: "play.fill") }
            }
            Button { sheet = .recomp } label: { Label(L("Game files", "Spieldateien"), systemImage: "externaldrive") }
            covers
            Button { sheet = .log(game) } label: { Label(L("Logs", "Logs"), systemImage: "doc.text.magnifyingglass") }
        }
        Section {
            Button(role: .destructive) { deleteFor = game } label: { Label(L("Delete", "Löschen"), systemImage: "trash") }
        }
    }

    @ViewBuilder
    private var more: some View {
        let library = GameLibrary.shared
        if library.installedApp(game) != nil {
            Button { library.reloadShaders(game) } label: {
                Label(L("Reload shaders", "Shader neu laden"), systemImage: "arrow.clockwise.circle")
            }
        }
        if !GameBuilder.shared.running {
            if game.program.needsCapture {
                Button { Task { await library.rebuild(game, recapture: true) } } label: {
                    Label(L("Capture shaders again", "Shader neu aufnehmen"), systemImage: "camera.metering.center.weighted")
                }
            }
            Button { sheet = .installUpdate(game) } label: {
                Label(L("Install update…", "Update installieren …"), systemImage: "arrow.down.app")
            }
            Button { sheet = .otherFiles(game) } label: {
                Label(L("Other files", "Andere Dateien"), systemImage: "square.and.arrow.down.on.square")
            }
        }
        covers
    }

    @ViewBuilder
    private var covers: some View {
        Button(action: pickCover) { Label(L("Own cover…", "Eigenes Cover …"), systemImage: "photo.on.rectangle") }
        if FileManager.default.fileExists(atPath: CoverArt.coverURL(game.titleID).path) {
            Button {
                _ = CoverArt.saveCover(nil, for: game.titleID)
                Task { await ArtStore.shared.load(GameLibrary.shared.games) }
            } label: {
                Label(L("Original cover", "Original-Cover"), systemImage: "arrow.uturn.backward")
            }
        }
    }
}

// MARK: - "List" view

private struct GameRow: View {
    let game: GameEntry
    let icon: UIImage?
    let facts: GameFacts
    let captured: Int
    let live: Bool

    var body: some View {
        HStack(spacing: 14) {
            cover
                .frame(width: 64, height: 64)
                .clipShape(.rect(cornerRadius: 15, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(game.name).font(.headline).lineLimit(2)
                let line = game.versionLine(dlc: facts.dlc)
                if !line.isEmpty {
                    Text(line).font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
                GameStatusView(game: game, captured: captured, live: live, prepared: facts.prepared)
                GameHintList(hints: GameHint.all(game, facts, captured: captured))
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(14)
        .glassCard(radius: 24)
        .contentShape(.rect)
    }

    @ViewBuilder
    private var cover: some View {
        if let icon {
            Image(uiImage: icon).resizable().scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Theme.violet, Theme.accent], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "gamecontroller.fill").font(.title).foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var trailing: some View {
        switch game.state {
        case .building, .buildingFinal:
            ProgressView()
        case .ready, .needsCapture:
            Image(systemName: "play.fill")
                .font(.title3)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(Theme.accent.gradient, in: .circle)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }
}

// MARK: - Adding

/// Looks for the unpacked games in the background and shows them for selection.
private struct GamePicker: View {
    let folder: URL
    var only: String?
    var title: String = L("Add game", "Spiel hinzufügen")
    var recomp: (() -> Void)?
    let onPick: (GameProgram) -> Void
    @State private var programs: [GameProgram]?

    var body: some View {
        if let programs {
            AddGameSheet(programs: programs, title: title, recomp: recomp, onPick: onPick)
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .task {
                    let folder = folder, only = only
                    programs = await Task.detached(priority: .userInitiated) {
                        GameLibrary.availablePrograms(in: folder).filter { only == nil || $0.titleID == only }
                    }.value
                }
        }
    }
}


struct AddGameSheet: View {
    let programs: [GameProgram]
    var title: String = L("Add game", "Spiel hinzufügen")
    /// Opens the page of the Xbox 360 game
    var recomp: (() -> Void)?
    let onPick: (GameProgram) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if programs.isEmpty {
                    Text(L("No extracted game found. Extract an NSP/XCI with your prod.keys (RomFS & ExeFS) first.",
                           "Kein entpacktes Spiel gefunden. Entpacke zuerst eine NSP/XCI mit deinen prod.keys (RomFS & ExeFS)."))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Theme.rowBackground)
                }
                ForEach(programs) { program in
                    Button {
                        onPick(program)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: program.isSupported ? "gamecontroller.fill" : "nosign")
                                .foregroundStyle(program.isSupported ? Theme.accent : .secondary)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(program.name).font(.body.weight(.medium))
                                Text(program.unsupportedReason
                                     ?? "\(program.titleID) · \(program.exefs.deletingLastPathComponent().lastPathComponent)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(program.isSupported ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                                if program.isSupported, program.isExperimental {
                                    Label(L("Experimental: no nxnative profile – NSPiOS guesses one from the game files. May run, may not.",
                                            "Experimentell: kein nxnative-Profil – NSPiOS errät eins aus den Spieldateien. Kann laufen, muss nicht."),
                                          systemImage: "flask.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                                if program.isSupported, let hint = program.versionHint {
                                    Label(hint, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .disabled(!program.isSupported)
                    .listRowBackground(Theme.rowBackground)
                }
                if let recomp {
                    Section("Xbox 360") {
                        Button(action: recomp) {
                            Label(MCLA.name, systemImage: "car.side.fill")
                        }
                        .listRowBackground(Theme.rowBackground)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
    }
}

// MARK: - Settings per game (Documents/env.txt)

struct GameSettingsSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    /// Best way to 60 fps for this game's version; nil = still searching
    @State private var fpsPlan: FPS60.Plan?
    @State private var fps60 = false
    @State private var fps60Before = false

    private struct Choice: Hashable {
        let value: String
        let label: String
    }

    private struct Option: Identifiable {
        let key: String
        let title: String
        let icon: String
        let pairs: [(String, String)]   // (value, label)
        var id: String { key }
        var choices: [Choice] { pairs.map { Choice(value: $0.0, label: $0.1) } }
    }

    private struct Group: Identifiable {
        let title: String
        let footer: String
        let options: [Option]
        var id: String { title }
    }

    /// Ready-made combinations (nxnative v59, settings.tsv): empty = the game's default.
    private struct Preset: Identifiable {
        let title: String
        let subtitle: String
        let icon: String
        let values: [String: String]
        var id: String { title }
    }

    private static let performanceKeys = ["DM_OPMODE", "DM_SCREEN_ASPECT", "DM_FPS_TARGET", "DM_VARIABLE_STEP", "DM_FRAMEGEN", "DM_DYNAMIC_RESOLUTION", "DM_RENDER_SCALE",
                                          "DM_PRESENT_UPSCALE", "DM_UPSCALER", "DM_DISPLAY_RES", "DM_UE_TEXTURE_POOL", "DM_PRESENT_SNAP", "DM_FPS_HOLD",
                                          "DM_NVN_ENC_THREAD", "DM_PSO_MTL4", "DM_PSO_PREBUILD", "DM_PSO_WARM_MAX", "DM_NVN_BARRIER",
                                          "DM_FRAMEGEN_SCALE"]

    private var presets: [Preset] {
        [
            Preset(title: L("Max FPS (heavy games)", "Max. FPS (schwere Spiele)"),
                   subtitle: L("Handheld resolution, 60 fps with variable step, dynamic & 75 % resolution, MetalFX, frame buffering",
                               "Handheld-Auflösung, 60 fps mit variabler Bildrate, dynamischer & 75 %-Auflösung, MetalFX, Bildpuffer"),
                   icon: "hare.fill",
                   values: ["DM_OPMODE": "0", "DM_SCREEN_ASPECT": "0",
                            "DM_FPS_TARGET": "60", "DM_VARIABLE_STEP": "1", "DM_DYNAMIC_RESOLUTION": "1", "DM_RENDER_SCALE": "0.75",
                            "DM_PRESENT_UPSCALE": "metalfx", "DM_PRESENT_SNAP": "1", "DM_FPS_HOLD": "off", "DM_NVN_ENC_THREAD": "1",
                            "DM_PSO_MTL4": "1", "DM_PSO_PREBUILD": "1", "DM_DISPLAY_RES": "720", "DM_UE_TEXTURE_POOL": "1000"]),
            Preset(title: L("Smooth & cool", "Flüssig & kühl"),
                   subtitle: L("30 fps + frame generation (shows 60), 75 % resolution – less heat",
                               "30 fps + Frame-Generierung (zeigt 60), 75 % Auflösung – weniger Hitze"),
                   icon: "leaf.fill",
                   values: ["DM_FPS_TARGET": "30", "DM_FRAMEGEN": "1", "DM_FRAMEGEN_SCALE": "0.75", "DM_RENDER_SCALE": "0.75",
                            "DM_DYNAMIC_RESOLUTION": "1", "DM_PRESENT_UPSCALE": "metalfx", "DM_NVN_ENC_THREAD": "1"]),
            Preset(title: L("Quality", "Qualität"),
                   subtitle: L("Docked, full resolution, sharper textures, the game's own frame rate", "Docked, volle Auflösung, schärfere Texturen, Bildrate des Spiels"),
                   icon: "sparkles",
                   values: ["DM_OPMODE": "1", "DM_RENDER_SCALE": "1.0", "DM_DYNAMIC_RESOLUTION": "0", "DM_PRESENT_UPSCALE": "off", "DM_UE_TEXTURE_POOL": "1000"]),
            Preset(title: L("Tested defaults", "Getestete Standardwerte"),
                   subtitle: L("Removes all performance changes", "Entfernt alle Leistungs-Änderungen"),
                   icon: "arrow.uturn.backward", values: [:]),
        ]
    }

    private var groups: [Group] {
        let on = L("On", "An"), off = L("Off", "Aus")
        return [
            Group(title: L("Frame rate", "Bildrate"),
                  footer: L("Variable frame rate lets heavy scenes run between 30 and 60 fps. Frame generation shows 60 pictures while the game draws 30 (only with 30 fps). Options a game does not support are ignored.",
                            "Variable Bildrate lässt schwere Szenen zwischen 30 und 60 fps laufen. Frame-Generierung zeigt 60 Bilder, während das Spiel 30 zeichnet (nur mit 30 fps). Was ein Spiel nicht kann, wird ignoriert."),
                  options: [
                Option(key: "DM_FPS_TARGET", title: L("Frame rate", "Bildrate"), icon: "speedometer",
                       pairs: [("30", "30 fps"), ("40", "40 fps"), ("60", "60 fps"), ("120", "120 fps")]),
                Option(key: "DM_VARIABLE_STEP", title: L("Variable frame rate", "Variable Bildrate"), icon: "waveform.path.ecg",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_FRAMEGEN", title: L("Frame generation", "Frame-Generierung"), icon: "square.stack.3d.forward.dottedline",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_FRAMEGEN_SCALE", title: L("Frame generation size", "Größe Frame-Generierung"), icon: "arrow.down.right.and.arrow.up.left",
                       pairs: [("0.5", "50 %"), ("0.75", "75 %"), ("1.0", "100 %")]),
                Option(key: "DM_FPS_HOLD", title: L("Hold frames when late", "Bilder bei Verspätung halten"), icon: "pause.circle",
                       pairs: [("on", on), ("off", off)]),
            ]),
            Group(title: L("Resolution", "Auflösung"),
                  footer: L("Lower render scale = more fps, higher = sharper (Unreal Engine games and games with a render-scale fix; others keep their size). Texture memory: more of it keeps textures sharp in Unreal Engine games. With dynamic resolution on, the game stays between the render scale and 100 %. MetalFX upscales the picture back to full size. Handheld renders fewer pixels than Docked.",
                            "Niedrigere Renderskala = mehr fps, höhere = schärfer (Unreal-Engine-Spiele und Spiele mit Renderskala-Fix; andere behalten ihre Größe). Texturspeicher: mehr davon hält Texturen in Unreal-Engine-Spielen scharf. Mit dynamischer Auflösung bleibt das Spiel zwischen Renderskala und 100 %. MetalFX skaliert das Bild wieder auf volle Größe. Handheld rendert weniger Pixel als Docked."),
                  options: [
                Option(key: "DM_OPMODE", title: L("Console mode", "Konsolenmodus"), icon: "tv",
                       pairs: [("1", "Docked"), ("0", L("Handheld (faster)", "Handheld (schneller)"))]),
                Option(key: "DM_RENDER_SCALE", title: L("Render scale", "Renderskala"), icon: "aspectratio",
                       pairs: [("0.5", "50 %"), ("0.6", "60 %"), ("0.65", "65 %"), ("0.7", "70 %"), ("0.75", "75 %"), ("0.85", "85 %"), ("0.9", "90 %"), ("1.0", "100 %")]),
                Option(key: "DM_DYNAMIC_RESOLUTION", title: L("Dynamic resolution", "Dynamische Auflösung"), icon: "arrow.up.and.down.and.arrow.left.and.right",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_DISPLAY_RES", title: L("Docked resolution (Switch 2 games)", "Docked-Auflösung (Switch-2-Spiele)"), icon: "display",
                       pairs: [("auto", L("Automatic", "Automatisch")), ("720", "720p"), ("1080", "1080p"), ("1440", "1440p"), ("2160", "4K")]),
                Option(key: "DM_UE_TEXTURE_POOL", title: L("Texture memory (Unreal Engine)", "Texturspeicher (Unreal Engine)"), icon: "photo.stack",
                       pairs: [("600", "600 MB"), ("1000", L("1000 MB (sharper)", "1000 MB (schärfer)")), ("1500", "1500 MB")]),
                Option(key: "DM_PRESENT_UPSCALE", title: L("Upscaling", "Hochskalieren"), icon: "wand.and.stars",
                       pairs: [("off", "Standard"), ("metalfx", "MetalFX")]),
                Option(key: "DM_UPSCALER", title: L("Game's upscaler", "Upscaler des Spiels"), icon: "wand.and.rays",
                       pairs: [("game", L("Game's own", "Eigener des Spiels")), ("metalfx", "MetalFX")]),
                Option(key: "DM_SCREEN_ASPECT", title: L("Picture shape", "Bildform"), icon: "rectangle.expand.vertical",
                       pairs: [("0", L("16:9 (Switch, faster)", "16:9 (Switch, schneller)")), ("auto", L("Match screen", "Wie Bildschirm"))]),
            ]),
            Group(title: L("Performance", "Leistung"),
                  footer: L("Frame buffering adds up to one frame of latency but keeps the GPU busy. Relaxed GPU barriers saves GPU time and is on by default with the current game shell; turn it off if objects flicker.",
                            "Bildpuffer kostet bis zu ein Bild Verzögerung, hält aber die GPU ausgelastet. Lockere GPU-Barrieren spart GPU-Zeit und ist mit der aktuellen Spiel-Shell von selbst an; ausschalten, wenn Objekte flackern."),
                  options: [
                Option(key: "DM_PRESENT_SNAP", title: L("Frame buffering", "Bildpuffer"), icon: "square.stack",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_NVN_ENC_THREAD", title: L("Encode thread", "Eigener Encode-Thread"), icon: "cpu",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_PSO_MTL4", title: L("Metal 4 pipelines", "Metal-4-Pipelines"), icon: "memorychip",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_PSO_PREBUILD", title: L("Pipeline prebuild", "Pipelines vorbereiten"), icon: "bolt.horizontal",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_PSO_WARM_MAX", title: L("Startup shader limit", "Shader-Limit beim Start"), icon: "timer",
                       pairs: [("0", L("No limit", "Kein Limit")), ("3000", "3000"), ("6000", "6000"), ("12000", "12000"), ("20000", "20000")]),
                Option(key: "DM_NVN_BARRIER", title: L("Relaxed GPU barriers", "Lockere GPU-Barrieren"), icon: "flag.checkered",
                       pairs: [("game", on), ("full", off)]),
                Option(key: "DM_SHOW_FPS", title: L("FPS counter", "FPS-Anzeige"), icon: "gauge.with.dots.needle.67percent",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_METAL_HUD", title: L("Metal performance HUD", "Metal-Leistungs-HUD"), icon: "chart.bar.xaxis",
                       pairs: [("1", on), ("0", off)]),
            ]),
            Group(title: L("Game & controls", "Spiel & Steuerung"), footer: "", options: [
                Option(key: "DM_LANG", title: L("Game language", "Spielsprache"), icon: "globe",
                       pairs: [("en", "English"), ("de", "Deutsch"), ("fr", "Français"), ("es", "Español"),
                                 ("it", "Italiano"), ("ja", "日本語")]),
                Option(key: "DM_TOUCH_HAPTICS", title: L("Touch feedback", "Touch-Haptik"), icon: "hand.tap",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_RUMBLE", title: L("Rumble", "Vibration"), icon: "iphone.radiowaves.left.and.right",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_LAUNCHER", title: L("Settings screen at start", "Einstellungsbildschirm beim Start"), icon: "list.bullet.rectangle",
                       pairs: [("1", L("Show", "Zeigen")), ("0", L("Skip", "Überspringen"))]),
            ]),
        ]
    }

    var body: some View {
        NavigationStack {
            List {
                fps60Section
                smoothSection
                measureSection
                shellSection
                Section {
                    ForEach(presets) { preset in
                        Button {
                            for key in Self.performanceKeys { values[key] = nil }
                            for (key, value) in preset.values { values[key] = value }
                            if let rate = preset.values["DM_FPS_TARGET"], rate != "60" { fps60 = false }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: preset.icon).foregroundStyle(Theme.accent).frame(width: 24)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(preset.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    Text(preset.subtitle).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isActive(preset) { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                            }
                        }
                        .listRowBackground(Theme.rowBackground)
                    }
                } header: {
                    Text(L("Profiles", "Profile"))
                } footer: {
                    Text(L("Applies at the next start – no rebuild needed.", "Gilt beim nächsten Start – kein Neubau nötig."))
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.options) { option in
                            Picker(selection: binding(option.key)) {
                                Text(L("Game default", "Standard des Spiels")).tag("")
                                ForEach(option.choices, id: \.self) { choice in
                                    Text(choice.label).tag(choice.value)
                                }
                            } label: {
                                SettingLabel(option.title, icon: option.icon, color: Theme.accent)
                            }
                            .pickerStyle(.menu)
                            .listRowBackground(Theme.rowBackground)
                        }
                    } header: {
                        Text(group.title)
                    } footer: {
                        if !group.footer.isEmpty { Text(group.footer) }
                    }
                }
                Section {
                } footer: {
                    Text(L("Written to the game's env.txt – it wins over the in-game settings screen.",
                           "Wird in die env.txt des Spiels geschrieben – gilt vor dem Einstellungsbildschirm im Spiel."))
                }
            }
            .scrollContentBackground(.hidden)
            .background { AmbientBackground() }
            .navigationTitle(game.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        GameLibrary.shared.updateSettings(game, values)
                        saveFPS60()
                        dismiss()
                    } label: { Image(systemName: "checkmark") }
                }
            }
            .onAppear { values = game.settings }
            .task {
                guard fpsPlan == nil else { return }
                let plan = await FPS60.plan(for: game, app: GameLibrary.shared.installedApp(game))
                fps60Before = FPS60.isOn(game)
                    || (plan.buildID.map { Community.fps60Enabled(titleID: game.titleID, buildID: $0, cheat: plan.cheat) } ?? false)
                fps60 = fps60Before
                fpsPlan = plan
            }
        }
    }

    private var fps60Section: some View {
        Section {
            if fpsPlan?.way == .builtIn {
                HStack {
                    SettingLabel(L("60 fps for this game", "60 fps für dieses Spiel"), icon: "speedometer", color: Theme.accent)
                    Spacer()
                    Text(L("Built in", "Eingebaut")).foregroundStyle(.secondary)
                }
                .listRowBackground(Theme.rowBackground)
            } else {
                Toggle(isOn: Binding(get: { fps60 }, set: { on in
                    fps60 = on
                    if on, let rate = values["DM_FPS_TARGET"], rate != "60" { values["DM_FPS_TARGET"] = nil }   // a fixed 30 would win
                })) {
                    SettingLabel(L("60 fps for this game", "60 fps für dieses Spiel"), icon: "speedometer", color: Theme.accent)
                }
                .tint(Theme.accent)
                .disabled(fpsPlan == nil)
                .listRowBackground(Theme.rowBackground)
            }
        } footer: {
            Text(fps60Footer)
        }
    }

    private var fps60Footer: String {
        guard let plan = fpsPlan else {
            return L("Looking for the best way to 60 fps for your version …", "Suche den besten Weg zu 60 fps für deine Version …")
        }
        var text: String
        switch plan.way {
        case .builtIn:
            return L("This game already aims for 60 fps. If it stays below, the iPhone is at its limit: try the profile „Max FPS“.",
                     "Dieses Spiel zielt schon auf 60 fps. Bleibt es darunter, ist das iPhone am Limit: Probier das Profil „Max. FPS“.")
        case .config:
            text = plan.needsBuild
                ? L("Known for exactly your version. Needs one build, because it changes the game's code.",
                    "Für genau deine Version bekannt. Braucht einmal Bauen, weil es den Code des Spiels ändert.")
                : L("Known for exactly your version. Applies from the next start, no build needed.",
                    "Für genau deine Version bekannt. Gilt ab dem nächsten Start, ohne Bauen.")
        case .code:
            text = L("60 fps code for exactly your version. If it has to change the game's code, you are asked to build once.",
                     "60-fps-Code für genau deine Version. Muss er den Code des Spiels ändern, wirst du einmal nach dem Bauen gefragt.")
        case .free:
            text = L("This game is known to run correctly at 60 fps. Applies from the next start.",
                     "Bei diesem Spiel ist bekannt, dass es mit 60 fps richtig läuft. Gilt ab dem nächsten Start.")
        case .engine:
            text = L("The frame limit of this game's engine was found and is raised to 60. Applies from the next start.",
                     "Die Bildraten-Grenze der Engine wurde gefunden und wird auf 60 gesetzt. Gilt ab dem nächsten Start.")
        case .attempt:
            text = L("Experimental: nothing is known for this version. Not needed if the FPS counter already shows 60. Applies from the next start. If the game then runs at double speed, turn it off again.",
                     "Experimentell: Für diese Version ist nichts bekannt. Unnötig, wenn die FPS-Anzeige schon 60 zeigt. Gilt ab dem nächsten Start. Läuft das Spiel dann doppelt so schnell, hier wieder ausschalten.")
        }
        if plan.speedRisk {
            text += "\n" + L("⚠️ In this game speed or physics depend on the frame rate. It will probably run too fast.",
                             "⚠️ Bei diesem Spiel hängen Tempo oder Physik an der Bildrate. Es läuft damit wahrscheinlich zu schnell.")
        }
        if plan.offline {
            text += "\n" + L("No internet: the lists with known ways could not be loaded.",
                             "Kein Internet: Die Listen mit bekannten Wegen ließen sich nicht laden.")
        }
        return text
    }

    /// These switches do something only in our own shell
    private var ownShell: Bool { GameBuilder.usesOwnShell(game.program, settings: values) }

    /// A game with a profile can go back to the upstream shell (GameBuilder.usesOwnShell).
    @ViewBuilder private var shellSection: some View {
        if !game.program.isExperimental, GameBuilder.ownShellCurrent {
            Section {
                toggle(GameBuilder.originalShellKey, L("Original game shell", "Originale Spiel-Shell"), icon: "arrow.uturn.backward")
            } footer: {
                Text(L("Only if this game got worse with the current game shell: it is then built with the original one, without our fixes and improvements. Afterwards hold the game › Update game shell. The shaders are prepared again once.",
                       "Nur wenn dieses Spiel mit der aktuellen Spiel-Shell schlechter läuft: Es wird dann mit der originalen gebaut, ohne unsere Korrekturen und Verbesserungen. Danach Spiel halten › Spiel-Shell aktualisieren. Die Shader werden einmal neu vorbereitet."))
            }
        }
    }

    /// DM_GPU_MEASURE (ShellPatches/0016): a short table of the GPU time of the picture's parts in the game log.
    @ViewBuilder private var measureSection: some View {
        if ownShell {
            Section {
                toggle("DM_GPU_MEASURE", L("Measure graphics", "Grafik messen"), icon: "chart.bar.doc.horizontal")
            } footer: {
                Text(L("Writes to the game log which part of the picture costs how much GPU time. Only for finding what slows a game down: play the slow place for 5 minutes, share the log, then turn it off here. Applies from the next start of the game.",
                       "Schreibt ins Spiel-Log, welcher Teil des Bildes wie viel GPU-Zeit kostet. Nur zum Suchen, was ein Spiel bremst: 5 Minuten an der langsamen Stelle spielen, Log teilen, dann hier wieder ausschalten. Gilt ab dem nächsten Start des Spiels."))
            }
        }
    }

    /// DM_PSO_ASYNC only exists in our own game shell (ShellPatches/0006): scene objects do not wait for their shader.
    /// DM_NVN_STORE_HOT=1 (ShellPatches/0007) turns off a saving: targets drawn in every frame are not copied into the game's memory.
    /// DM_PRESENT_DRAIN: after a stutter one frame otherwise stays in the queue for good (33 ms at 30 fps);
    /// nxnative has it on for the Mac and off for iOS because it was never measured there, hence a switch here.
    private var smoothSection: some View {
        Section {
            if ownShell {
                // The page before the game otherwise waits 3 minutes at most once everything was prepared before (ShellPatches/0005); a day = no limit
                toggle("DM_SHADER_PREP_MAX_S", L("Wait for all shaders at start", "Beim Start auf alle Shader warten"), icon: "hourglass", on: "86400")
                toggle("DM_PSO_ASYNC", L("Don't wait for new shaders", "Nicht auf neue Shader warten"), icon: "wind")
                toggle("DM_NVN_STORE_HOT", L("Copy every picture back", "Jedes Bild zurückkopieren"), icon: "doc.on.doc")
                // ShellPatches/0013: shaders are compiled as the package holds them, without the shortening
                toggle("DM_MSL_OPT", L("Older shaders", "Ältere Shader"), icon: "clock.arrow.circlepath", on: "0")
                // ShellPatches/0016: 30 fps games follow the 120 Hz screen
                toggle("DM_PRESENT_FINE", L("Older frame timing", "Älterer Bildtakt"), icon: "metronome", on: "0")
            }
            toggle("DM_PRESENT_DRAIN", L("More direct controls", "Direktere Steuerung"), icon: "bolt.fill")
        } header: {
            Text(L("Smoother (new, for this game only)", "Flüssiger (neu, nur für dieses Spiel)"))
        } footer: {
            Text((ownShell
                  ? L("Wait for all shaders at start: the preparation no longer stops after 3 minutes. You can still start playing at any time.\n",
                      "Beim Start auf alle Shader warten: Die Vorbereitung hört nicht mehr nach 3 Minuten auf. Losspielen kannst du trotzdem jederzeit.\n")
                    + L("Don't wait for new shaders: fewer stutters, an object can appear a moment later. Needs the current game shell (hold the game › Update game shell).\n",
                      "Nicht auf neue Shader warten: weniger Ruckler, ein Objekt kann einen Moment später erscheinen. Braucht die aktuelle Spiel-Shell (Spiel halten › Spiel-Shell aktualisieren).\n")
                    + L("Copy every picture back: slower. Only for a game where something is missing or old pictures appear since the last game shell.\n",
                        "Jedes Bild zurückkopieren: langsamer. Nur für ein Spiel, in dem seit der letzten Spiel-Shell etwas fehlt oder alte Bilder auftauchen.\n")
                    + L("Older shaders: slower. Only if colours or objects look wrong since the last game shell. The shaders used so far are prepared again once.\n",
                        "Ältere Shader: langsamer. Nur wenn seit der letzten Spiel-Shell Farben oder Objekte falsch aussehen. Die bisher benutzten Shader werden einmal neu vorbereitet.\n")
                    + L("Older frame timing: only if a 30 fps game runs less smoothly since the last game shell.\n",
                        "Älterer Bildtakt: nur wenn ein Spiel mit 30 fps seit der letzten Spiel-Shell unruhiger läuft.\n") : "")
                 + L("More direct controls: clears the picture that stays queued after a stutter – up to 33 ms less delay at 30 fps.",
                     "Direktere Steuerung: räumt das Bild weg, das nach einem Ruckler in der Warteschlange stehen bleibt – bis zu 33 ms weniger Verzögerung bei 30 fps."))
        }
    }

    private func toggle(_ key: String, _ title: String, icon: String, on: String = "1") -> some View {
        Toggle(isOn: Binding(get: { values[key] == on }, set: { values[key] = $0 ? on : "" })) {
            SettingLabel(title, icon: icon, color: Theme.accent)
        }
        .tint(Theme.accent)
        .listRowBackground(Theme.rowBackground)
    }

    private func saveFPS60() {
        guard let plan = fpsPlan, plan.way != .builtIn else { return }
        // Also again after an update of the game, or if a code was chosen by the switch of an older version
        let current = GameLibrary.shared.game(game.titleID) ?? game
        guard fps60 != fps60Before || (fps60 && !FPS60.isCurrent(current)) else { return }
        let on = fps60, tid = game.titleID
        Task { await GameLibrary.shared.setFPS60(on, plan: plan, titleID: tid) }
    }

    private func isActive(_ preset: Preset) -> Bool {
        Self.performanceKeys.allSatisfy { (values[$0] ?? "") == (preset.values[$0] ?? "") }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: {
            values[key] = $0
            if key == "DM_FPS_TARGET", !$0.isEmpty, $0 != "60" { fps60 = false }
        })
    }
}

// MARK: - Build log

struct GameLogSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @State private var kind = 0          // 0 = game log (log.txt), 1 = build log
    @State private var text = ""
    @State private var chunks: [String] = []
    @State private var loading = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            ScrollView {
                // No text selection: it only covered one piece (60 lines), and copied logs stopped in the middle
                // In pieces: a single text of over 100,000 characters made the sheet stutter when opening and scrolling
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(chunks.enumerated()), id: \.offset) { _, chunk in
                        Text(chunk)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .overlay {
                if loading { ProgressView() }
            }
            .safeAreaInset(edge: .top) {
                if !game.isRecomp {   // nothing is built there
                    Picker("", selection: $kind) {
                        Text(L("Game log", "Spiel-Log")).tag(0)
                        Text(L("Build log", "Build-Log")).tag(1)
                        Text(L("Shaders", "Shader")).tag(2)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button { Task { await copyAll() } } label: {
                    Label(copied ? L("Copied", "Kopiert")
                            : kind == 2 ? L("Copy shader log", "Shader-Log kopieren")
                            : L("Copy whole log (game + build)", "Ganzes Log kopieren (Spiel + Build)"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(loading || text.isEmpty)
                .padding(.horizontal)
                .padding(.bottom, 6)
            }
            .navigationTitle(game.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                if !text.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: text) { Image(systemName: "square.and.arrow.up") }
                    }
                }
            }
            .task(id: kind) { await load() }
        }
    }

    /// Game and build log together, complete: one explains the other, and both are always needed
    private func copyAll() async {
        let game = game, shown = text, kind = kind
        var all = shown
        if kind != 2 {
            let other = await Self.read(game, kind: kind == 0 ? 1 : 0)
            let parts = kind == 0 ? [shown, other] : [other, shown]
            all = "===== GAME LOG =====\n" + parts[0] + "\n\n===== BUILD LOG =====\n" + parts[1] + "\n===== END =====\n"
        }
        UIPasteboard.general.string = all
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation { copied = true }
        try? await Task.sleep(for: .seconds(2))
        withAnimation { copied = false }
    }

    /// Read, shorten and split off the main thread (the game log is often several MB)
    private func load() async {
        text = ""; chunks = []; loading = true
        let full = await Self.read(game, kind: kind)
        let parts = await Task.detached(priority: .userInitiated) { () -> [String] in
            if full.isEmpty { return [L("No log yet.", "Noch kein Log.")] }
            let lines = full.split(separator: "\n", omittingEmptySubsequences: false)
            return stride(from: 0, to: lines.count, by: 60).map {
                lines[$0..<min($0 + 60, lines.count)].joined(separator: "\n")
            }
        }.value
        guard !Task.isCancelled else { return }
        text = full; chunks = parts; loading = false
    }

    private static func read(_ game: GameEntry, kind: Int) async -> String {
        let library = GameLibrary.shared
        let header = kind != 0 ? "" : "state: \(game.state.rawValue) · shaders captured: \(library.capturedCount(game))/\(game.expectedShaders)"
            + " · prepared by LiveContainer: \(library.isPreparedByLiveContainer(game) ? "yes" : "no")\n"
        let docs = kind == 0 ? library.documents(game) : nil
        if game.isRecomp {
            guard kind == 0 else { return "" }
            let parts = library.recompParts()
            let start = header + "program: \(parts.engine ?? "missing") · game data: \(parts.data ? "complete" : "missing")\n"
            return await Task.detached(priority: .userInitiated) { recompLog(start, docs: docs) }.value
        }
        return await Task.detached(priority: .userInitiated) {
            kind == 0 ? gameLog(header, docs: docs) : kind == 1 ? latestLog(game) : shaderLog(game)
        }.value
    }

    /// What the game's own program writes (Library/Application Support/MCLA): status always, details only with Retail Mode off.
    nonisolated static func recompLog(_ start: String, docs: URL?) -> String {
        guard let docs else { return start + "(no LiveContainer data folder)" }
        let folder = docs.deletingLastPathComponent().appendingPathComponent("Library/Application Support/MCLA", isDirectory: true)
        var text = start
        let files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["txt", "log"].contains($0.pathExtension) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for url in files {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            text += "\n== \(url.lastPathComponent)\n" + (data.count > 200_000 ? "…\n" : "") + String(decoding: data.suffix(200_000), as: UTF8.self) + "\n"
        }
        return files.isEmpty ? text + "(no log yet – start the game once; Graphics › Retail Mode off writes more)" : text
    }

    /// log.txt of the game shell (the game's Documents in LiveContainer) plus shader status.
    nonisolated static func gameLog(_ start: String, docs: URL?) -> String {
        var header = start
        guard let docs else { return header + "(no LiveContainer data folder)" }
        header += "data: \(docs.path)\n"
        if let env = try? String(contentsOf: docs.appendingPathComponent("env.txt"), encoding: .utf8) {
            header += "env.txt:\n\(env)\n"
        }
        // Result of the shell's one-time shader scan (nvncap/ue3_scan*.txt): only there if the log of that run has
        // already been overwritten, and it explains why a later start does not scan any more
        let capDir = docs.appendingPathComponent("nvncap")
        let scanMarks = ((try? FileManager.default.contentsOfDirectory(atPath: capDir.path)) ?? [])
            .filter { $0.hasPrefix("ue3_scan") && $0.hasSuffix(".txt") }.sorted()
        for name in scanMarks {
            let url = capDir.appendingPathComponent(name)
            let when = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date).map { "\($0)" } ?? "?"
            let body = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            header += "nvncap/\(name) (\(when)): " + body.split(separator: "\n").joined(separator: ", ") + "\n"
        }
        // The log of the last shader scan (in the game log it sits in the middle and is dropped when shortening)
        let scanLogs = ((try? FileManager.default.contentsOfDirectory(atPath: capDir.path)) ?? [])
            .filter { $0.hasPrefix("ue3_scan") && $0.hasSuffix(".log") }.sorted()
        for name in scanLogs {
            let raw = (try? Data(contentsOf: capDir.appendingPathComponent(name))) ?? Data()
            let lines = String(decoding: raw, as: UTF8.self).split(separator: "\n")
            header += "nvncap/\(name):\n" + lines.prefix(60).joined(separator: "\n") + "\n"
        }
        // Read tolerantly: the shell sometimes writes bytes from the game's code into the log (Oodle scan); strict UTF-8
        // then made the whole file appear as "missing"
        let logURL = docs.appendingPathComponent("log.txt"), prevURL = docs.appendingPathComponent("log.prev.txt")
        guard let data = (try? Data(contentsOf: logURL)) ?? (try? Data(contentsOf: prevURL)) else {
            return header + "(no log.txt yet – start the game once)"
        }
        if !FileManager.default.fileExists(atPath: logURL.path) { header += "(log.txt missing – showing log.prev.txt)\n" }
        let log = String(decoding: data, as: UTF8.self)
        func when(_ url: URL) -> String {
            ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date).map { "\($0)" } ?? "?"
        }
        header += "NSPiOS build \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?") · now \(Date()) · log written \(when(logURL)) · \(formatBytes(FS.freeSpace())) free\n"
        var out = header + "\n" + condensed(log)
        // Short log: the game did not get far or was only just started; what came before is in the log of the previous run
        if log.utf8.count < 30_000, FileManager.default.fileExists(atPath: logURL.path), let old = try? Data(contentsOf: prevURL), !old.isEmpty {
            out += "\n\n== previous run (log.prev.txt, \(when(prevURL))) ==\n" + condensed(String(decoding: old, as: UTF8.self))
        }
        return out
    }

    nonisolated private static func condensed(_ log: String) -> String {
        guard log.count > 80_000 else { return log }
        // Long: beginning (start, shader preparation), then every error/warning line (each text once, with a count), then the end;
        // it used to be only the end, and exactly the errors from the start were missing
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        let marks = ["[RED]", "【红】", "RED_", "FATAL", "rror", "cannot", "refused", "no vertex shader", "not translated",
                     "no uniform buffer", "missing", "unsupported", "DM_PSO_ASYNC", "mismatch", "fallback", "invalid", "failed", "編不過", "编不过"]
        var seen: [String: Int] = [:], order: [String] = []
        for line in lines.dropFirst(400) where marks.contains(where: { line.contains($0) }) {
            // Drop numbers so that the same messages with other addresses are combined
            let key = String(line.prefix(160)).replacingOccurrences(of: "[0-9a-fx]+", with: "#", options: .regularExpression)
            if seen[key] == nil { order.append(String(line.prefix(600))); seen[key] = 0 }
            seen[key]! += 1
        }
        var out = lines.prefix(400).joined(separator: "\n") + "\n…\n"
        out += "-- \(order.count) different error/warning line(s) after the start:\n"
        for line in order.prefix(400) {
            let key = String(line.prefix(160)).replacingOccurrences(of: "[0-9a-fx]+", with: "#", options: .regularExpression)
            let n = seen[key] ?? 1
            out += (n > 1 ? "(\(n)×) " : "") + line + "\n"
        }
        return out + "…\n" + lines.suffix(300).joined(separator: "\n")
    }

    /// Shader split of the last build (<game>/<folder>/<ID>_pack/logs/shader_split.log) and the log of the Oodle decoder.
    nonisolated static func shaderLog(_ game: GameEntry) -> String {
        let fm = FileManager.default
        let root = GameBuilder.gamesRoot.appendingPathComponent(game.titleID)
        var text = ""
        if let gd = try? String(contentsOf: root.appendingPathComponent("gamedec.log"), encoding: .utf8), !gd.isEmpty {
            text += "== Oodle decoder (gamedec)\n" + (gd.count > 20_000 ? String(gd.prefix(20_000)) + "\n…" : gd) + "\n"
        }
        for name in ["gamedec.trace", "gamedec.trace.cur"] {
            if let t = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8), !t.isEmpty {
                text += "== \(name)\n" + String(t.suffix(8_000)).trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
            }
        }
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for work in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where work.lastPathComponent.hasSuffix("_pack") {
                let logs = work.appendingPathComponent("logs", isDirectory: true)
                for name in ["shader_split.log", "shaders.log"] {
                    guard let s = try? String(contentsOf: logs.appendingPathComponent(name), encoding: .utf8), !s.isEmpty else { continue }
                    text += "\n== \(name) (\(s.count) characters)\n"
                    if s.count <= 60_000 { text += s; continue }
                    // long: beginning, all red lines, end
                    let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
                    text += lines.prefix(150).joined(separator: "\n") + "\n…\n"
                    let red = lines.filter { $0.contains("[RED]") || $0.contains("[x]") || $0.contains("[!]") }
                    text += "-- \(red.count) red/warning line(s), the first 300:\n" + red.prefix(300).joined(separator: "\n") + "\n…\n"
                    text += lines.suffix(200).joined(separator: "\n")
                }
            }
        }
        return text.isEmpty ? L("No shader log yet (build the game first).", "Noch kein Shader-Log (erst das Spiel bauen).") : text
    }

    nonisolated static func latestLog(_ game: GameEntry) -> String {
        let logs = GameBuilder.gamesRoot.appendingPathComponent(game.titleID).appendingPathComponent("logs")
        let files = ((try? FileManager.default.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "log" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        var text = (game.lastError.map { "⚠️ \($0)\n\n" } ?? "")
        if let latest = files.first, let content = try? String(contentsOf: latest, encoding: .utf8) {
            text += content.count > 60_000 ? "…\n" + String(content.suffix(60_000)) : content
        }
        return text
    }
}
