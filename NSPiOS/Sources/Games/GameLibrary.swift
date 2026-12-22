import SwiftUI
import UIKit

/// LiveContainer-Umgebung: NSPiOS liegt in `<LC>/Applications/NSPiOS.app`, Spiele werden daneben installiert.
enum LiveContainer {
    static var applicationsDir: URL? {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        guard parent.lastPathComponent == "Applications",
              FileManager.default.isWritableFile(atPath: parent.path) else { return nil }
        return parent
    }

    static var isAvailable: Bool { applicationsDir != nil }

    /// `<LC>/Data/Application` – Datencontainer der Apps in LiveContainer.
    static var dataRoot: URL? {
        applicationsDir?.deletingLastPathComponent().appendingPathComponent("Data/Application", isDirectory: true)
    }

    static func launchURL(bundleName: String) -> URL? {
        var components = URLComponents()
        components.scheme = "livecontainer"
        components.host = "livecontainer-launch"
        components.queryItems = [URLQueryItem(name: "bundle-name", value: bundleName)]
        return components.url
    }
}

enum GameState: String, Codable {
    case building, needsCapture, buildingFinal, ready, failed
}

struct GameEntry: Codable, Identifiable, Hashable {
    var titleID: String
    var name: String
    var exefsPath: String
    var romfsPath: String
    var dataUUID: String
    var state: GameState
    var packerTag: String
    var expectedShaders: Int
    var settings: [String: String] = [:]
    var lastError: String?
    var builtAt: Date?
    /// Anzahl der Shader, mit denen die installierte Version gebaut wurde.
    var builtShaders: Int?
    /// Titelversion der Spieldateien (nil/0 = Basisspiel).
    var version: UInt32?
    /// Früher: "melonx" für Spiele im Emulator MeloNX (nicht mehr unterstützt, solche Einträge werden ignoriert).
    var engine: String?
    /// Braucht den Oodle-Decoder des Spiels (also JIT über StikDebug) – vom Packer erkannt.
    var needsJIT: Bool?
    /// Shell-Datei, mit der die installierte Version gebaut wurde (eigene Shell bei Spielen ohne Profil).
    var builtShell: String?

    var id: String { titleID }
    var bundleName: String { "NSPiOS-\(titleID).app" }
    var program: GameProgram {
        GameProgram(titleID: titleID, exefs: URL(fileURLWithPath: exefsPath), romfs: URL(fileURLWithPath: romfsPath),
                    version: version ?? 0)
    }
}

/// Spielbibliothek: baut, installiert (LiveContainer), nimmt Shader auf, baut fertig, startet.
@MainActor
final class GameLibrary: ObservableObject {
    static let shared = GameLibrary()

    @Published private(set) var games: [GameEntry] = []
    @Published private(set) var captured: [String: Int] = [:]
    @Published var message: String?
    @Published var errorMessage: String?

    private var autoFinishing = Set<String>()
    private var autoFinishFailed: [String: Int] = [:]

    nonisolated static let cleanAfterBuildKey = "gamesCleanAfterBuild"
    nonisolated static let deleteSourceNCAKey = "gamesDeleteSourceNCAs"
    /// Jedes Spiel, das nativ laufen kann, nach dem Entpacken automatisch bauen.
    nonisolated static let autoBuildKey = "gamesAutoBuild"

    init() {
        UserDefaults.standard.register(defaults: [Self.cleanAfterBuildKey: true, Self.autoBuildKey: true])
        load()
    }

    // MARK: - Speicher

    private static func entryURL(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid).appendingPathComponent("game.json")
    }

    /// Spiele, deren Bau in diesem Prozess gerade läuft – ab dem ersten Moment von buildAndInstall, also schon bevor
    /// GameBuilder.running gilt (Mods, Quellen). load() markiert solange nichts als unterbrochen.
    private var activeBuilds: Set<String> = []
    private var buildActive: Bool { !activeBuilds.isEmpty || GameBuilder.shared.running }

    /// Im Hintergrund unterbrochener Bau, der nach dem Laden neu startet.
    private var resumeAfterLoad: String?

    /// Höchstens zweimal hintereinander von selbst fortsetzen (ein Bau, der jedes Mal stirbt, soll nicht endlos laufen).
    private static func mayResume(_ tid: String) -> Bool {
        let key = "autoResume-\(tid)"
        let n = UserDefaults.standard.integer(forKey: key)
        UserDefaults.standard.set(n + 1, forKey: key)
        return n < 2
    }

    func load() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: GameBuilder.gamesRoot, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        let heartbeat = buildActive ? nil : BuildHeartbeat.read()
        if !buildActive { BuildHeartbeat.clear() }
        let loaded: [GameEntry] = dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("game.json")) else { return nil }
            guard var entry = try? decoder.decode(GameEntry.self, from: data), entry.engine == nil else { return nil }
            if !buildActive { recoverInstall(entry) }
            // Beim Start läuft kein Build: steht noch „Baue …“/„Stelle fertig …“ da, wurde die App mittendrin beendet
            // (load() läuft auch bei jedem Öffnen der App und im Spiele-Tab: ein laufender Bau ist NICHT unterbrochen)
            if entry.state == .building || entry.state == .buildingFinal, !buildActive {
                Self.markInterrupted(&entry, installed: installedApp(entry) != nil)
                if let heartbeat, heartbeat.titleID == entry.titleID, heartbeat.background, Self.mayResume(entry.titleID) {
                    resumeAfterLoad = entry.titleID   // im Hintergrund beendet: von selbst neu starten (Schritte im Cache bleiben)
                }
                if let heartbeat, heartbeat.titleID == entry.titleID {
                    entry.lastError = L("The build was interrupted: ", "Der Bau wurde unterbrochen: ") + heartbeat.reason
                        + L(" – Use Rebuild to start it again.", " – Mit „Neu bauen“ neu starten.")
                }
                if let data = try? JSONEncoder().encode(entry) { try? data.write(to: dir.appendingPathComponent("game.json"), options: .atomic) }
            }
            return entry
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if loaded != games { games = loaded }   // unverändert: nichts neu zeichnen
    }

    /// Unterbrochener oder abgebrochener Bau: zurück in einen Zustand, aus dem man weitermachen kann.
    private static func markInterrupted(_ entry: inout GameEntry, installed: Bool) {
        if entry.state == .buildingFinal, installed, entry.program.needsCapture {
            entry.state = .needsCapture   // Aufnahme bleibt, „Mit aufgenommenen Shadern fertigstellen“ geht wieder
        } else if entry.state == .buildingFinal, installed {
            entry.state = .ready
        } else {
            entry.state = .failed
        }
        entry.lastError = L("The build was interrupted (app closed or cancelled). Use Rebuild to start it again.",
                            "Der Bau wurde unterbrochen (App beendet oder abgebrochen). Mit „Neu bauen“ neu starten.")
    }

    /// „Bau abbrechen“: läuft der Packer, bricht er beim nächsten Schritt ab; hängt nur der Zustand, wird er sofort zurückgesetzt.
    func cancelBuild(_ entry: GameEntry) {
        if GameBuilder.shared.running {
            GameBuilder.shared.cancel()
            pendingJobs.removeAll()
            rebuildQueued.removeAll { $0 == entry.titleID }
            return
        }
        guard var current = game(entry.titleID), current.state == .building || current.state == .buildingFinal else { return }
        Self.markInterrupted(&current, installed: installedApp(current) != nil)
        save(current)
        runQueuedRebuild()
    }

    /// Eintrag speichern (von außen).
    func store(_ entry: GameEntry) { save(entry) }

    private func save(_ entry: GameEntry) {
        let url = Self.entryURL(entry.titleID)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(entry) { try? data.write(to: url, options: .atomic) }
        if let i = games.firstIndex(where: { $0.titleID == entry.titleID }) {
            games[i] = entry
        } else {
            games.append(entry)
            games.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    func game(_ tid: String) -> GameEntry? { games.first { $0.titleID == tid } }

    // MARK: - Pfade im Spiel-Container

    func installedApp(_ entry: GameEntry) -> URL? {
        guard let apps = LiveContainer.applicationsDir else { return nil }
        let url = apps.appendingPathComponent(entry.bundleName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Documents-Ordner des Spiels in LiveContainer (UUID aus der installierten Info.plist, sonst die vorab vergebene).
    func documents(_ entry: GameEntry) -> URL? {
        guard let root = LiveContainer.dataRoot else { return nil }
        var uuid = entry.dataUUID
        if let app = installedApp(entry),
           let info = Self.readPlist(app.appendingPathComponent("LCAppInfo.plist")),
           let assigned = info["LCDataUUID"] as? String, !assigned.isEmpty {
            uuid = assigned
        }
        return root.appendingPathComponent(uuid, isDirectory: true).appendingPathComponent("Documents", isDirectory: true)
    }

    nonisolated static func readPlist(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    nonisolated static func writePlist(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
    }

    /// Anzahl der Shader-Module, die die Aufnahme liefern muss (vk_capture.tsv des Profils).
    nonisolated static func expectedShaderCount(_ tid: String) -> Int {
        let tsv = GameBuilder.packerPath.appendingPathComponent("dm/games/\(tid)/vk_capture.tsv")
        let bundled = GameBuilder.bundledPacker?.appendingPathComponent("dm/games/\(tid)/vk_capture.tsv")
        for url in [tsv, bundled].compactMap({ $0 }) {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                return text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") && !$0.isEmpty }.count
            }
        }
        return 0
    }

    // MARK: - Hinzufügen / Bauen

    /// Neues Spiel: Aufnahme-App (ohne Shader) bauen und installieren.
    func add(_ program: GameProgram) async {
        activeBuilds.insert(program.titleID)
        defer {
            activeBuilds.remove(program.titleID)
            runQueuedRebuild()   // auch wenn schon die Analyse scheitert, geht es mit dem nächsten Spiel weiter
        }
        var entry = game(program.titleID) ?? GameEntry(
            titleID: program.titleID, name: program.name,
            exefsPath: program.exefs.path, romfsPath: program.romfs.path,
            dataUUID: UUID().uuidString, state: .building, packerTag: GameBuilder.shellTag,
            expectedShaders: Self.expectedShaderCount(program.titleID))
        entry.exefsPath = program.exefs.path
        entry.romfsPath = program.romfs.path
        entry.version = program.version
        entry.state = .building
        entry.lastError = nil
        save(entry)
        // Ohne nxnative-Profil: erst ein vorläufiges aus den Spieldateien – danach steht auch der Grafikweg fest
        if program.isExperimental {
            do {
                try await GameBuilder.shared.prepareProvisional(program)
            } catch {
                entry.state = .failed
                entry.lastError = error.localizedDescription
                save(entry)
                errorMessage = error.localizedDescription
                return
            }
        }
        // Spiele, die ihre Shader erst beim Laufen erzeugen (Galaxy): erst Aufnahme-Lauf. Alle anderen direkt fertig.
        await buildAndInstall(entry, final: !program.needsCapture)
    }

    /// Baut und installiert. `final == false`: Aufnahme-Lauf (Spiel nimmt beim Start seine Shader auf).
    /// Ordner mit entpackten Spielen (FileStore „Entpackt“).
    nonisolated static var extractedDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Entpackt", isDirectory: true)
    }

    /// Die weiteren Versionen, aus denen das Profil seine Shader hat (Basisspiel / anderes Update), aus den entpackten Ordnern.
    nonisolated static func extraVersionSources(for program: GameProgram) -> [UInt32: GameProgram] {
        let needed = Set(program.extraVersions)
        guard !needed.isEmpty else { return [:] }
        var found: [UInt32: GameProgram] = [:]
        for candidate in availablePrograms(in: extractedDir, allVersions: true)
        where candidate.titleID == program.titleID && needed.contains(candidate.version) && found[candidate.version] == nil {
            found[candidate.version] = candidate
        }
        return found
    }

    /// Benötigte Versionen, die noch fehlen (für den Hinweis auf der Karte).
    nonisolated static func missingVersions(for program: GameProgram) -> [UInt32] {
        let found = extraVersionSources(for: program)
        return program.extraVersions.filter { found[$0] == nil }
    }

    /// Gesicherte ExeFS (Programmcode, klein): Neu bauen geht auch, wenn der entpackte Ordner gelöscht ist.
    nonisolated static func savedExeFS(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid, isDirectory: true).appendingPathComponent("source/exefs", isDirectory: true)
    }

    nonisolated static func keepExeFS(_ program: GameProgram) {
        let target = savedExeFS(program.titleID)
        guard program.exefs.standardizedFileURL != target.standardizedFileURL else { return }
        let fm = FileManager.default
        let temp = target.deletingLastPathComponent().appendingPathComponent("exefs.tmp", isDirectory: true)
        try? fm.removeItem(at: temp)
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: program.exefs, to: temp)
            try? fm.removeItem(at: target)
            try fm.moveItem(at: temp, to: target)
        } catch {
            try? fm.removeItem(at: temp)
        }
    }

    /// Woraus gebaut wird: der entpackte Ordner, sonst gesicherte ExeFS + RomFS des installierten Spiels.
    func sources(_ entry: GameEntry) throws -> GameProgram {
        let fm = FileManager.default
        var program = entry.program
        let exefsOK = fm.fileExists(atPath: program.exefs.appendingPathComponent("main.npdm").path)
        var isDir: ObjCBool = false
        let romfsOK = fm.fileExists(atPath: program.romfs.path, isDirectory: &isDir) && isDir.boolValue
        if exefsOK && romfsOK { return program }

        let saved = Self.savedExeFS(entry.titleID)
        let installedRomFS = installedApp(entry)?.appendingPathComponent("romfs", isDirectory: true)
        let exefs = exefsOK ? program.exefs : (fm.fileExists(atPath: saved.appendingPathComponent("main.npdm").path) ? saved : nil)
        let romfs = romfsOK ? program.romfs : installedRomFS.flatMap { fm.fileExists(atPath: $0.path) ? $0 : nil }
        guard let exefs, let romfs else {
            throw GameBuilderError.pack(L("The extracted game files were deleted. Install an update for this game (it brings its code), or extract the game again.",
                                          "Die entpackten Spieldateien wurden gelöscht. Installiere ein Update für dieses Spiel (bringt seinen Code mit) oder entpacke das Spiel neu."))
        }
        program = GameProgram(titleID: entry.titleID, exefs: exefs, romfs: romfs, version: entry.version ?? 0)
        return program
    }

    /// Spiele, die nach dem laufenden Build neu gebaut werden sollen (z. B. neues DLC).
    private var rebuildQueued: [String] = []

    /// Neu bauen, sobald kein Build läuft (DLC hinzugefügt).
    func scheduleRebuild(_ tid: String) {
        guard let entry = game(tid) else { return }
        if buildActive || jobRunning || entry.state == .building || entry.state == .buildingFinal {
            if !rebuildQueued.contains(tid) { rebuildQueued.append(tid) }
            return
        }
        Task { await rebuild(entry, recapture: false) }
    }

    /// Warteschlange für automatische Arbeit (Spiele bauen, Updates einspielen): nacheinander, nie zwei Builds gleichzeitig.
    private var pendingJobs: [(id: String, run: @MainActor () async -> Void)] = []
    private var jobRunning = false

    func enqueueJob(_ id: String, _ run: @escaping @MainActor () async -> Void) {
        guard !pendingJobs.contains(where: { $0.id == id }) else { return }
        pendingJobs.append((id, run))
        runQueuedRebuild()
    }

    /// Nach dem Entpacken: jedes Programm im Ordner, das nativ laufen kann und noch nicht im Games-Tab ist, bauen.
    func autoAdd(folder: URL) {
        guard UserDefaults.standard.bool(forKey: Self.autoBuildKey) else { return }
        // Neuere Version eines Spiels, das schon in Games ist (z. B. Basisspiel aus NSP, Update als NUP oder
        // schon zusammengeführt): einspielen statt ignorieren – Spielstände bleiben
        for program in GameBuilder.findPrograms(in: folder) {
            guard let existing = game(program.titleID), program.version > (existing.version ?? 0) else { continue }
            enqueueJob("update-\(program.titleID)-\(folder.lastPathComponent)") { [weak self] in
                guard let self, let current = self.game(program.titleID), program.version > (current.version ?? 0) else { return }
                self.message = L("\(current.name): update v\(program.version) – rebuilding", "\(current.name): Update v\(program.version) – wird neu gebaut")
                await self.update(current, with: program)
            }
        }
        for program in GameBuilder.findPrograms(in: folder) where game(program.titleID) == nil {
            guard program.isSupported else {
                message = L("\(program.name): \(program.unsupportedReason ?? "") – not native", "\(program.name): \(program.unsupportedReason ?? "") – nicht nativ")
                continue
            }
            // Das Profil braucht noch eine neuere Version dazu (Wonder: Basisspiel + Update): erst mit ihr bauen
            if let newer = program.extraVersions.filter({ $0 > program.version }).max(), Self.extraVersionSources(for: program)[newer] == nil {
                message = L("\(program.name): its profile also needs update v\(newer) – import it, then it builds on its own",
                            "\(program.name): das Profil braucht zusätzlich Update v\(newer) – importiere es, dann baut es sich selbst")
                continue
            }
            enqueueJob("add-\(program.titleID)") { [weak self] in
                guard let self, self.game(program.titleID) == nil else { return }
                if program.isExperimental {
                    // erst prüfen, ob es nativ geht – sonst keine Karte anlegen, nur kurz Bescheid geben
                    do {
                        try await GameBuilder.shared.prepareProvisional(program)
                    } catch {
                        self.message = "\(program.name): \(error.localizedDescription)"
                        return
                    }
                }
                await self.add(program)
            }
        }
    }

    private func runQueuedRebuild() {
        if buildActive || jobRunning { return }
        if !pendingJobs.isEmpty {
            let job = pendingJobs.removeFirst()
            jobRunning = true
            Task {
                await job.run()
                jobRunning = false
                runQueuedRebuild()
            }
            return
        }
        while !rebuildQueued.isEmpty {
            let tid = rebuildQueued.removeFirst()
            if let entry = game(tid) {
                Task { await rebuild(entry, recapture: false) }
                return
            }
        }
    }

    func buildAndInstall(_ start: GameEntry, final: Bool) async {
        // Oodle-Spiel ohne JIT: erst StikDebug, dann bauen – nicht mitten im Bau wechseln müssen (iOS beendet NSPiOS
        // im Hintergrund). Alle anderen Spiele bauen wie bisher ohne JIT.
        if JIT.gameNeedsJIT(start), !JIT.enabled {
            message = L("\(start.name) needs JIT: StikDebug opens, the build starts when you come back.",
                        "\(start.name) braucht JIT: StikDebug öffnet sich, der Bau startet, sobald du zurückkommst.")
            if start.state == .building || start.state == .buildingFinal {
                var waiting = start   // nicht als „läuft“ stehen lassen, solange nur auf JIT gewartet wird
                waiting.state = final && start.program.needsCapture ? .needsCapture : .failed
                waiting.lastError = L("Waiting for JIT (StikDebug). Enable it, then the build starts by itself – or use Rebuild.",
                                      "Wartet auf JIT (StikDebug). Einschalten, dann startet der Bau von selbst – oder „Neu bauen“.")
                save(waiting)
            }
            JIT.request(rebuild: start.titleID)
            return
        }
        // Läuft schon ein anderer Bau, stellt sich dieser an, statt mit „Es läuft schon ein Build“ zu scheitern
        if GameBuilder.shared.running || activeBuilds.contains(where: { $0 != start.titleID }) {
            save(start)   // die Warteschlange nimmt den gespeicherten Stand
            if !rebuildQueued.contains(start.titleID) { rebuildQueued.append(start.titleID) }
            return
        }
        activeBuilds.insert(start.titleID)
        defer {
            activeBuilds.remove(start.titleID)
            runQueuedRebuild()
        }
        var entry = start
        entry.state = final ? .buildingFinal : .building
        entry.lastError = nil
        save(entry)
        // Mit welchen Shadern gebaut wird: was das Spiel während des Baus noch aufnimmt, bleibt als „neu“ stehen
        let atStart = await capturedNames(entry, live: true)
        do {
            let capture = final && entry.program.needsCapture ? try keepCapture(entry) : nil
            let nvnCapture = entry.program.isExperimental ? await keepNVNCapture(entry) : nil
            let program = try sources(entry)
            // Mods: romfs-Ebenen und Code-Patches (60 fps, Fixes) fließen vor dem Packen ein
            let modded = try await ModStore.applyForBuild(program)
            let app = try await GameBuilder.shared.build(modded.program, noShaders: !final, vkCapture: capture, nvnCapture: nvnCapture,
                                                         extraVersions: Self.extraVersionSources(for: program))
            Self.keepExeFS(program)
            if let report = modded.report { NSLog("NSPiOS mods for \(entry.titleID): \(report)") }
            if entry.expectedShaders == 0 { entry.expectedShaders = Self.expectedShaderCount(entry.titleID) }
            try install(app, entry: entry)
            entry.state = final ? .ready : .needsCapture
            UserDefaults.standard.removeObject(forKey: "autoResume-\(entry.titleID)")
            entry.builtShaders = final ? atStart.intersection(await capturedNames(entry, live: true))
                .union(await capturedNames(entry, live: false)).count : nil   // gesichert: auch, was der Packer selbst fand
            entry.packerTag = GameBuilder.shellTag
            entry.builtShell = entry.program.isExperimental ? (GameBuilder.ownShell?.file ?? GameBuilder.shellFile) : GameBuilder.shellFile
            entry.builtAt = Date()
            save(entry)
            let count = await capturedNames(entry, live: true).count
            if captured[entry.titleID] != count { captured[entry.titleID] = count }
            try writeEnvironment(entry)
            message = final
                ? L("\(entry.name) is ready", "\(entry.name) ist bereit")
                : L("Start \(entry.name) once to capture its shaders", "\(entry.name) einmal starten, um die Shader aufzunehmen")
            if UserDefaults.standard.bool(forKey: Self.cleanAfterBuildKey) {
                await cleanUp(entry, deleteNCAs: final && UserDefaults.standard.bool(forKey: Self.deleteSourceNCAKey))
            }
        } catch {
            if start.state == .ready, installedApp(entry) != nil {
                entry.state = .ready   // Neubau gescheitert, das bisherige Spiel ist noch da und läuft
            } else {
                entry.state = final && entry.program.needsCapture ? .needsCapture : .failed
            }
            entry.lastError = error.localizedDescription
            entry.needsJIT = JIT.needsJIT(entry.lastError) ? true : nil
            save(entry)
            errorMessage = error.localizedDescription
        }
    }

    /// Spiele ohne Profil: Shader, die die Shell beim Spielen nicht in ihrer Tabelle fand (DM_NVN_SHDUMP=nvncap,
    /// je <key>.ctl + <key>.code), in NSPiOS sichern; der Neubau übersetzt sie mit (packer.py add_nvn_capture).
    /// Hat der Bau Unreal-Pakete gesehen, die nur der Decoder des Spiels entpackt (Oodle)? nvncap/oodle_packages.txt
    /// (vom Packer) oder die Shader-Suche des letzten Baus (<Ordner>/<ID>_pack/shader_probe.txt) nennt DM_OODLE_UE3.
    nonisolated static func hasOodlePackages(_ titleID: String) -> Bool {
        let fm = FileManager.default
        let game = GameBuilder.gamesRoot.appendingPathComponent(titleID)
        if fm.fileExists(atPath: game.appendingPathComponent("nvncap/oodle_packages.txt").path) { return true }
        for dir in (try? fm.contentsOfDirectory(at: game, includingPropertiesForKeys: nil)) ?? [] {
            let probe = dir.appendingPathComponent("\(titleID)_pack/shader_probe.txt")
            if let text = try? String(contentsOf: probe, encoding: .utf8), text.contains("DM_OODLE_UE3") { return true }
        }
        return false
    }

    private func keepNVNCapture(_ entry: GameEntry) async -> URL? {
        let keep = GameBuilder.gamesRoot.appendingPathComponent(entry.titleID).appendingPathComponent("nvncap", isDirectory: true)
        let live = documents(entry)?.appendingPathComponent("nvncap", isDirectory: true)
        // Zehntausende kleine Dateien: im Hintergrund, sonst steht die Oberfläche
        return await Task.detached(priority: .userInitiated) { () -> URL? in
            let fm = FileManager.default
            if let live, let files = try? fm.contentsOfDirectory(atPath: live.path) {
                try? fm.createDirectory(at: keep, withIntermediateDirectories: true)
                let have = Set((try? fm.contentsOfDirectory(atPath: keep.path)) ?? [])
                for name in files where (name.hasSuffix(".ctl") || name.hasSuffix(".code")) && !have.contains(name) {
                    try? fm.copyItem(at: live.appendingPathComponent(name), to: keep.appendingPathComponent(name))
                }
            }
            return fm.fileExists(atPath: keep.path) ? keep : nil
        }.value
    }

    /// Sichert die Aufnahme in NSPiOS (für schnelle Neubauten ohne erneutes Aufnehmen).
    private func keepCapture(_ entry: GameEntry) throws -> URL {
        let keep = GameBuilder.gamesRoot.appendingPathComponent(entry.titleID).appendingPathComponent("vkcap", isDirectory: true)
        let fm = FileManager.default
        if let docs = documents(entry) {
            let live = docs.appendingPathComponent("vkcap", isDirectory: true)
            if let files = try? fm.contentsOfDirectory(at: live, includingPropertiesForKeys: nil) {
                try fm.createDirectory(at: keep, withIntermediateDirectories: true)
                for file in files where file.pathExtension == "spv" {
                    let target = keep.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: target.path) { try fm.copyItem(at: file, to: target) }
                }
            }
        }
        let count = (try? fm.contentsOfDirectory(atPath: keep.path))?.filter { $0.hasSuffix(".spv") }.count ?? 0
        guard count > 0 else {
            throw GameBuilderError.pack(L("No captured shaders yet – start the game once.", "Noch keine Shader aufgenommen – starte das Spiel einmal."))
        }
        return keep
    }

    /// Verschiebt die gebaute App nach LiveContainer und behält Datencontainer & LiveContainer-Einträge.
    private func install(_ app: URL, entry: GameEntry) throws {
        guard let apps = LiveContainer.applicationsDir else {
            throw GameBuilderError.pack(L("Installing needs LiveContainer.", "Zum Installieren wird LiveContainer benötigt."))
        }
        let fm = FileManager.default
        let target = apps.appendingPathComponent(entry.bundleName, isDirectory: true)
        let plistURL = app.appendingPathComponent("Info.plist")
        var plist = Self.readPlist(plistURL) ?? [:]
        plist["CFBundleDisplayName"] = entry.name
        Self.writeIcon(for: entry, into: app, plist: &plist)
        try Self.writePlist(plist, to: plistURL)
        GameTVHook.install(into: app)   // TV + Controller → iPhone-Bildschirm schwarz (NSPiOSTV)

        let previous = Self.readPlist(target.appendingPathComponent("LCAppInfo.plist"))
        try writeLiveContainerInfo(in: app, previous: previous, entry: entry,
                                   bundleID: plist["CFBundleIdentifier"] as? String)

        // Das installierte Spiel erst löschen, wenn das neue liegt: sein RomFS kann die einzige Kopie der Spieldaten sein
        let backup = Self.backupURL(target)
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: backup)
            try fm.moveItem(at: target, to: backup)
        }
        do {
            try fm.moveItem(at: app, to: target)
        } catch {
            if fm.fileExists(atPath: backup.path) {
                try? fm.removeItem(at: target)
                try? fm.moveItem(at: backup, to: target)
            }
            throw error
        }
        try? fm.removeItem(at: backup)
        Self.resetShaderPrep(target: target, entry: entry)
    }

    private static func backupURL(_ target: URL) -> URL { target.appendingPathExtension("old") }

    /// NSPiOS mitten im Austausch beendet: das alte Spiel zurückholen bzw. den Rest löschen.
    private func recoverInstall(_ entry: GameEntry) {
        guard let apps = LiveContainer.applicationsDir else { return }
        let fm = FileManager.default
        let target = apps.appendingPathComponent(entry.bundleName, isDirectory: true), backup = Self.backupURL(target)
        guard fm.fileExists(atPath: backup.path) else { return }
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: backup) } else { try? fm.moveItem(at: backup, to: target) }
    }

    /// Neues Paket → beim nächsten Spielstart die Shader-Vorbereitung wieder zeigen. Die Shell merkt sich „fertig“ in
    /// Library/Caches des Datencontainers nach Name + Größe der Bibliothek; die bleibt bei einem neuen Build oft gleich,
    /// dann wurde die Vorbereitung übersprungen. Schon kompilierte Shader kommen aus dem System-Cache (< 1 ms je Shader).
    /// `full`: auch Metals Shader-Cache des Spiels löschen, damit wirklich alles neu kompiliert wird (Menü „Shader neu laden“).
    @discardableResult
    private static func resetShaderPrep(target: URL, entry: GameEntry, full: Bool = false) -> Int {
        let info = readPlist(target.appendingPathComponent("LCAppInfo.plist")) ?? [:]
        let uuid = (info["LCDataUUID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? entry.dataUUID
        guard let dataRoot = LiveContainer.dataRoot else { return 0 }
        let caches = dataRoot.appendingPathComponent(uuid, isDirectory: true).appendingPathComponent("Library/Caches", isDirectory: true)
        let fm = FileManager.default
        var removed = 0
        for name in (try? fm.contentsOfDirectory(atPath: caches.path)) ?? [] {
            let marker = name.hasPrefix("dm_shader_prep_") && name.hasSuffix(".done")
            if marker || (full && name.hasPrefix("com.apple.metal")) {
                if (try? fm.removeItem(at: caches.appendingPathComponent(name))) != nil { removed += 1 }
            }
        }
        if full {   // Metal legt seinen Cache je nach System auch unter Caches/<Bundle-ID>/com.apple.metal ab
            for sub in (try? fm.contentsOfDirectory(atPath: caches.path)) ?? [] {
                let metal = caches.appendingPathComponent(sub, isDirectory: true).appendingPathComponent("com.apple.metal")
                if fm.fileExists(atPath: metal.path), (try? fm.removeItem(at: metal)) != nil { removed += 1 }
            }
            // Sicherung des Caches und der Merker „alles einmal vorbereitet“ (dm_shader_prep.m, keep_dir)
            let kept = caches.deletingLastPathComponent().appendingPathComponent("Application Support/nspios-metal", isDirectory: true)
            if fm.fileExists(atPath: kept.path), (try? fm.removeItem(at: kept)) != nil { removed += 1 }
        }
        return removed
    }

    /// Menü „Shader neu laden“: beim nächsten Start werden alle Shader des Spiels neu vorbereitet (mit Fortschrittsseite).
    func reloadShaders(_ entry: GameEntry) {
        guard let app = installedApp(entry) else {
            message = L("\(entry.name): not installed", "\(entry.name): nicht installiert")
            return
        }
        Self.resetShaderPrep(target: app, entry: entry, full: true)
        message = L("\(entry.name): shaders are prepared again at the next start",
                    "\(entry.name): Shader werden beim nächsten Start neu vorbereitet")
    }

    /// LCAppInfo.plist (Datencontainer) wie LiveContainer selbst – ohne Vorbereitungs-/Signatur-Marker, damit
    /// LiveContainer die neue Binary beim nächsten Start aus seiner Liste vorbereitet und signiert.
    private func writeLiveContainerInfo(in app: URL, previous: [String: Any]?, entry: GameEntry, bundleID: String?,
                                        keepPreparation: Bool = false) throws {
        let fm = FileManager.default
        var lcInfo = previous ?? [:]
        if !keepPreparation {
            for key in Array(lcInfo.keys) where Self.isPreparationKey(key) { lcInfo.removeValue(forKey: key) }
        }
        let dataUUID = (lcInfo["LCDataUUID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? entry.dataUUID
        lcInfo["LCDataUUID"] = dataUUID
        var containers = lcInfo["LCContainers"] as? [[String: Any]] ?? []
        if !containers.contains(where: { ($0["folderName"] as? String) == dataUUID }) {
            containers.insert(["folderName": dataUUID, "name": entry.name], at: 0)
        }
        lcInfo["LCContainers"] = containers
        try Self.writePlist(lcInfo, to: app.appendingPathComponent("LCAppInfo.plist"))

        // Datencontainer mit LCContainerInfo.plist, wie LiveContainer ihn anlegt
        if let dataRoot = LiveContainer.dataRoot {
            let container = dataRoot.appendingPathComponent(dataUUID, isDirectory: true)
            try fm.createDirectory(at: container.appendingPathComponent("Documents"), withIntermediateDirectories: true)
            let infoURL = container.appendingPathComponent("LCContainerInfo.plist")
            if !fm.fileExists(atPath: infoURL.path) {
                try Self.writePlist([
                    "appIdentifier": bundleID ?? "org.nxnative.\(entry.titleID.lowercased())",
                    "name": entry.name,
                    "keychainGroupId": 0,
                    "isolateAppGroup": false,
                    "spoofIdentifierForVendor": false,
                ], to: infoURL)
            }
        }
    }

    /// Installationen ohne (vollständige) LCAppInfo.plist für LiveContainer nachrüsten: fehlt die Datei oder darin der
    /// Datencontainer (LiveContainer legt sie beim Anzeigen ggf. selbst leer an), werden Container-Einträge ergänzt.
    /// Vorhandene Einträge – auch LiveContainers Signatur-Marker – bleiben dabei erhalten.
    private func repairLiveContainerInfo(_ entry: GameEntry) {
        guard let app = installedApp(entry) else { return }
        let infoURL = app.appendingPathComponent("LCAppInfo.plist")
        var info = Self.readPlist(infoURL) ?? [:]
        let containers = info["LCContainers"] as? [[String: Any]] ?? []
        let uuid = (info["LCDataUUID"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        if let uuid, containers.contains(where: { ($0["folderName"] as? String) == uuid }) { return }

        let plist = Self.readPlist(app.appendingPathComponent("Info.plist")) ?? [:]
        let dataUUID = uuid ?? (plist["LCDataUUID"] as? String) ?? entry.dataUUID
        info["LCDataUUID"] = dataUUID
        var list = containers
        if !list.contains(where: { ($0["folderName"] as? String) == dataUUID }) {
            list.insert(["folderName": dataUUID, "name": entry.name], at: 0)
        }
        info["LCContainers"] = list
        try? Self.writePlist(info, to: infoURL)
        // Container-Ordner + LCContainerInfo.plist anlegen (ohne vorhandene Marker anzufassen)
        try? writeLiveContainerInfo(in: app, previous: info, entry: entry, bundleID: plist["CFBundleIdentifier"] as? String,
                                    keepPreparation: true)
        try? writeEnvironment(entry)
    }

    /// Marker, mit denen LiveContainer eine vorbereitete/signierte Binary erkennt.
    private static func isPreparationKey(_ key: String) -> Bool {
        key == "LCPatchRevision" || key == "LCJITLessSignID" || key == "LCExpirationDate" || key == "LCTeamId"
    }

    /// Hat LiveContainer das (aktuelle) Spiel schon vorbereitet und signiert? Erst dann klappt der Start aus NSPiOS.
    func isPreparedByLiveContainer(_ entry: GameEntry) -> Bool {
        guard let app = installedApp(entry),
              let info = Self.readPlist(app.appendingPathComponent("LCAppInfo.plist")) else { return false }
        return info["LCPatchRevision"] != nil
    }

    /// App-Icon aus den Control-Daten (icon_*.dat = JPEG) – der Packer kann es auf iOS nicht selbst schreiben.
    private static func writeIcon(for entry: GameEntry, into app: URL, plist: inout [String: Any]) {
        // Entpackter Ordner nach dem Bau gelöscht: das gemerkte Symbol nehmen, sonst hätte die neu gebaute App keins
        guard let (source, image) = CoverArt.locate(entry) else { return }
        let saved = iconURL(entry.titleID)
        for (suffix, px) in [("@2x", 120.0), ("@3x", 180.0)] {
            let format = UIGraphicsImageRendererFormat.default()
            format.scale = 1
            let png = UIGraphicsImageRenderer(size: CGSize(width: px, height: px), format: format).pngData { _ in
                image.draw(in: CGRect(x: 0, y: 0, width: px, height: px))
            }
            try? png.write(to: app.appendingPathComponent("AppIcon60x60\(suffix).png"))
        }
        plist["CFBundleIcons"] = ["CFBundlePrimaryIcon": ["CFBundleIconFiles": ["AppIcon60x60"]]]
        try? FileManager.default.createDirectory(at: GameBuilder.gamesRoot.appendingPathComponent(entry.titleID), withIntermediateDirectories: true)
        guard source != saved, source.pathExtension != "png" else { return }
        try? FileManager.default.removeItem(at: saved)
        try? FileManager.default.copyItem(at: source, to: saved)
    }

    nonisolated static func iconURL(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid).appendingPathComponent("icon.jpg")
    }

    // MARK: - Aufräumen

    /// Löscht, was nach dem Bauen nicht mehr gebraucht wird. Behalten wird, was einen Neubau schnell macht:
    /// umgeschriebener Spielcode (build/patched) und die Shader-Aufnahme.
    func cleanUp(_ entry: GameEntry, deleteNCAs: Bool) async {
        let tid = entry.titleID
        let source = URL(fileURLWithPath: entry.exefsPath).deletingLastPathComponent()
        let app = installedApp(entry)
        let freed = await Task.detached(priority: .utility) {
            // Caches bleiben (Übersetzungs-Cache je Shader, Bibliotheks-Cache ≤ 2 GB, Shell, Packer): sonst übersetzt
            // jeder Neubau alles neu (Outlast: ~5 min statt Sekunden). Nur ältere Stände davon gehen.
            Self.cleanOldShaders(tid, installed: app) + Self.cleanWork(tid, keepCaches: true) + (deleteNCAs ? Self.deleteNCAs(in: source) : 0) + Self.cleanTemp()
        }.value
        if freed > 1_000_000 {
            message = L("Cleaned up · \(formatBytes(freed)) freed", "Aufgeräumt · \(formatBytes(freed)) frei")
        }
    }

    /// Alle Spiele aufräumen (Einstellungen › Bereinigen): Reste und alte Shader-Stände. Der aktuelle Stand bleibt, damit der
    /// nächste Bau schnell geht. `caches`: auch ihn löschen (Einstellungen › Bau-Cache), dann übersetzt der nächste Bau alles neu.
    func cleanUpAll(caches: Bool = false) async -> Int64 {
        guard !buildActive else { return 0 }
        let list = games.map { ($0.titleID, installedApp($0)) }
        return await Task.detached(priority: .utility) {
            var freed = Self.cleanTemp()
            for (tid, app) in list { freed += Self.cleanOldShaders(tid, installed: app) + Self.cleanWork(tid, keepCaches: !caches) }
            return freed + (caches ? Self.cleanTools() : Self.cleanOrphanedShaders(games: Set(list.map(\.0))))
        }.value
    }

    private nonisolated static var shaderCache: URL { GameBuilder.root.appendingPathComponent("cache", isDirectory: true) }

    /// Ältere Shader-Bibliotheken und Übersetzungs-Caches des Spiels; der benutzte Stand bleibt immer.
    nonisolated static func cleanOldShaders(_ tid: String, installed app: URL?) -> Int64 {
        let pack = GameBuilder.gamesRoot.appendingPathComponent("\(tid)/dump/\(tid)_pack")
        let cache = pack.appendingPathComponent("shader/cache")
        var used: [URL] = []
        for dir in [app?.appendingPathComponent("msl"), pack.appendingPathComponent("build/ios/dmsh_b"), cache].compactMap({ $0 }) {
            used += ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "img" }
        }
        return Duplicates.removeOldLibraries(in: shaderCache.appendingPathComponent(tid, isDirectory: true), used: used)
            + Duplicates.removeOldGenerations(in: cache)
    }

    /// Shader-Bibliotheken von Spielen, die es in NSPiOS nicht mehr gibt.
    nonisolated static func cleanOrphanedShaders(games: Set<String>) -> Int64 {
        let known = Set(games.map { $0.uppercased() })
        return ((try? FileManager.default.contentsOfDirectory(at: shaderCache, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.range(of: "^[0-9A-Fa-f]{16}$", options: .regularExpression) != nil && !known.contains($0.lastPathComponent.uppercased()) }
            .reduce(Int64(0)) { $0 + remove($1) }
    }

    /// Ordnernamen, die ein Spiel als Quelle benutzt.
    var foldersInUse: Set<String> {
        Set(games.flatMap { URL(fileURLWithPath: $0.exefsPath).pathComponents + URL(fileURLWithPath: $0.romfsPath).pathComponents })
    }
    var isBuilding: Bool { buildActive }

    nonisolated private static func remove(_ url: URL) -> Int64 {
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let size = FS.size(of: url)
        return (try? FileManager.default.removeItem(at: url)) != nil ? size : 0
    }

    nonisolated static func cleanWork(_ tid: String, keepCaches: Bool = false) -> Int64 {
        let fm = FileManager.default
        let game = GameBuilder.gamesRoot.appendingPathComponent(tid)
        let pack = game.appendingPathComponent("dump/\(tid)_pack")
        var freed: Int64 = 0
        // App-Bäume (die fertige App liegt schon in LiveContainer), übersetzte Shader (stecken in der App), Zwischenstände
        for name in ["build/vkroot", "build/ios", "build/gl", "gl_prebuilt", "ue_shaders", "extract"] {
            freed += remove(pack.appendingPathComponent(name))
        }
        let shader = pack.appendingPathComponent("shader")
        if keepCaches {
            // Nur die fertigen Bibliotheken (b-<Kette>.img / b-<Kette>/, stecken schon in der App) – der Cache je Shader
            // (cas-*.db) bleibt, damit der nächste Bau nur neue Shader übersetzt
            let cache = shader.appendingPathComponent("cache")
            for item in (try? fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
            where item.lastPathComponent.hasPrefix("b-") {
                freed += remove(item)
            }
        } else {
            freed += remove(shader)
        }
        for child in (try? fm.contentsOfDirectory(at: pack, includingPropertiesForKeys: nil)) ?? []
        where child.lastPathComponent.hasPrefix("stage") {
            freed += remove(child)
        }
        // Logs: die letzten 5 behalten
        let logs = game.appendingPathComponent("logs")
        let files = ((try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(5) { freed += remove(old) }
        return freed
    }

    /// Spiel-Shell, Packer-Arbeitskopie und geladene Profile – NSPiOS holt bzw. erstellt sie beim nächsten Bauen neu.
    nonisolated static func cleanTools() -> Int64 {
        remove(GameBuilder.shellPath.deletingLastPathComponent()) + remove(GameBuilder.packerPath)
            + remove(GameBuilder.root.appendingPathComponent("cache", isDirectory: true))
    }

    /// Temporäre Dateien der Engine (Python-Aufrufe, Downloads, Probeläufe).
    nonisolated static func cleanTemp() -> Int64 {
        let tmp = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix("nspios-") || $0.lastPathComponent.hasPrefix("NSPiOS-") || $0.pathExtension == "tmp" }
            .reduce(Int64(0)) { $0 + remove($1) }
    }

    /// Verschlüsselte NCA-Dateien im Quellordner – nach dem Bauen braucht sie niemand mehr (RomFS/ExeFS sind entpackt).
    nonisolated static func deleteNCAs(in folder: URL) -> Int64 {
        let fm = FileManager.default
        var freed: Int64 = 0
        let skip: Set<String> = ["romfs", "exefs", "control"]
        guard let enumerator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return 0 }
        for case let file as URL in enumerator {
            let name = file.lastPathComponent.lowercased()
            if (try? file.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if skip.contains(where: { name == $0 || name.hasPrefix($0 + "_") }) { enumerator.skipDescendants() }
                continue
            }
            if ["nca", "ncz", "tik", "cert"].contains(file.pathExtension.lowercased()) { freed += remove(file) }
        }
        return freed
    }

    // MARK: - Einstellungen (Documents/env.txt des Spiels)

    /// Mods und DLC für den Start ohne Neubau: als Hardlinks (kein Extra-Speicher) in den Documents-Ordner des Spiels,
    /// damit das Spiel sie auch in einem anderen LiveContainer-Prozess sieht. Gibt die Pfade relativ zu Documents zurück
    /// (die Shell wechselt vor dem Start nach Documents, wie bei DM_VK_CAPTURE=vkcap).
    /// Unveränderte Quellen (gleiche Dateien, Größen, Zeiten) werden nicht neu verlinkt.
    private func syncRuntimeContent(_ entry: GameEntry, docs: URL) -> (overlays: [String], aoc: String?) {
        let fm = FileManager.default
        let root = docs.appendingPathComponent("nspios", isDirectory: true)

        var wanted: [(rel: String, source: URL)] = []
        for (i, mod) in ModStore.romfsOverlays(entry.titleID).enumerated() {
            let name = mod.deletingLastPathComponent().lastPathComponent
            let safe = String(name.map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(40))
            wanted.append(("nspios/mods/\(String(format: "%02d", i))_\(safe)/romfs", mod))
        }
        var aocRel: String?
        if let game = UInt64(entry.titleID, radix: 16) {
            for id in GameBuilder.dlcIDs(entry.titleID) {
                guard let tid = UInt64(id, radix: 16), tid > game + 0x1000 else { continue }
                wanted.append(("nspios/aoc/\(tid - game - 0x1000)", GameBuilder.dlcRoot(entry.titleID).appendingPathComponent("\(id)/romfs")))
                aocRel = "nspios/aoc"
            }
        }

        // Fingerabdruck der Quellen: ändert sich nichts, bleibt alles, wie es ist (Spielstart bleibt schnell)
        var stamp = ""
        for (rel, source) in wanted {
            var count = 0, bytes: Int64 = 0, newest = 0.0
            if let walker = fm.enumerator(at: source, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) {
                for case let url as URL in walker {
                    guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                          v.isRegularFile == true else { continue }
                    count += 1; bytes += Int64(v.fileSize ?? 0)
                    newest = max(newest, v.contentModificationDate?.timeIntervalSince1970 ?? 0)
                }
            }
            stamp += "\(rel)\t\(source.path)\t\(count)\t\(bytes)\t\(Int(newest))\n"
        }
        let stampURL = root.appendingPathComponent("content.stamp")
        if (try? String(contentsOf: stampURL, encoding: .utf8)) != stamp {
            try? fm.removeItem(at: root.appendingPathComponent("mods"))
            try? fm.removeItem(at: root.appendingPathComponent("aoc"))
            for (rel, source) in wanted {
                do { try ModStore.linkTree(source, to: docs.appendingPathComponent(rel, isDirectory: true)) }
                catch { errorMessage = L("Mods/DLC could not be prepared: ", "Mods/DLC konnten nicht vorbereitet werden: ") + error.localizedDescription }
            }
            if wanted.isEmpty {
                try? fm.removeItem(at: stampURL)
            } else {
                try? fm.createDirectory(at: root, withIntermediateDirectories: true)
                try? stamp.write(to: stampURL, atomically: true, encoding: .utf8)
            }
        }
        // Ordner von früher (Verweise neben dem Spiel) aufräumen
        try? fm.removeItem(at: GameBuilder.gamesRoot.appendingPathComponent(entry.titleID, isDirectory: true).appendingPathComponent("aoc"))
        return (wanted.filter { $0.rel.hasPrefix("nspios/mods/") }.map(\.rel), aocRel)
    }

    /// Mods an/aus: env.txt (romfs-Overlay) und Cheats sofort aktualisieren – gilt beim nächsten Spielstart.
    func applyModsWithoutRebuild(_ entry: GameEntry) {
        try? writeEnvironment(entry)
        ModStore.syncCheats(entry, documents: documents(entry))
    }

    func updateSettings(_ entry: GameEntry, _ settings: [String: String]) {
        var entry = entry
        entry.settings = settings.filter { !$0.value.isEmpty }
        save(entry)
        do { try writeEnvironment(entry) } catch { errorMessage = error.localizedDescription }
    }

    /// Präfix für Einstellungen, die nur beim Spielen auf dem Fernseher gelten (TV-Modus).
    static let tvPrefix = "TV:"

    /// Heap zu klein (Log des letzten Starts: „SetHeapSize OOM: req X > cap Y“): Heap-Region auf die Anfrage vergrößern,
    /// nach upstreams Heap-Check (dm/games/profile_guess.py heap_signals) – den Upstream nur auf dem Mac laufen lässt.
    /// Die Werte kommen aus den boot-Zeilen desselben Logs; das Ergebnis bleibt in den Einstellungen des Spiels.
    static func heapFix(log: String) -> [String: String]? {
        func hex(_ pattern: String) -> [UInt64] {
            guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
            return re.matches(in: log, range: NSRange(log.startIndex..., in: log)).compactMap {
                Range($0.range(at: 1), in: log).flatMap { UInt64(log[$0].dropFirst(2), radix: 16) }
            }
        }
        guard let req = hex("SetHeapSize OOM: req (0x[0-9a-fA-F]+)").max(),
              let reserve = hex("boot: env DM_MEM_RESERVE=(0x[0-9a-fA-F]+)").last,
              let stack = hex("boot: env DM_MEM_STACK=(0x[0-9a-fA-F]+)").last else { return nil }
        let aliasNow = hex("boot: env DM_MEM_ALIAS=(0x[0-9a-fA-F]+)").last ?? 0
        let unit: UInt64 = 0x800_0000, gb: UInt64 = 0x4000_0000
        let heap = (req + unit - 1) / unit * unit
        if reserve > 0x1000_0000 + stack + heap, reserve - 0x1000_0000 - stack - heap >= gb {
            return ["DM_MEM_ALIAS": "0x" + String(reserve - 0x1000_0000 - stack - heap, radix: 16)]
        }
        return ["DM_MEM_RESERVE": "0x" + String(0x1000_0000 + max(aliasNow, gb) + stack + heap, radix: 16)]
    }

    private func writeEnvironment(_ entry: GameEntry, tv: Bool = false) throws {
        guard let docs = documents(entry) else { return }
        var entry = entry
        if let data = try? Data(contentsOf: docs.appendingPathComponent("log.txt"), options: .mappedIfSafe),
           data.range(of: Data("SetHeapSize OOM".utf8)) != nil,   // sonst nicht das ganze Log durchsuchen (bei jedem Start)
           case let log = String(decoding: data, as: UTF8.self),
           let fix = Self.heapFix(log: log), fix.contains(where: { entry.settings[$0.key] != $0.value }) {
            for (key, value) in fix { entry.settings[key] = value }
            save(entry)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        var values = entry.settings.filter { !$0.key.hasPrefix(Self.tvPrefix) }
        if tv {
            // TV-Modus: eigene Werte des Spiels für den Fernseher gehen vor (Docked schaltet die Shell selbst)
            for (key, value) in entry.settings where key.hasPrefix(Self.tvPrefix) {
                values[String(key.dropFirst(Self.tvPrefix.count))] = value
            }
        }
        // romfs-Mods zur Laufzeit (kein Neubau): aktive Mod-Ordner vor dem RomFS des Spiels (erster gewinnt);
        // DLC: <Index>/ → romfs des DLC (Index = DLC-ID − Spiel-ID − 0x1000), auch ohne Neubau
        let runtime = syncRuntimeContent(entry, docs: docs)
        if !runtime.overlays.isEmpty, values["DM_ROMFS_OVERLAY"] == nil {
            values["DM_ROMFS_OVERLAY"] = runtime.overlays.joined(separator: ":")
        }
        if values["DM_AOC_DIR"] == nil, let aoc = runtime.aoc { values["DM_AOC_DIR"] = aoc }
        // Spiele ohne Profil: NVN-Objekte mitloggen, damit ein Absturz beim Grafikstart einem Aufruf zugeordnet werden kann
        if entry.program.isExperimental, values["DM_NVN_LOG"] == nil { values["DM_NVN_LOG"] = "1" }
        // Spiele ohne Profil: Shader, die nicht in der Tabelle stehen, beim Spielen speichern (der nächste Neubau übersetzt sie)
        if entry.program.isExperimental, values["DM_NVN_SHDUMP"] == nil {
            try? fm.createDirectory(at: docs.appendingPathComponent("nvncap"), withIntermediateDirectories: true)
            values["DM_NVN_SHDUMP"] = "nvncap"
        }
        // Spiele ohne Profil: beim ersten Start entpackt die Shell einmal alle Unreal-Pakete mit dem eigenen Decoder des
        // Spiels (Oodle, z. B. Outlast) und legt jeden Shader darin wie eine Aufnahme ab (nvncap/ue3_scan.txt = erledigt);
        // der nächste Neubau übersetzt dann alle auf einmal statt Stück für Stück beim Spielen
        // NSPiOS hat die Pakete beim Bau schon selbst gelesen (LZ4/zlib, static_keys.txt nicht leer): die Shell muss beim
        // Start nicht noch einmal suchen
        let staticKeys = GameBuilder.gamesRoot.appendingPathComponent(entry.titleID)
            .appendingPathComponent("nvncap").appendingPathComponent("static_keys.txt")
        // Oodle-Pakete (Outlast 2): die liest nur die Shell – auch wenn NSPiOS schon offene Shader fand (GlobalShaderCache)
        let oodlePackages = Self.hasOodlePackages(entry.titleID)
        let readByNSPiOS = !oodlePackages && ((try? fm.attributesOfItem(atPath: staticKeys.path)[.size] as? Int) ?? 0) > 0
        if entry.program.isExperimental, values["DM_OODLE_UE3"] == nil, values["DM_NVN_SHDUMP"] != nil, !readByNSPiOS {
            values["DM_OODLE_UE3"] = values["DM_NVN_SHDUMP"]
        }
        // Unreal Engine 3 ohne Profil (Outlast, Outlast 2 …): wie jedes UE3-Profil in nxnative (Batman, Borderlands 3)
        // die Texturen hochladen, die die CPU schreibt (Texture-Streaming) – sonst bleiben sie leer, ein leerer BC-Block
        // ist schwarz und sieht aus wie fehlendes Licht / fehlende Schatten
        // (auch Oodle-UE3 wie Outlast 2: deren Pakete liest erst die Shell, DM_OODLE_UE3 steht dann schon oben)
        let isUE3 = readByNSPiOS || values["DM_OODLE_UE3"] != nil
            || fm.fileExists(atPath: staticKeys.deletingLastPathComponent().appendingPathComponent("reading.txt").path)
        if entry.program.isExperimental, isUE3 {
            if values["DM_TEX_FLUSH_UPLOAD"] == nil { values["DM_TEX_FLUSH_UPLOAD"] = "1" }
            if values["DM_TEX_DIRTY_UPLOAD"] == nil { values["DM_TEX_DIRTY_UPLOAD"] = "1" }
        }
        // Shader-Vorbereitung vor dem Spielstart: alle Kerne (die Shell nimmt sonst Kerne − 2, höchstens 6) –
        // einmalig und mit Fortschrittsseite, die Wartezeit zählt mehr als die Wärme
        if values["DM_SHADER_PREP_THREADS"] == nil {
            values["DM_SHADER_PREP_THREADS"] = String(max(2, ProcessInfo.processInfo.activeProcessorCount))
        }
        var lines = values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        // Shader-Aufnahme immer an: in der Aufnahme-Version für den Fertigbau, in der fertigen Version für Shader,
        // die erst später im Spiel entstehen (Neubau übernimmt sie dann).
        if entry.program.needsCapture {
            try fm.createDirectory(at: docs.appendingPathComponent("vkcap"), withIntermediateDirectories: true)
            lines.append("DM_VK_CAPTURE=vkcap")
        }
        let text = "# NSPiOS – per-game settings (edit them in NSPiOS)\n" + lines.joined(separator: "\n") + "\n"
        try text.write(to: docs.appendingPathComponent("env.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: - Aufnahme prüfen (beim Zurückkehren nach NSPiOS)

    func refresh() async {
        load()
        if let tid = resumeAfterLoad, !buildActive, let entry = game(tid) {
            resumeAfterLoad = nil
            message = L("Continuing the interrupted build of \(entry.name) …", "Setze den unterbrochenen Bau von \(entry.name) fort …")
            Task { await rebuild(entry, recapture: false) }
        }
        for entry in games { repairLiveContainerInfo(entry) }
        for entry in games where entry.state == .ready {
            let count = await capturedNames(entry, live: true).count
            if captured[entry.titleID] != count { captured[entry.titleID] = count }
        }
        for entry in games where entry.state == .needsCapture {
            let count = await capturedNames(entry, live: true).count
            if captured[entry.titleID] != count { captured[entry.titleID] = count }
            // Aufnahme vollständig → automatisch fertig bauen
            if entry.expectedShaders > 0, count >= Self.autoFinishThreshold(entry.expectedShaders),
               game(entry.titleID)?.state == .needsCapture, !buildActive,
               !autoFinishing.contains(entry.titleID), autoFinishFailed[entry.titleID] != count,
               !GameBuilder.shared.running, !JIT.gameNeedsJIT(entry) || JIT.enabled {
                autoFinishing.insert(entry.titleID)
                await buildAndInstall(entry, final: true)
                autoFinishing.remove(entry.titleID)
                // Gescheitert: mit derselben Aufnahme nicht bei jedem Öffnen von NSPiOS noch einmal
                autoFinishFailed[entry.titleID] = game(entry.titleID)?.state == .needsCapture ? count : nil
            }
        }
    }

    /// Ab hier wird automatisch fertig gebaut: 99 % – einzelne Shader entstehen erst später im Spiel und kommen
    /// mit einem späteren Neubau dazu.
    nonisolated static func autoFinishThreshold(_ expected: Int) -> Int {
        max(1, Int((Double(expected) * 0.99).rounded(.down)))
    }

    /// Neu aufgenommene Shader seit dem letzten Fertigbau (für „Shader aktualisieren“).
    func newShaders(_ entry: GameEntry) -> Int {
        guard entry.state == .ready, let built = entry.builtShaders else { return 0 }
        return max(0, (captured[entry.titleID] ?? 0) - built)   // refresh() zählt; das Menü wird oft neu gezeichnet
    }

    func capturedCount(_ entry: GameEntry) -> Int {
        Self.captureNames(docs: documents(entry), titleID: entry.titleID, experimental: entry.program.isExperimental, live: true).count
    }

    /// Aufgenommene Shader (Dateinamen): in NSPiOS gesichert und – mit `live` – im Documents-Ordner des Spiels.
    /// Im Hintergrund gelesen, damit die Oberfläche nicht steht (Outlast: über 40.000 Dateinamen).
    private func capturedNames(_ entry: GameEntry, live: Bool) async -> Set<String> {
        let docs = documents(entry), tid = entry.titleID, experimental = entry.program.isExperimental
        return await Task.detached(priority: .userInitiated) {
            Self.captureNames(docs: docs, titleID: tid, experimental: experimental, live: live)
        }.value
    }

    nonisolated private static func captureNames(docs: URL?, titleID: String, experimental: Bool, live: Bool) -> Set<String> {
        guard let docs else { return [] }
        let fm = FileManager.default
        let game = GameBuilder.gamesRoot.appendingPathComponent(titleID)
        var names = Set<String>()
        for (folder, ext) in experimental ? [("vkcap", ".spv"), ("nvncap", ".ctl")] : [("vkcap", ".spv")] {   // nvncap: beim Spielen gespeicherte NVN-Shader
            for dir in live ? [docs, game] : [game] {
                for name in (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path)) ?? [] where name.hasSuffix(ext) {
                    names.insert(name)
                }
            }
        }
        return names
    }

    // MARK: - Starten / Löschen

    func launch(_ entry: GameEntry, tv: Bool = false) {
        guard installedApp(entry) != nil else {
            errorMessage = L("The game is not installed in LiveContainer.", "Das Spiel ist nicht in LiveContainer installiert.")
            return
        }
        try? writeEnvironment(entry, tv: tv)
        ModStore.syncCheats(entry, documents: documents(entry))
        guard isPreparedByLiveContainer(entry) else {
            errorMessage = L("First start: open LiveContainer and tap „\(entry.name)“ in its app list. LiveContainer signs the game once – after that, Play works from NSPiOS.",
                             "Erster Start: Öffne LiveContainer und tippe dort in der App-Liste auf „\(entry.name)“. LiveContainer signiert das Spiel einmalig – danach startet es direkt aus NSPiOS.")
            return
        }
        guard let url = LiveContainer.launchURL(bundleName: entry.bundleName) else { return }
        PlayTime.begin(entry.titleID, documents: documents(entry))
        UIApplication.shared.open(url) { [weak self] ok in
            guard !ok else { return }
            Task { @MainActor in
                self?.errorMessage = L("Open LiveContainer and start „\(entry.name)“ there.",
                                       "Öffne LiveContainer und starte dort „\(entry.name)“.")
            }
        }
    }

    func delete(_ entry: GameEntry, keepSaves: Bool) {
        guard !activeBuilds.contains(entry.titleID) else {   // sonst legt der laufende Bau das Spiel wieder an
            errorMessage = L("\(entry.name) is being built – cancel the build first.", "\(entry.name) wird gerade gebaut – brich zuerst den Bau ab.")
            return
        }
        let fm = FileManager.default
        if !keepSaves { PlayTime.forget(entry.titleID) }
        if !keepSaves, let docs = documents(entry) {
            try? fm.removeItem(at: docs.deletingLastPathComponent())
        }
        if let app = installedApp(entry) { try? fm.removeItem(at: app) }
        try? fm.removeItem(at: GameBuilder.gamesRoot.appendingPathComponent(entry.titleID))
        games.removeAll { $0.titleID == entry.titleID }
        captured[entry.titleID] = nil
        message = L("\(entry.name) removed", "\(entry.name) entfernt")
    }

    /// Neu bauen: mit vorhandener Aufnahme direkt fertig, sonst Aufnahme-Lauf.
    func rebuild(_ entry: GameEntry, recapture: Bool) async {
        var entry = entry
        if recapture {
            try? FileManager.default.removeItem(at: GameBuilder.gamesRoot.appendingPathComponent(entry.titleID).appendingPathComponent("vkcap"))
            if let docs = documents(entry) { try? FileManager.default.removeItem(at: docs.appendingPathComponent("vkcap")) }
            entry.state = .needsCapture
            await buildAndInstall(entry, final: false)
        } else {
            await buildAndInstall(entry, final: !entry.program.needsCapture || capturedCount(entry) > 0)
        }
    }

    /// Update/andere Version: neue entpackte Dateien (z. B. mit eingespieltem Update) für dasselbe Spiel.
    func update(_ entry: GameEntry, with program: GameProgram) async {
        var entry = entry
        entry.exefsPath = program.exefs.path
        entry.romfsPath = program.romfs.path
        entry.version = program.version
        save(entry)
        await buildAndInstall(entry, final: !entry.program.needsCapture || capturedCount(entry) > 0)
    }

    /// Spiel ohne Profil, gebaut mit einer älteren eigenen Shell: „Shell aktualisieren“ (Neubau mit Caches, ohne neu zu entpacken).
    func shellOutdated(_ entry: GameEntry) -> Bool {
        guard entry.state == .ready, entry.program.isExperimental, let own = GameBuilder.ownShell?.file else { return false }
        return entry.builtShell != own
    }

    var needsRebuildForShell: [String] {
        games.filter { $0.packerTag != GameBuilder.shellTag }.map(\.titleID)
    }

    /// Alle Programme in den entpackten Ordnern (für „Spiel hinzufügen“).
    nonisolated static func availablePrograms(in extractedDir: URL, allVersions: Bool = false) -> [GameProgram] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: extractedDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var seen = Set<String>()
        let all = folders.flatMap { GameBuilder.findPrograms(in: $0) }
        if allVersions { return all }
        // je Spiel die neueste Version zuerst
        return all.sorted { $0.version > $1.version }.filter { seen.insert($0.titleID).inserted }
    }
}
