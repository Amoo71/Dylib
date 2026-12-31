import SwiftUI

/// All games with an nxnative profile (from the built-in index): searchable, with status and required version.
struct SupportedGamesView: View {
    @ObservedObject private var library = GameLibrary.shared
    @State private var query = ""
    @State private var filter = Filter.native

    enum Filter: String, CaseIterable, Identifiable {
        case native, all, mine
        var id: String { rawValue }
        var title: String {
            switch self {
            case .native: return L("Native", "Nativ")
            case .all: return L("All", "Alle")
            case .mine: return L("Mine", "Meine")
            }
        }
    }

    private struct Row: Identifiable {
        let titleID: String
        let info: GameProfileInfo
        var id: String { titleID }
    }

    private var rows: [Row] {
        let mine = Set(library.games.map(\.titleID))
        return GameBuilder.profileIndex
            .map { Row(titleID: $0.key, info: $0.value) }
            .filter { row in
                switch filter {
                case .native: return row.info.status == "ok"
                case .all: return true
                case .mine: return mine.contains(row.titleID)
                }
            }
            .filter { query.isEmpty || $0.info.name.localizedStandardContains(query) || $0.titleID.localizedCaseInsensitiveContains(query) }
            .sorted { $0.info.name.localizedStandardCompare($1.info.name) == .orderedAscending }
    }

    private var nativeCount: Int { GameBuilder.profileIndex.values.filter { $0.status == "ok" }.count }

    var body: some View {
        List {
            Section {
                Picker("", selection: $filter) {
                    ForEach(Filter.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
            } footer: {
                Text(L("\(GameBuilder.profileIndex.count) games with a native profile; nxnative shell \(GameBuilder.shellTag), \(nativeCount) run natively. Games without a profile can be tried experimentally.",
                       "\(GameBuilder.profileIndex.count) Spiele mit nativem Profil; nxnative-Shell \(GameBuilder.shellTag), davon laufen \(nativeCount) nativ. Spiele ohne Profil lassen sich experimentell versuchen."))
            }

            Section {
                ForEach(rows) { row in
                    let installed = library.game(row.titleID) != nil
                    HStack(spacing: 12) {
                        Image(systemName: row.info.status == "ok" ? "checkmark.circle.fill" : "xmark.circle")
                            .foregroundStyle(row.info.status == "ok" ? .green : .secondary)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.info.name).font(.body.weight(.medium)).lineLimit(2)
                            Text(detail(row))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 4)
                        if installed {
                            Image(systemName: "gamecontroller.fill").foregroundStyle(Theme.accent)
                        }
                    }
                    .listRowBackground(Theme.rowBackground)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background { AmbientBackground() }
        .searchable(text: $query, prompt: L("Search games", "Spiele suchen"))
        .navigationTitle(L("Game profiles", "Spielprofile"))
        .overlay {
            if rows.isEmpty { ContentUnavailableView.search(text: query) }
        }
    }

    private func detail(_ row: Row) -> String {
        var parts = [row.titleID]
        switch row.info.status {
        case "ok":
            parts.append(row.info.route == "vulkan-capture" ? L("Vulkan · captures shaders once", "Vulkan · nimmt Shader einmal auf")
                         : row.info.route == "vulkan" ? "Vulkan" : "NVN")
            if row.info.version > 0 {
                parts.append(L("needs update ", "braucht Update ") + (row.info.versionName.isEmpty ? "v\(row.info.version)" : row.info.versionName))
            }
        case "mac_only": parts.append(L("needs a Mac (Oodle)", "braucht einen Mac (Oodle)"))
        case "multi_program": parts.append(L("launcher with several games", "Launcher mit mehreren Spielen"))
        case "gl": parts.append(L("OpenGL – not yet", "OpenGL – noch nicht"))
        default: parts.append(row.info.status)
        }
        return parts.joined(separator: " · ")
    }
}
