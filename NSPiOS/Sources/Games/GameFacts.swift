import SwiftUI

/// Everything the game views need to know about a game that costs file access, read once in the background
/// instead of on every redraw.
struct GameFacts: Equatable, Sendable {
    var dlc = 0
    /// LiveContainer has already signed the game: starting from NSPiOS works
    var prepared = true
    var shellOutdated = false
    var newNxnative = false
    var missingVersions: [UInt32] = []
    var experimental = false
    var guessedMemory = false
    var alias: String?
    var versionMatches = true
    var wantedVersion = ""
    var lastPlayed: Date?
    var playTime: TimeInterval = 0

    nonisolated static func collect(_ game: GameEntry) -> GameFacts {
        var facts = GameFacts()
        let program = game.program
        let profile = program.profile
        facts.dlc = GameBuilder.dlcIDs(game.titleID).count
        facts.prepared = false
        var container = game.dataUUID
        if let app = LiveContainer.applicationsDir?.appendingPathComponent(game.bundleName, isDirectory: true),
           let info = GameLibrary.readPlist(app.appendingPathComponent("LCAppInfo.plist")) {
            facts.prepared = info["LCPatchRevision"] != nil
            if let assigned = info["LCDataUUID"] as? String, !assigned.isEmpty { container = assigned }
        }
        facts.lastPlayed = PlayTime.lastPlayed(game.titleID)
        facts.playTime = PlayTime.total(game.titleID, documents: LiveContainer.dataRoot?.appendingPathComponent(container, isDirectory: true)
            .appendingPathComponent("Documents", isDirectory: true))
        if game.isRecomp { return facts }   // no profile, no shell
        facts.experimental = program.isExperimental
        facts.shellOutdated = GameBuilder.shellOutdated(game)
        facts.newNxnative = !facts.shellOutdated && game.state == .ready && game.packerTag != GameBuilder.shellTag
        facts.missingVersions = GameLibrary.missingVersions(for: program)
        facts.guessedMemory = facts.experimental && profile?.guessedMemory == true
        if let id = program.profileTitleID, id != program.titleID { facts.alias = id }
        facts.versionMatches = program.versionMatches
        facts.wantedVersion = profile?.versionName ?? ""
        return facts
    }
}

/// Notes about a game: in the list, in the open case and as a number below the carousel.
struct GameHint: Identifiable {
    let text: String
    let icon: String
    let color: Color
    var id: String { text }

    static func all(_ game: GameEntry, _ facts: GameFacts, captured: Int) -> [GameHint] {
        var hints: [GameHint] = []
        let building = game.state == .building || game.state == .buildingFinal
        if !building, game.state != .failed, !facts.prepared {
            hints.append(GameHint(text: L("First start in LiveContainer's list (signs once)", "Erster Start in LiveContainers Liste (signiert einmalig)"),
                                  icon: "signature", color: .orange))
        }
        if game.state == .ready, let built = game.builtShaders, captured > built {
            hints.append(GameHint(text: L("+\(captured - built) new shaders – hold › Update shaders", "+\(captured - built) neue Shader – halten › Shader aktualisieren"),
                                  icon: "sparkles", color: Theme.accent))
        }
        if facts.shellOutdated {
            // From the upstream shell to ours (or back): another shader store, so the shaders are prepared once more
            let other = !facts.experimental && (game.builtShell?.hasPrefix("nspios-shell-") == true) != GameBuilder.usesOwnShell(game.program, settings: game.settings)
            hints.append(GameHint(text: other
                ? L("Other game shell – hold › Update game shell (shaders are prepared once)", "Andere Spiel-Shell – halten › Spiel-Shell aktualisieren (Shader werden einmal vorbereitet)")
                : L("New game shell – hold › Update game shell", "Neue Spiel-Shell – halten › Spiel-Shell aktualisieren"),
                                  icon: "arrow.up.circle", color: Theme.accent))
        } else if facts.newNxnative {
            hints.append(GameHint(text: L("New nxnative \(GameBuilder.shellTag) – hold › Rebuild", "Neues nxnative \(GameBuilder.shellTag) – halten › Neu bauen"),
                                  icon: "arrow.up.circle", color: Theme.accent))
        }
        if game.state == .ready, game.lastError != nil {   // last rebuild failed, the installed version still works
            hints.append(GameHint(text: L("Last rebuild failed – this is the previous build (see Logs)", "Letzter Neubau gescheitert – es läuft der vorige Stand (siehe Logs)"),
                                  icon: "exclamationmark.triangle", color: .orange))
        }
        if !building, !facts.missingVersions.isEmpty {
            hints.append(GameHint(text: L("Profile also needs: ", "Profil braucht zusätzlich: ")
                                  + facts.missingVersions.map { $0 == 0 ? L("base game", "Basisspiel") : "Update v\($0)" }.joined(separator: ", "),
                                  icon: "square.stack.3d.up.badge.automatic", color: .orange))
        }
        if !building, !facts.versionMatches {
            hints.append(GameHint(text: L("Needs update \(facts.wantedVersion) – graphics may break", "Braucht Update \(facts.wantedVersion) – Grafik kann kaputt sein"),
                                  icon: "exclamationmark.triangle.fill", color: .orange))
        }
        if facts.experimental {
            hints.append(GameHint(text: L("Experimental (no profile)", "Experimentell (ohne Profil)"), icon: "flask.fill", color: .orange))
            if facts.guessedMemory {
                hints.append(GameHint(text: L("Memory layout guessed (nxnative checks it on a Mac) – black screen possible",
                                              "Speicher-Layout geraten (nxnative prüft es auf einem Mac) – schwarzer Bildschirm möglich"),
                                      icon: "memorychip", color: .orange))
            }
        } else if let alias = facts.alias {
            hints.append(GameHint(text: L("Profile \(alias) (same game build, other region)", "Profil \(alias) (gleicher Spiel-Build, andere Region)"),
                                  icon: "globe", color: .secondary))
        }
        return hints
    }
}

struct GameHintList: View {
    let hints: [GameHint]

    var body: some View {
        ForEach(hints) { hint in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: hint.icon).frame(width: 18)   // same width: all texts start aligned
                Text(hint.text)
            }
                .font(.caption2)
                .foregroundStyle(hint.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// State of a game: build progress, shader capture, ready, error.
struct GameStatusView: View {
    let game: GameEntry
    let captured: Int
    /// This game is the one being built right now
    let live: Bool
    /// Do not show "Ready" before the first start in LiveContainer (the note is for that)
    var prepared = true
    var errorLines = 2

    var body: some View {
        switch game.state {
        case .building, .buildingFinal:
            let idle = game.state == .building ? L("Building …", "Baue …") : L("Finishing …", "Stelle fertig …")
            Group {
                if live { BuildProgressText(progress: GameBuilder.shared.live, idle: idle) } else { Text(idle) }
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(3)
        case .needsCapture:
            VStack(alignment: .leading, spacing: 4) {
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
            if prepared {
                Label(L("Ready", "Bereit"), systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.green)
            }
        case .failed:
            Text(game.lastError ?? L("Build failed", "Build fehlgeschlagen"))
                .font(.caption)
                .foregroundStyle(Theme.danger)
                .lineLimit(errorLines)
        }
    }
}

private struct BuildProgressText: View {
    @ObservedObject var progress: BuildProgress
    let idle: String
    var body: some View { Text(progress.text ?? idle) }
}

extension GameEntry {
    /// "v65536 · 2 DLC" or empty
    func versionLine(dlc: Int) -> String {
        [(version ?? 0) > 0 ? "v\(version ?? 0)" : nil, dlc > 0 ? "\(dlc) DLC" : nil].compactMap { $0 }.joined(separator: " · ")
    }
}
