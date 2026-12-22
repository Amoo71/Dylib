import SwiftUI

/// Tab „Games“: gebaute Spiele starten, verwalten, Einstellungen pro Spiel.
struct GamesView: View {
    @EnvironmentObject private var store: FileStore
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var builder = GameBuilder.shared

    @State private var showAdd = false
    @State private var settingsFor: GameEntry?
    @State private var updateFor: GameEntry?
    @State private var deleteFor: GameEntry?
    @State private var logFor: GameEntry?
    @State private var tvFor: GameEntry?
    @State private var installUpdateFor: GameEntry?
    @State private var modsFor: GameEntry?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 14) {
                    if !LiveContainer.isAvailable {
                        Label(L("Games run inside LiveContainer – install NSPiOS there.",
                                "Spiele laufen in LiveContainer – installiere NSPiOS dort."),
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassCard(radius: 20)
                    }
                    ForEach(library.games) { game in
                        GameCard(game: game,
                                 captured: library.captured[game.titleID] ?? 0,
                                 prepared: library.isPreparedByLiveContainer(game),
                                 progress: builder.running && isBuilding(game) ? builder.progress : nil)
                            .onTapGesture { tap(game) }
                            .contextMenu { menu(for: game) }
                    }
                }
                .padding(16)
            }
            .background { AmbientBackground() }
            .overlay {
                if library.games.isEmpty {
                    EmptyState(icon: "gamecontroller", title: L("No games yet", "Noch keine Spiele")) {
                        Button { showAdd = true } label: {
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
                ToolbarItem(placement: .primaryAction) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                        .disabled(builder.running)
                }
            }
            .refreshable { await library.refresh() }
            .task { await library.refresh() }
            .sheet(isPresented: $showAdd) {
                AddGameSheet(programs: GameLibrary.availablePrograms(in: store.extractedDir)) { program in
                    Task { await library.add(program) }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $modsFor) { game in
                ModsSheet(game: game)
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $updateFor) { game in
                AddGameSheet(programs: GameLibrary.availablePrograms(in: store.extractedDir).filter { $0.titleID == game.titleID },
                             title: L("Use other files", "Andere Dateien verwenden")) { program in
                    Task { await library.update(game, with: program) }
                }
                .presentationDetents([.medium])
            }
            .sheet(item: $settingsFor) { game in
                GameSettingsSheet(game: game)
                    .presentationDetents([.large])
            }
            .sheet(item: $logFor) { game in
                GameLogSheet(game: game)
            }
            .sheet(item: $installUpdateFor) { game in
                InstallUpdateSheet(game: game)
                    .presentationDetents([.medium, .large])
            }
            .sheet(item: $tvFor) { game in
                TVPlaySheet(game: game)
                    .presentationDetents([.large])
            }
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
            .alert(L("Error", "Fehler"),
                   isPresented: Binding(get: { library.errorMessage != nil }, set: { if !$0 { library.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(library.errorMessage ?? "")
            }
            .onChange(of: library.message) { _, text in
                if let text { store.toast = text; library.message = nil }
            }
            .jobInset()
        }
    }

    private func isBuilding(_ game: GameEntry) -> Bool {
        game.state == .building || game.state == .buildingFinal || builder.currentTitle == game.titleID
    }

    private func tap(_ game: GameEntry) {
        switch game.state {
        case .ready, .needsCapture: library.launch(game)
        case .failed: logFor = game
        case .building, .buildingFinal: break
        }
    }

    @ViewBuilder
    private func menu(for game: GameEntry) -> some View {
        nxnativeMenu(for: game)
    }

    @ViewBuilder
    private func nxnativeMenu(for game: GameEntry) -> some View {
        Button { library.launch(game) } label: { Label(L("Play", "Spielen"), systemImage: "play.fill") }
            .disabled(isBuilding(game))
        Button { tvFor = game } label: { Label(L("Play on TV (AirPlay)", "Auf TV spielen (AirPlay)"), systemImage: "airplayvideo") }
            .disabled(isBuilding(game))
        Button { settingsFor = game } label: { Label(L("Settings", "Einstellungen"), systemImage: "slider.horizontal.3") }
        Button { modsFor = game } label: { Label("Mods", systemImage: "puzzlepiece.extension") }
        Divider()
        if game.state == .needsCapture {
            Button { Task { await library.buildAndInstall(game, final: true) } } label: {
                Label(L("Finish with captured shaders", "Mit aufgenommenen Shadern fertigstellen"), systemImage: "checkmark.seal")
            }
            .disabled(builder.running || library.capturedCount(game) == 0)
        }
        if game.state == .ready, library.newShaders(game) > 0 || library.shellOutdated(game) {
            Button { Task { await library.buildAndInstall(game, final: true) } } label: {
                if library.newShaders(game) > 0 {
                    Label(L("Update shaders (+\(library.newShaders(game)))", "Shader aktualisieren (+\(library.newShaders(game)))"),
                          systemImage: "sparkles")
                } else {
                    Label(L("Update game shell", "Spiel-Shell aktualisieren"), systemImage: "sparkles")
                }
            }
            .disabled(builder.running)
        }
        Button { library.reloadShaders(game) } label: {
            Label(L("Reload shaders", "Shader neu laden"), systemImage: "arrow.clockwise.circle")
        }
        .disabled(isBuilding(game))
        Button { Task { await library.rebuild(game, recapture: false) } } label: {
            Label(L("Rebuild", "Neu bauen"), systemImage: "arrow.triangle.2.circlepath")
        }
        .disabled(builder.running)
        if JIT.gameNeedsJIT(game), !JIT.enabled {
            Button { JIT.request(rebuild: game.titleID) } label: {
                Label(L("Enable JIT (StikDebug) & rebuild", "JIT aktivieren (StikDebug) & neu bauen"), systemImage: "bolt.fill")
            }
            .disabled(builder.running)
        }
        if game.program.needsCapture {
            Button { Task { await library.rebuild(game, recapture: true) } } label: {
                Label(L("Capture shaders again", "Shader neu aufnehmen"), systemImage: "camera.metering.center.weighted")
            }
            .disabled(builder.running)
        }
        Button { installUpdateFor = game } label: {
            Label(L("Install update…", "Update installieren …"), systemImage: "arrow.down.app")
        }
        .disabled(builder.running)
        Button { updateFor = game } label: {
            Label(L("Other files", "Andere Dateien"), systemImage: "square.and.arrow.down.on.square")
        }
        .disabled(builder.running)
        Button { logFor = game } label: { Label(L("Logs", "Logs"), systemImage: "doc.text.magnifyingglass") }
        Divider()
        if isBuilding(game) {
            Button(role: .destructive) { library.cancelBuild(game) } label: {
                Label(L("Cancel build", "Bau abbrechen"), systemImage: "xmark.circle")
            }
        }
        Button(role: .destructive) { deleteFor = game } label: { Label(L("Delete", "Löschen"), systemImage: "trash") }
            .disabled(isBuilding(game))
    }
}

// MARK: - Karte

private struct GameCard: View {
    let game: GameEntry
    let captured: Int
    let prepared: Bool
    let progress: String?

    var body: some View {
        HStack(spacing: 14) {
            icon
                .frame(width: 64, height: 64)
                .clipShape(.rect(cornerRadius: 15, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text(game.name).font(.headline).lineLimit(2)
                let dlc = GameBuilder.dlcIDs(game.titleID).count
                if (game.version ?? 0) > 0 || dlc > 0 {
                    Text([(game.version ?? 0) > 0 ? "v\(game.version ?? 0)" : nil, dlc > 0 ? "\(dlc) DLC" : nil]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                status
                if GameLibrary.shared.shellOutdated(game) {
                    Label(L("New game shell – hold › Update game shell", "Neue Spiel-Shell – halten › Spiel-Shell aktualisieren"),
                          systemImage: "arrow.up.circle")
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                } else if game.state == .ready, game.packerTag != GameBuilder.shellTag {
                    Label(L("New nxnative \(GameBuilder.shellTag) – hold › Rebuild", "Neues nxnative \(GameBuilder.shellTag) – halten › Neu bauen"),
                          systemImage: "arrow.up.circle")
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                }
                if !game.program.extraVersions.isEmpty, game.state != .building, game.state != .buildingFinal {
                    let missing = GameLibrary.missingVersions(for: game.program)
                    if !missing.isEmpty {
                        Label(L("Profile also needs: ", "Profil braucht zusätzlich: ")
                              + missing.map { $0 == 0 ? L("base game", "Basisspiel") : "Update v\($0)" }.joined(separator: ", "),
                              systemImage: "square.stack.3d.up.badge.automatic")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                }
                if game.program.isExperimental {
                    Label(L("Experimental (no profile)", "Experimentell (ohne Profil)"), systemImage: "flask.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    if game.program.profile?.guessedMemory == true {
                        Label(L("Memory layout guessed (nxnative checks it on a Mac) – black screen possible",
                                "Speicher-Layout geraten (nxnative prüft es auf einem Mac) – schwarzer Bildschirm möglich"),
                              systemImage: "memorychip")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(2)
                    }
                } else if let alias = game.program.profileTitleID, alias != game.program.titleID {
                    Label(L("Profile \(alias) (same game build, other region)", "Profil \(alias) (gleicher Spiel-Build, andere Region)"),
                          systemImage: "globe")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !game.program.versionMatches, game.state != .building, game.state != .buildingFinal {
                    Label(L("Needs update \(game.program.profile?.versionName ?? "") – graphics may break",
                            "Braucht Update \(game.program.profile?.versionName ?? "") – Grafik kann kaputt sein"),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(14)
        .glassCard(radius: 24)
        .contentShape(.rect)
    }

    @ViewBuilder
    private var icon: some View {
        if let image = UIImage(contentsOfFile: GameLibrary.iconURL(game.titleID).path) {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            ZStack {
                LinearGradient(colors: [Theme.violet, Theme.accent], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "gamecontroller.fill").font(.title).foregroundStyle(.white)
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch game.state {
        case .building, .buildingFinal:
            Text(progress ?? (game.state == .building ? L("Building …", "Baue …") : L("Finishing …", "Stelle fertig …")))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
        case .needsCapture:
            VStack(alignment: .leading, spacing: 4) {
                if !prepared { firstStartHint }
                Text(L("Start once – captures shaders (~1 min)", "Einmal starten – nimmt Shader auf (~1 Min.)"))
                    .font(.caption)
                    .foregroundStyle(.orange)
                if game.expectedShaders > 0 {
                    ProgressView(value: Double(min(captured, game.expectedShaders)), total: Double(game.expectedShaders))
                        .tint(Theme.accent)
                    Text("\(captured) / \(game.expectedShaders)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        case .ready:
            VStack(alignment: .leading, spacing: 4) {
                if prepared {
                    Label(L("Ready", "Bereit"), systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                } else {
                    firstStartHint
                }
                if let built = game.builtShaders, captured > built {
                    Label(L("+\(captured - built) new shaders – hold › Update shaders", "+\(captured - built) neue Shader – halten › Shader aktualisieren"),
                          systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(Theme.accent)
                }
                if game.lastError != nil {   // letzter Neubau gescheitert, die installierte Version läuft weiter
                    Label(L("Last rebuild failed – this is the previous build (see Logs)", "Letzter Neubau gescheitert – es läuft der vorige Stand (siehe Logs)"),
                          systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }
        case .failed:
            Text(game.lastError ?? L("Build failed", "Build fehlgeschlagen"))
                .font(.caption)
                .foregroundStyle(Theme.danger)
                .lineLimit(2)
        }
    }

    private var firstStartHint: some View {
        Label(L("First start in LiveContainer's list (signs once)", "Erster Start in LiveContainers Liste (signiert einmalig)"),
              systemImage: "signature")
            .font(.caption)
            .foregroundStyle(.orange)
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
                .glassEffect(.regular.tint(Theme.accent.opacity(0.6)).interactive(), in: .circle)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        }
    }
}

// MARK: - Hinzufügen

struct AddGameSheet: View {
    let programs: [GameProgram]
    var title: String = L("Add game", "Spiel hinzufügen")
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

// MARK: - Einstellungen pro Spiel (Documents/env.txt)

struct GameSettingsSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @State private var values: [String: String] = [:]
    /// 60-fps-Code (Community) nur für dieses Spiel; nil = wird noch gesucht
    @State private var ownCheats: [Community.Cheat]?
    @State private var buildID: String?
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
        let pairs: [(String, String)]   // (Wert, Anzeige)
        var id: String { key }
        var choices: [Choice] { pairs.map { Choice(value: $0.0, label: $0.1) } }
    }

    private struct Group: Identifiable {
        let title: String
        let footer: String
        let options: [Option]
        var id: String { title }
    }

    /// Fertige Kombinationen (nxnative v59, settings.tsv): leer = Standard des Spiels.
    private struct Preset: Identifiable {
        let title: String
        let subtitle: String
        let icon: String
        let values: [String: String]
        var id: String { title }
    }

    private static let performanceKeys = ["DM_OPMODE", "DM_SCREEN_ASPECT", "DM_FPS_TARGET", "DM_VARIABLE_STEP", "DM_FRAMEGEN", "DM_DYNAMIC_RESOLUTION", "DM_RENDER_SCALE",
                                          "DM_PRESENT_UPSCALE", "DM_UPSCALER", "DM_DISPLAY_RES", "DM_PRESENT_SNAP", "DM_FPS_HOLD",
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
                            "DM_PSO_MTL4": "1", "DM_PSO_PREBUILD": "1", "DM_DISPLAY_RES": "720"]),
            Preset(title: L("Smooth & cool", "Flüssig & kühl"),
                   subtitle: L("30 fps + frame generation (shows 60), 75 % resolution – less heat",
                               "30 fps + Frame-Generierung (zeigt 60), 75 % Auflösung – weniger Hitze"),
                   icon: "leaf.fill",
                   values: ["DM_FPS_TARGET": "30", "DM_FRAMEGEN": "1", "DM_FRAMEGEN_SCALE": "0.75", "DM_RENDER_SCALE": "0.75",
                            "DM_DYNAMIC_RESOLUTION": "1", "DM_PRESENT_UPSCALE": "metalfx", "DM_NVN_ENC_THREAD": "1"]),
            Preset(title: L("Quality", "Qualität"),
                   subtitle: L("Full resolution, the game's own frame rate", "Volle Auflösung, Bildrate des Spiels"),
                   icon: "sparkles",
                   values: ["DM_RENDER_SCALE": "1.0", "DM_DYNAMIC_RESOLUTION": "0", "DM_PRESENT_UPSCALE": "off"]),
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
                  footer: L("Lower render scale = more fps (only games with a render-scale fix; others keep their size). MetalFX upscales the picture back to full size. Handheld renders fewer pixels than Docked.",
                            "Niedrigere Renderskala = mehr fps (nur Spiele mit Renderskala-Fix; andere behalten ihre Größe). MetalFX skaliert das Bild wieder auf volle Größe. Handheld rendert weniger Pixel als Docked."),
                  options: [
                Option(key: "DM_OPMODE", title: L("Console mode", "Konsolenmodus"), icon: "tv",
                       pairs: [("1", "Docked"), ("0", L("Handheld (faster)", "Handheld (schneller)"))]),
                Option(key: "DM_RENDER_SCALE", title: L("Render scale", "Renderskala"), icon: "aspectratio",
                       pairs: [("0.5", "50 %"), ("0.6", "60 %"), ("0.65", "65 %"), ("0.7", "70 %"), ("0.75", "75 %"), ("0.85", "85 %"), ("0.9", "90 %"), ("1.0", "100 %")]),
                Option(key: "DM_DYNAMIC_RESOLUTION", title: L("Dynamic resolution", "Dynamische Auflösung"), icon: "arrow.up.and.down.and.arrow.left.and.right",
                       pairs: [("1", on), ("0", off)]),
                Option(key: "DM_DISPLAY_RES", title: L("Docked resolution (Switch 2 games)", "Docked-Auflösung (Switch-2-Spiele)"), icon: "display",
                       pairs: [("auto", L("Automatic", "Automatisch")), ("720", "720p"), ("1080", "1080p"), ("1440", "1440p"), ("2160", "4K")]),
                Option(key: "DM_PRESENT_UPSCALE", title: L("Upscaling", "Hochskalieren"), icon: "wand.and.stars",
                       pairs: [("off", "Standard"), ("metalfx", "MetalFX")]),
                Option(key: "DM_UPSCALER", title: L("Game's upscaler", "Upscaler des Spiels"), icon: "wand.and.rays",
                       pairs: [("game", L("Game's own", "Eigener des Spiels")), ("metalfx", "MetalFX")]),
                Option(key: "DM_SCREEN_ASPECT", title: L("Picture shape", "Bildform"), icon: "rectangle.expand.vertical",
                       pairs: [("0", L("16:9 (Switch, faster)", "16:9 (Switch, schneller)")), ("auto", L("Match screen", "Wie Bildschirm"))]),
            ]),
            Group(title: L("Performance", "Leistung"),
                  footer: L("Frame buffering adds up to one frame of latency but keeps the GPU busy. Relaxed GPU barriers is experimental: faster, but can cause graphics glitches.",
                            "Bildpuffer kostet bis zu ein Bild Verzögerung, hält aber die GPU ausgelastet. Lockere GPU-Barrieren ist experimentell: schneller, kann aber Grafikfehler machen."),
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
                Option(key: "DM_NVN_BARRIER", title: L("Relaxed GPU barriers (experimental)", "Lockere GPU-Barrieren (experimentell)"), icon: "flag.checkered",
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
                Section {
                    ForEach(presets) { preset in
                        Button {
                            for key in Self.performanceKeys { values[key] = nil }
                            for (key, value) in preset.values { values[key] = value }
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
                guard ownCheats == nil else { return }
                let bid = Community.buildID(of: game)
                var own: [Community.Cheat] = []
                if let bid { own = await Community.ownCheats(titleID: game.titleID, buildID: bid) }
                buildID = bid
                if let bid { fps60Before = Community.fps60Enabled(titleID: game.titleID, buildID: bid, own: own) }
                fps60 = fps60Before
                ownCheats = own
            }
        }
    }

    private var fps60Section: some View {
        let available = ownCheats.map { Community.fps60(in: $0) != nil }
        return Section {
            Toggle(isOn: $fps60) {
                SettingLabel(L("60 fps for this game", "60 fps für dieses Spiel"), icon: "speedometer", color: Theme.accent)
            }
            .tint(Theme.accent)
            .disabled(available != true)
            .listRowBackground(Theme.rowBackground)
        } footer: {
            if available == nil {
                Text(L("Looking for a 60 fps code for your version …", "Suche einen 60-fps-Code für deine Version …"))
            } else if available == false {
                Text(L("No 60 fps code known for this version of the game.", "Für diese Spielversion ist kein 60-fps-Code bekannt."))
            } else {
                Text(L("Off by default, only for this game, from the next start. If the game then runs at double speed, turn it off again.",
                       "Standardmäßig aus, gilt nur für dieses Spiel ab dem nächsten Start. Läuft das Spiel damit doppelt so schnell, hier wieder ausschalten."))
            }
        }
    }

    private func saveFPS60() {
        guard fps60 != fps60Before, let buildID, let ownCheats else { return }
        do {
            try Community.setFPS60(fps60, titleID: game.titleID, buildID: buildID, own: ownCheats)
            GameLibrary.shared.applyModsWithoutRebuild(GameLibrary.shared.game(game.titleID) ?? game)
        } catch {
            GameLibrary.shared.errorMessage = error.localizedDescription
        }
    }

    private func isActive(_ preset: Preset) -> Bool {
        Self.performanceKeys.allSatisfy { (values[$0] ?? "") == (preset.values[$0] ?? "") }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { values[key] ?? "" }, set: { values[key] = $0 })
    }
}

// MARK: - Build-Log

struct GameLogSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @State private var kind = 0          // 0 = Spiel-Log (log.txt), 1 = Build-Log
    @State private var text = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? L("No log yet.", "Noch kein Log.") : text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .safeAreaInset(edge: .top) {
                Picker("", selection: $kind) {
                    Text(L("Game log", "Spiel-Log")).tag(0)
                    Text(L("Build log", "Build-Log")).tag(1)
                    Text(L("Shaders", "Shader")).tag(2)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 6)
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
            .task(id: kind) { text = kind == 0 ? Self.gameLog(game) : kind == 1 ? Self.latestLog(game) : Self.shaderLog(game) }
        }
    }

    /// log.txt der Spiel-Shell (Documents des Spiels in LiveContainer) plus Shader-Status.
    @MainActor
    static func gameLog(_ game: GameEntry) -> String {
        let library = GameLibrary.shared
        var header = "state: \(game.state.rawValue) · shaders captured: \(library.capturedCount(game))/\(game.expectedShaders)"
        header += " · prepared by LiveContainer: \(library.isPreparedByLiveContainer(game) ? "yes" : "no")\n"
        guard let docs = library.documents(game) else { return header + "(no LiveContainer data folder)" }
        header += "data: \(docs.path)\n"
        if let env = try? String(contentsOf: docs.appendingPathComponent("env.txt"), encoding: .utf8) {
            header += "env.txt:\n\(env)\n"
        }
        // Ergebnis des einmaligen Shader-Scans der Shell (nvncap/ue3_scan*.txt): steht nur dort, wenn das Log des Laufs
        // schon überschrieben ist – und erklärt, warum ein späterer Start nicht mehr scannt
        let capDir = docs.appendingPathComponent("nvncap")
        let scanMarks = ((try? FileManager.default.contentsOfDirectory(atPath: capDir.path)) ?? [])
            .filter { $0.hasPrefix("ue3_scan") && $0.hasSuffix(".txt") }.sorted()
        for name in scanMarks {
            let url = capDir.appendingPathComponent(name)
            let when = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date).map { "\($0)" } ?? "?"
            let body = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            header += "nvncap/\(name) (\(when)): " + body.split(separator: "\n").joined(separator: ", ") + "\n"
        }
        // Das Protokoll des letzten Shader-Scans (im Spiel-Log steht es mitten drin und fällt beim Kürzen weg)
        let scanLogs = ((try? FileManager.default.contentsOfDirectory(atPath: capDir.path)) ?? [])
            .filter { $0.hasPrefix("ue3_scan") && $0.hasSuffix(".log") }.sorted()
        for name in scanLogs {
            let raw = (try? Data(contentsOf: capDir.appendingPathComponent(name))) ?? Data()
            let lines = String(decoding: raw, as: UTF8.self).split(separator: "\n")
            header += "nvncap/\(name):\n" + lines.prefix(60).joined(separator: "\n") + "\n"
        }
        // Verlustfrei-tolerant lesen: die Shell schreibt mitunter Bytes aus dem Spielcode ins Log (Oodle-Scan); strenges UTF-8
        // ließ dann die ganze Datei als „fehlt“ erscheinen
        let logURL = docs.appendingPathComponent("log.txt"), prevURL = docs.appendingPathComponent("log.prev.txt")
        guard let data = (try? Data(contentsOf: logURL)) ?? (try? Data(contentsOf: prevURL)) else {
            return header + "(no log.txt yet – start the game once)"
        }
        if !FileManager.default.fileExists(atPath: logURL.path) { header += "(log.txt missing – showing log.prev.txt)\n" }
        let log = String(decoding: data, as: UTF8.self)
        guard log.count > 80_000 else { return header + "\n" + log }
        // Lang: Anfang (Start, Shader-Vorbereitung), dann jede Fehler-/Warnzeile (je Text einmal, mit Anzahl), dann das Ende –
        // früher nur das Ende, und genau die Fehler vom Start fehlten
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
        let marks = ["[RED]", "【红】", "RED_", "FATAL", "rror", "cannot", "refused", "no vertex shader", "not translated",
                     "no uniform buffer", "missing", "unsupported", "mismatch", "fallback", "invalid", "failed", "編不過", "编不过"]
        var seen: [String: Int] = [:], order: [String] = []
        for line in lines.dropFirst(400) where marks.contains(where: { line.contains($0) }) {
            // Zahlen weg, damit gleiche Meldungen mit anderen Adressen zusammenfallen
            let key = String(line.prefix(160)).replacingOccurrences(of: "[0-9a-fx]+", with: "#", options: .regularExpression)
            if seen[key] == nil { order.append(String(line.prefix(600))); seen[key] = 0 }
            seen[key]! += 1
        }
        var out = header + "\n" + lines.prefix(400).joined(separator: "\n") + "\n…\n"
        out += "-- \(order.count) different error/warning line(s) after the start:\n"
        for line in order.prefix(400) {
            let key = String(line.prefix(160)).replacingOccurrences(of: "[0-9a-fx]+", with: "#", options: .regularExpression)
            let n = seen[key] ?? 1
            out += (n > 1 ? "(\(n)×) " : "") + line + "\n"
        }
        return out + "…\n" + lines.suffix(300).joined(separator: "\n")
    }

    /// Shader-Split des letzten Baus (<Spiel>/<Ordner>/<ID>_pack/logs/shader_split.log) und das Log des Oodle-Decoders.
    static func shaderLog(_ game: GameEntry) -> String {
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
                for name in ["shader_split.log", "dmsh_build.log", "translate.log"] {
                    guard let s = try? String(contentsOf: logs.appendingPathComponent(name), encoding: .utf8), !s.isEmpty else { continue }
                    text += "\n== \(name) (\(s.count) characters)\n"
                    if s.count <= 60_000 { text += s; continue }
                    // lang: Anfang, alle roten Zeilen, Ende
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

    static func latestLog(_ game: GameEntry) -> String {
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
