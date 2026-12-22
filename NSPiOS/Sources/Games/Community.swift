import Foundation
import SwiftUI

/// Community-Kataloge pro Spiel, automatisch nach Titel-ID / Name:
/// - Cheats: switch-cheats-db (HamletDuFromage, Spiegel der GBAtemp-Datenbank und der 60-FPS/Auflösungs-Cheats von
///   ChanseyIsTheBest) – cheats/<Titel-ID>.json, je Build-ID des Programms.
/// - Mods: GameBanana (Spiel per Name gesucht, Mod-Liste nach Downloads, ZIP-Dateien direkt installierbar).
enum Community {
    static let cheatsURL = "https://raw.githubusercontent.com/HamletDuFromage/switch-cheats-db/master/cheats/"
    static let gameBananaAPI = "https://gamebanana.com/apiv11"
    /// Name des Mods, in dem ausgewählte Community-Cheats landen
    static let cheatModName = "Community-Cheats"

    struct Cheat: Identifiable, Hashable {
        let name: String
        let code: String
        var id: String { name }
        /// Name ohne Klammern, so wie ihn die Shell führt
        var title: String { name.trimmingCharacters(in: CharacterSet(charactersIn: "[]{}")) }
        /// stellt die Bildrate ein (60 fps, Standard 30 fps …)
        var isFrameRate: Bool { name.lowercased().contains("fps") }
        /// schaltet das Spiel auf 60 fps
        var is60FPS: Bool { name.range(of: #"(?<!\d)60\s*fps"#, options: [.regularExpression, .caseInsensitive]) != nil }
        /// 60 fps, Auflösung, Grafik
        var isGraphics: Bool {
            let n = name.lowercased()
            return ["fps", "resolution", "res ", "gfx", "graphic", "dynamic res", "aa]", "anti-alias", "lod", "shadow"]
                .contains { n.contains($0) }
        }
    }

    struct GBGame: Hashable {
        let id: Int
        let name: String
    }

    struct GBMod: Identifiable, Hashable {
        let id: Int
        let name: String
        let category: String
        let views: Int
        let thumbnail: URL?
        let page: URL?
    }

    struct GBFile: Identifiable, Hashable {
        let id: Int
        let name: String
        let size: Int
        let url: URL
        var fileExtension: String { (name as NSString).pathExtension.lowercased() }
        /// ZIP immer; RAR, 7z … über die libarchive des Systems
        var isInstallable: Bool { fileExtension == "zip" || (Archive.canOpen(URL(fileURLWithPath: name)) && Archive.isAvailable) }
    }

    enum Failure: LocalizedError {
        case http(Int)
        case notZip(String)
        var errorDescription: String? {
            switch self {
            case .http(let code): return L("Server answered HTTP \(code).", "Server antwortet mit HTTP \(code).")
            case .notZip(let name):
                return L("\(name) can't be unpacked here – open it on GameBanana and import it by hand.",
                         "\(name) lässt sich hier nicht entpacken – auf GameBanana öffnen und von Hand importieren.")
            }
        }
    }

    // MARK: - Build-ID

    /// Build-ID des Hauptprogramms (NSO „main“, Bytes 0x40…0x47) wie in Cheat-Dateinamen: 16 Hex-Zeichen, groß.
    static func buildID(of game: GameEntry) -> String? {
        let candidates = [URL(fileURLWithPath: game.exefsPath), GameLibrary.savedExeFS(game.titleID)]
        for exefs in candidates {
            guard let handle = try? FileHandle(forReadingFrom: exefs.appendingPathComponent("main")) else { continue }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: 0x48), head.count == 0x48,
                  head.prefix(4) == Data("NSO0".utf8) else { continue }
            return head.subdata(in: 0x40..<0x48).map { String(format: "%02X", $0) }.joined()
        }
        return nil
    }

    // MARK: - Laden

    private static func json(_ url: URL) async throws -> Any {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("NSPiOS", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode == 404 { return [String: Any]() }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw Failure.http(http.statusCode) }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Alle Cheats eines Spiels, je Build-ID.
    static func cheats(titleID: String) async throws -> [String: [Cheat]] {
        guard let url = URL(string: cheatsURL + titleID.uppercased() + ".json"),
              let dict = try await json(url) as? [String: Any] else { return [:] }
        var result: [String: [Cheat]] = [:]
        for (bid, value) in dict {
            guard bid.count == 16, let entries = value as? [String: String] else { continue }
            result[bid.uppercased()] = entries.map { Cheat(name: $0.key, code: $0.value) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return result
    }

    /// Das Switch-Spiel auf GameBanana zum Namen.
    static func gameBananaGame(named name: String) async throws -> GBGame? {
        var components = URLComponents(string: gameBananaAPI + "/Util/Search/Results")!
        components.queryItems = [URLQueryItem(name: "_sModelName", value: "Game"),
                                 URLQueryItem(name: "_sSearchString", value: name),
                                 URLQueryItem(name: "_nPage", value: "1")]
        guard let url = components.url,
              let records = (try await json(url) as? [String: Any])?["_aRecords"] as? [[String: Any]] else { return nil }
        let games = records.compactMap { r -> GBGame? in
            guard let id = r["_idRow"] as? Int, let n = r["_sName"] as? String else { return nil }
            return GBGame(id: id, name: n)
        }
        func base(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "(switch)", with: "").replacingOccurrences(of: "(nintendo switch)", with: "")
                .filter { $0.isLetter || $0.isNumber }
        }
        let wanted = base(name)
        let isSwitch: (GBGame) -> Bool = { $0.name.lowercased().contains("switch") }
        return games.first { isSwitch($0) && base($0.name) == wanted }
            ?? games.first { base($0.name) == wanted && !$0.name.contains("(") }
            ?? games.first { isSwitch($0) && base($0.name).hasPrefix(wanted) }
    }

    static func gameBananaMods(gameID: Int, page: Int = 1) async throws -> (mods: [GBMod], complete: Bool) {
        var components = URLComponents(string: gameBananaAPI + "/Mod/Index")!
        components.queryItems = [URLQueryItem(name: "_nPerpage", value: "50"),
                                 URLQueryItem(name: "_nPage", value: String(page)),
                                 URLQueryItem(name: "_aFilters[Generic_Game]", value: String(gameID)),
                                 URLQueryItem(name: "_sSort", value: "Generic_MostDownloaded")]
        guard let url = components.url, let dict = try await json(url) as? [String: Any] else { return ([], true) }
        let records = dict["_aRecords"] as? [[String: Any]] ?? []
        let mods = records.compactMap { r -> GBMod? in
            guard let id = r["_idRow"] as? Int, let name = r["_sName"] as? String else { return nil }
            var thumb: URL?
            if let image = ((r["_aPreviewMedia"] as? [String: Any])?["_aImages"] as? [[String: Any]])?.first,
               let base = image["_sBaseUrl"] as? String {
                let file = image["_sFile220"] as? String ?? image["_sFile100"] as? String ?? image["_sFile"] as? String
                thumb = file.flatMap { URL(string: base + "/" + $0) }
            }
            return GBMod(id: id, name: name,
                         category: (r["_aRootCategory"] as? [String: Any])?["_sName"] as? String ?? "",
                         views: r["_nViewCount"] as? Int ?? 0,
                         thumbnail: thumb,
                         page: (r["_sProfileUrl"] as? String).flatMap(URL.init(string:)))
        }
        let complete = ((dict["_aMetadata"] as? [String: Any])?["_bIsComplete"] as? Bool) ?? true
        return (mods, complete)
    }

    static func gameBananaFiles(modID: Int) async throws -> [GBFile] {
        guard let url = URL(string: gameBananaAPI + "/Mod/\(modID)?_csvProperties=_aFiles"),
              let files = (try await json(url) as? [String: Any])?["_aFiles"] as? [[String: Any]] else { return [] }
        return files.compactMap { f in
            guard let id = f["_idRow"] as? Int, let name = f["_sFile"] as? String,
                  let link = (f["_sDownloadUrl"] as? String).flatMap(URL.init(string:)) else { return nil }
            return GBFile(id: id, name: name, size: f["_nFilesize"] as? Int ?? 0, url: link)
        }
    }

    /// Lädt eine ZIP-Datei und importiert sie als Mod (Name = Mod-Name auf GameBanana).
    static func install(_ file: GBFile, modName: String, titleID: String) async throws -> [String] {
        guard file.isInstallable else { throw Failure.notZip(file.name) }
        var request = URLRequest(url: file.url, timeoutInterval: 120)
        request.setValue("NSPiOS", forHTTPHeaderField: "User-Agent")
        let (temp, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw Failure.http(http.statusCode) }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("gb-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let clean = modName.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
        let archive = dir.appendingPathComponent((clean.isEmpty ? "Mod" : clean) + "." + file.fileExtension)
        try fm.moveItem(at: temp, to: archive)
        return try ModStore.importMod(titleID, from: archive)
    }

    // MARK: - Cheats als Mod

    static func cheatFile(titleID: String, buildID: String) -> URL {
        ModStore.root(titleID).appendingPathComponent(cheatModName, isDirectory: true)
            .appendingPathComponent("cheats/\(buildID).txt")
    }

    /// Namen der Cheats, die schon im Community-Cheat-Mod stehen.
    static func selectedCheats(titleID: String, buildID: String) -> Set<String> {
        guard let text = try? String(contentsOf: cheatFile(titleID: titleID, buildID: buildID), encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("[") && $0.hasSuffix("]") })
    }

    /// Cheats einer Atmosphère-Datei: je „[Name]“-Zeile der Code bis zur nächsten.
    static func parse(_ text: String) -> [Cheat] {
        var result: [Cheat] = []
        var name: String?, body: [String] = []
        func flush() { if let name { result.append(Cheat(name: name, code: ([name] + body).joined(separator: "\n"))) } }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if (line.hasPrefix("[") && line.hasSuffix("]")) || (line.hasPrefix("{") && line.hasSuffix("}")) {
                flush(); name = line; body = []
            } else if !line.isEmpty { body.append(line) }
        }
        flush()
        return result
    }

    /// Die Cheats, aus denen der 60-fps-Schalter wählt: die der Datenbank, ohne Internet die schon gespeicherten.
    static func ownCheats(titleID: String, buildID: String) async -> [Cheat] {
        if let own = try? await cheats(titleID: titleID)[buildID], !own.isEmpty { return own }
        return parse((try? String(contentsOf: cheatFile(titleID: titleID, buildID: buildID), encoding: .utf8)) ?? "")
    }

    /// Der 60-fps-Code dieser Spielversion (der kürzeste Name ist der ohne Zusätze wie „nur Zwischensequenzen“).
    static func fps60(in own: [Cheat]) -> Cheat? { own.filter(\.is60FPS).min { $0.name.count < $1.name.count } }

    static func fps60Enabled(titleID: String, buildID: String, own: [Cheat]) -> Bool {
        guard let cheat = fps60(in: own), ModStore.list(titleID).contains(where: { $0.name == cheatModName && $0.enabled }) else { return false }
        return selectedCheats(titleID: titleID, buildID: buildID).contains(cheat.name)
    }

    /// 60 fps nur für dieses Spiel an/aus. Andere ausgewählte Cheats bleiben, andere Bildraten-Codes gehen dabei aus.
    static func setFPS60(_ on: Bool, titleID: String, buildID: String, own: [Cheat]) throws {
        let selected = selectedCheats(titleID: titleID, buildID: buildID)
        var wanted = own.filter { selected.contains($0.name) && !$0.isFrameRate }
        if on, let cheat = fps60(in: own) { wanted.append(cheat) }
        try saveCheats(wanted, titleID: titleID, buildID: buildID)
    }

    /// Schreibt die ausgewählten Cheats als <BuildID>.txt in den Mod „Community-Cheats“ (leer → Mod entfernt).
    static func saveCheats(_ cheats: [Cheat], titleID: String, buildID: String) throws {
        let fm = FileManager.default
        let file = cheatFile(titleID: titleID, buildID: buildID)
        if cheats.isEmpty {
            try? fm.removeItem(at: file)
            let dir = file.deletingLastPathComponent()
            if ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).isEmpty {
                ModStore.delete(titleID, cheatModName)
            }
            return
        }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = cheats.map { cheat -> String in
            let body = cheat.code.trimmingCharacters(in: .whitespacesAndNewlines)
            return body.hasPrefix("[") || body.hasPrefix("{") ? body : cheat.name + "\n" + body
        }.joined(separator: "\n\n") + "\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        ModStore.setEnabled(titleID, cheatModName, true)
    }
}

// MARK: - Ansichten

/// Abschnitt im Mods-Blatt: Community-Cheats und GameBanana-Mods für dieses Spiel, automatisch geladen.
struct CommunitySection: View {
    let game: GameEntry
    /// Cheats: gelten beim nächsten Start
    var cheatsChanged: () -> Void
    /// Mods: brauchen einen Neubau
    var modsChanged: () -> Void
    @State private var cheats: [String: [Community.Cheat]]?
    @State private var gbGame: Community.GBGame??
    @State private var modCount: String?
    @State private var buildID: String?

    private var matching: [Community.Cheat] { buildID.flatMap { cheats?[$0] } ?? [] }

    var body: some View {
        Section {
            NavigationLink {
                CommunityCheatsView(game: game, buildID: buildID, cheats: cheats ?? [:], changed: cheatsChanged)
            } label: {
                row(icon: "wand.and.stars", title: L("Cheats & 60 fps", "Cheats & 60 fps"), detail: cheatDetail)
            }
            .disabled(cheats == nil)

            if case .some(.some(let gb)) = gbGame {
                NavigationLink {
                    CommunityModsView(game: game, gbGame: gb, changed: modsChanged)
                } label: {
                    row(icon: "shippingbox", title: L("Mods on GameBanana", "Mods auf GameBanana"),
                        detail: modCount.map { L("\($0) mods", "\($0) Mods") } ?? "…")
                }
            } else {
                row(icon: "shippingbox", title: L("Mods on GameBanana", "Mods auf GameBanana"),
                    detail: gbGame == nil ? "…" : L("game not found", "Spiel nicht gefunden"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Community")
        } footer: {
            Text(L("Loaded automatically: cheats from switch-cheats-db (incl. 60 fps/resolution codes) for your game version, mods from GameBanana. All credits go to their authors.",
                   "Automatisch geladen: Cheats aus switch-cheats-db (inkl. 60-fps-/Auflösungs-Codes) für deine Spielversion, Mods von GameBanana. Alle Credits an die jeweiligen Autoren."))
        }
        .listRowBackground(Theme.rowBackground)
        .task { await load() }
    }

    private var cheatDetail: String {
        guard let cheats else { return "…" }
        if cheats.isEmpty { return L("none", "keine") }
        if !matching.isEmpty { return L("\(matching.count) for your version", "\(matching.count) für deine Version") }
        return L("only for other versions", "nur für andere Versionen")
    }

    private func row(icon: String, title: String, detail: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Text(detail).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func load() async {
        buildID = Community.buildID(of: game)
        async let c = try? Community.cheats(titleID: game.titleID)
        async let g = try? Community.gameBananaGame(named: game.name)
        cheats = await c ?? [:]
        let found: Community.GBGame? = await g
        gbGame = .some(found)
        if let found, let first = try? await Community.gameBananaMods(gameID: found.id) {
            modCount = first.complete ? "\(first.mods.count)" : "\(first.mods.count)+"
        }
    }
}

struct CommunityCheatsView: View {
    let game: GameEntry
    let buildID: String?
    let cheats: [String: [Community.Cheat]]
    var changed: () -> Void
    @State private var selected: Set<String> = []
    @State private var showAll = false
    @State private var error: String?

    private var own: [Community.Cheat] { buildID.flatMap { cheats[$0] } ?? [] }

    var body: some View {
        List {
            if let buildID {
                Section {
                    Text(L("Your version: build \(buildID)", "Deine Version: Build \(buildID)"))
                        .font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .listRowBackground(Theme.rowBackground)
            }
            if own.isEmpty {
                Section {
                    Text(cheats.isEmpty
                         ? L("No cheats for this game in the database.", "Keine Cheats für dieses Spiel in der Datenbank.")
                         : L("No cheats for your game version. Cheats are made for one build – the ones below are for other versions and will not work.",
                             "Keine Cheats für deine Spielversion. Cheats gelten nur für einen Build – die unten sind für andere Versionen und funktionieren nicht."))
                        .foregroundStyle(.secondary)
                }
                .listRowBackground(Theme.rowBackground)
            }
            let graphics = own.filter(\.isGraphics)
            if !graphics.isEmpty {
                Section(L("60 fps & graphics", "60 fps & Grafik")) { ForEach(graphics) { toggle($0) } }
                    .listRowBackground(Theme.rowBackground)
            }
            let gameplay = own.filter { !$0.isGraphics }
            if !gameplay.isEmpty {
                Section(L("Gameplay", "Gameplay")) { ForEach(gameplay) { toggle($0) } }
                    .listRowBackground(Theme.rowBackground)
            }
            if own.isEmpty, !cheats.isEmpty {
                Section(L("Other versions", "Andere Versionen")) {
                    ForEach(cheats.keys.sorted(), id: \.self) { bid in
                        Text("\(bid): \(cheats[bid]?.count ?? 0)").font(.caption.monospaced())
                    }
                }
                .listRowBackground(Theme.rowBackground)
            }
            Section {
                EmptyView()
            } footer: {
                Text(L("Cheats apply at the next start, no rebuild needed. On iPhone the game code is signed: cheats that rewrite code (some 60 fps codes) may have no effect – code patches (.pchtxt) work instead.",
                       "Cheats gelten beim nächsten Start, ohne Neubau. Auf dem iPhone ist der Spielcode signiert: Cheats, die Code umschreiben (manche 60-fps-Codes), wirken evtl. nicht – Code-Patches (.pchtxt) dagegen schon."))
            }
        }
        .scrollContentBackground(.hidden)
        .background { AmbientBackground() }
        .navigationTitle(L("Cheats", "Cheats"))
        .onAppear {
            if let buildID { selected = Community.selectedCheats(titleID: game.titleID, buildID: buildID) }
        }
        .alert(L("Error", "Fehler"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func toggle(_ cheat: Community.Cheat) -> some View {
        Toggle(isOn: Binding(
            get: { selected.contains(cheat.name) },
            set: { on in
                if on { selected.insert(cheat.name) } else { selected.remove(cheat.name) }
                save()
            })) {
            Text(cheat.name.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        }
        .tint(Theme.accent)
    }

    private func save() {
        guard let buildID else { return }
        do {
            try Community.saveCheats(own.filter { selected.contains($0.name) }, titleID: game.titleID, buildID: buildID)
            changed()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct CommunityModsView: View {
    let game: GameEntry
    let gbGame: Community.GBGame
    var changed: () -> Void
    @State private var mods: [Community.GBMod] = []
    @State private var page = 1
    @State private var complete = false
    @State private var loading = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(mods) { mod in
                    NavigationLink {
                        CommunityModFilesView(game: game, mod: mod, changed: changed)
                    } label: {
                        HStack(spacing: 12) {
                            AsyncImage(url: mod.thumbnail) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Color.secondary.opacity(0.15)
                            }
                            .frame(width: 64, height: 40)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mod.name).lineLimit(2)
                                Text("\(mod.category) · \(mod.views) \(L("views", "Aufrufe"))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !complete {
                    Button(loading ? L("Loading …", "Lade …") : L("More", "Mehr")) { Task { await load() } }
                        .disabled(loading)
                }
            } footer: {
                Text(L("GameBanana: \(gbGame.name). ZIP, RAR and 7z install with one tap; romfs mods and code patches need a rebuild.",
                       "GameBanana: \(gbGame.name). ZIP, RAR und 7z installieren mit einem Tipp; romfs-Mods und Code-Patches brauchen einen Neubau."))
            }
            .listRowBackground(Theme.rowBackground)
        }
        .scrollContentBackground(.hidden)
        .background { AmbientBackground() }
        .navigationTitle("GameBanana")
        .task { if mods.isEmpty { await load() } }
        .alert(L("Error", "Fehler"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let result = try await Community.gameBananaMods(gameID: gbGame.id, page: page)
            mods += result.mods.filter { m in !mods.contains(where: { $0.id == m.id }) }
            complete = result.complete || result.mods.isEmpty
            page += 1
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct CommunityModFilesView: View {
    let game: GameEntry
    let mod: Community.GBMod
    var changed: () -> Void
    @State private var files: [Community.GBFile]?
    @State private var installing: Int?
    @State private var message: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                if let files {
                    if files.isEmpty { Text(L("No files.", "Keine Dateien.")).foregroundStyle(.secondary) }
                    ForEach(files) { file in
                        Button {
                            Task { await install(file) }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(file.name).lineLimit(2)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
                                         + (file.isInstallable ? "" : " · " + L("open on GameBanana", "auf GameBanana öffnen")))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if installing == file.id {
                                    ProgressView()
                                } else {
                                    Image(systemName: file.isInstallable ? "arrow.down.circle" : "safari")
                                }
                            }
                        }
                        .disabled(installing != nil)
                    }
                } else {
                    ProgressView()
                }
            } header: {
                Text(mod.name)
            }
            .listRowBackground(Theme.rowBackground)
            if let page = mod.page {
                Section {
                    Button(L("Open on GameBanana", "Auf GameBanana öffnen")) { openURL(page) }
                }
                .listRowBackground(Theme.rowBackground)
            }
        }
        .scrollContentBackground(.hidden)
        .background { AmbientBackground() }
        .navigationTitle(L("Files", "Dateien"))
        .task { files = (try? await Community.gameBananaFiles(modID: mod.id)) ?? [] }
        .alert("Mods", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private func install(_ file: Community.GBFile) async {
        guard file.isInstallable else {
            if let page = mod.page { openURL(page) }
            return
        }
        installing = file.id
        defer { installing = nil }
        do {
            let names = try await Community.install(file, modName: mod.name, titleID: game.titleID)
            changed()
            message = L("Installed: \(names.joined(separator: ", ")). Rebuild the game to use romfs mods and code patches.",
                        "Installiert: \(names.joined(separator: ", ")). Für romfs-Mods und Code-Patches das Spiel neu bauen.")
        } catch {
            message = error.localizedDescription
        }
    }
}
