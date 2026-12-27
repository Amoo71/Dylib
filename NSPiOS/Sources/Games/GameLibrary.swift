import SwiftUI
import UIKit

/// LiveContainer environment: NSPiOS is in `<LC>/Applications/NSPiOS.app`, games are installed next to it.
enum LiveContainer {
    static var applicationsDir: URL? {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        guard parent.lastPathComponent == "Applications",
              FileManager.default.isWritableFile(atPath: parent.path) else { return nil }
        return parent
    }

    static var isAvailable: Bool { applicationsDir != nil }

    /// `<LC>/Data/Application`: data containers of the apps in LiveContainer.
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
    /// Number of shaders the installed version was built with.
    var builtShaders: Int?
    /// Title version of the game files (nil/0 = base game).
    var version: UInt32?
    /// "mcla": the game comes with a program of its own (MCLA.swift), nothing is built. Formerly also "melonx" (such entries are ignored).
    var engine: String?
    /// Needs the game's Oodle decoder (that is, JIT through StikDebug), detected by the packer.
    var needsJIT: Bool?
    /// Shell file the installed version was built with (GameBuilder.usesOwnShell).
    var builtShell: String?

    var id: String { titleID }
    var bundleName: String { "NSPiOS-\(titleID).app" }
    /// Has a program of its own: no build, no shell, none of the shell's settings
    var isRecomp: Bool { engine == MCLA.engineID }
    var program: GameProgram {
        GameProgram(titleID: titleID, exefs: URL(fileURLWithPath: exefsPath), romfs: URL(fileURLWithPath: romfsPath),
                    version: version ?? 0)
    }
}

/// Game library: builds, installs (LiveContainer), captures shaders, finishes builds, starts games.
@MainActor
final class GameLibrary: ObservableObject {
    static let shared = GameLibrary()

    @Published private(set) var games: [GameEntry] = []
    @Published private(set) var captured: [String: Int] = [:]
    @Published var message: String?
    @Published var errorMessage: String?
    /// Question after the 60 fps switch: build this game now, because the way for it changes the game's code?
    @Published var fps60Rebuild: (game: GameEntry, on: Bool)?

    private var autoFinishing = Set<String>()
    private var autoFinishFailed: [String: Int] = [:]

    nonisolated static let cleanAfterBuildKey = "gamesCleanAfterBuild"
    nonisolated static let deleteSourceNCAKey = "gamesDeleteSourceNCAs"
    /// Build every game that can run natively automatically after unpacking.
    nonisolated static let autoBuildKey = "gamesAutoBuild"

    init() {
        UserDefaults.standard.register(defaults: [Self.cleanAfterBuildKey: true, Self.autoBuildKey: true])
        load()
    }

    // MARK: - Storage

    private static func entryURL(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid).appendingPathComponent("game.json")
    }

    /// Games whose build is running in this process, from the first moment of buildAndInstall, so even before
    /// GameBuilder.running applies (mods, sources). Meanwhile load() marks nothing as interrupted.
    private var activeBuilds: Set<String> = []
    private var buildActive: Bool { !activeBuilds.isEmpty || GameBuilder.shared.running }

    /// Build interrupted in the background that restarts after loading.
    private var resumeAfterLoad: String?

    /// Resume by itself at most twice in a row (a build that dies every time should not run forever).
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
            guard var entry = try? decoder.decode(GameEntry.self, from: data), entry.engine == nil || entry.isRecomp else { return nil }
            if !buildActive { recoverInstall(entry) }
            // No build runs at launch: if it still says "Building …"/"Finishing …", the app was ended in the middle of it
            // (load() also runs whenever the app or the Games tab opens: a running build is NOT interrupted)
            if entry.state == .building || entry.state == .buildingFinal, !buildActive {
                Self.markInterrupted(&entry, installed: installedApp(entry) != nil)
                if let heartbeat, heartbeat.titleID == entry.titleID, heartbeat.background, Self.mayResume(entry.titleID) {
                    resumeAfterLoad = entry.titleID   // ended in the background: restart by itself (steps in the cache are kept)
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
        if loaded != games { games = loaded }   // unchanged: redraw nothing
    }

    /// Interrupted or cancelled build: back to a state from which you can continue.
    private static func markInterrupted(_ entry: inout GameEntry, installed: Bool) {
        if entry.state == .buildingFinal, installed, entry.program.needsCapture {
            entry.state = .needsCapture   // The capture stays, "Finish with captured shaders" works again
        } else if entry.state == .buildingFinal, installed {
            entry.state = .ready
        } else {
            entry.state = .failed
        }
        entry.lastError = L("The build was interrupted (app closed or cancelled). Use Rebuild to start it again.",
                            "Der Bau wurde unterbrochen (App beendet oder abgebrochen). Mit „Neu bauen“ neu starten.")
    }

    /// "Cancel build": if the packer is running, it stops at the next step; if only the state is stuck, it is reset at once.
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

    /// Save an entry (from outside).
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

    // MARK: - Paths in the game's container

    func installedApp(_ entry: GameEntry) -> URL? {
        guard let apps = LiveContainer.applicationsDir else { return nil }
        let url = apps.appendingPathComponent(entry.bundleName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Documents folder of the game in LiveContainer (UUID from the installed Info.plist, otherwise the one assigned in advance).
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

    /// Number of shader modules the capture has to deliver (vk_capture.tsv of the profile).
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

    // MARK: - Adding / building

    /// New game: build and install the capture app (without shaders).
    func add(_ program: GameProgram) async {
        activeBuilds.insert(program.titleID)
        defer {
            activeBuilds.remove(program.titleID)
            runQueuedRebuild()   // even if the analysis already fails, the next game follows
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
        // Without an nxnative profile: first a provisional one from the game files; the graphics route is known afterwards too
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
        // Games that only create their shaders while running (Galaxy): capture run first. All others are finished directly.
        await buildAndInstall(entry, final: !program.needsCapture)
    }

    /// Builds and installs. `final == false`: capture run (the game captures its shaders when it starts).
    /// Folder with unpacked games (FileStore "Unpacked").
    nonisolated static var extractedDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Entpackt", isDirectory: true)
    }

    /// The further versions the profile's shaders come from (base game / another update), from the unpacked folders.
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

    /// Required versions that are still missing (for the note on the card).
    nonisolated static func missingVersions(for program: GameProgram) -> [UInt32] {
        let found = extraVersionSources(for: program)
        return program.extraVersions.filter { found[$0] == nil }
    }

    /// Saved ExeFS (program code, small): rebuilding still works when the unpacked folder is deleted.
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

    /// What is built from: the unpacked folder, otherwise the saved ExeFS + RomFS of the installed game.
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

    /// Games to be rebuilt after the running build (e.g. new DLC).
    private var rebuildQueued: [String] = []

    /// Rebuild as soon as no build is running (DLC added).
    func scheduleRebuild(_ tid: String) {
        guard let entry = game(tid) else { return }
        if buildActive || jobRunning || entry.state == .building || entry.state == .buildingFinal {
            if !rebuildQueued.contains(tid) { rebuildQueued.append(tid) }
            return
        }
        Task { await rebuild(entry, recapture: false) }
    }

    /// Queue for automatic work (building games, applying updates): one after another, never two builds at once.
    private var pendingJobs: [(id: String, run: @MainActor () async -> Void)] = []
    private var jobRunning = false

    func enqueueJob(_ id: String, _ run: @escaping @MainActor () async -> Void) {
        guard !pendingJobs.contains(where: { $0.id == id }) else { return }
        pendingJobs.append((id, run))
        runQueuedRebuild()
    }

    /// After unpacking: build every program in the folder that can run natively and is not in the Games tab yet.
    func autoAdd(folder: URL) {
        guard UserDefaults.standard.bool(forKey: Self.autoBuildKey) else { return }
        // Newer version of a game that is already in Games (e.g. base game from an NSP, update as NUP or
        // already merged): apply it instead of ignoring it; saves stay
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
            // The profile also needs a newer version (Wonder: base game + update): only build once it is there
            if let newer = program.extraVersions.filter({ $0 > program.version }).max(), Self.extraVersionSources(for: program)[newer] == nil {
                message = L("\(program.name): its profile also needs update v\(newer) – import it, then it builds on its own",
                            "\(program.name): das Profil braucht zusätzlich Update v\(newer) – importiere es, dann baut es sich selbst")
                continue
            }
            enqueueJob("add-\(program.titleID)") { [weak self] in
                guard let self, self.game(program.titleID) == nil else { return }
                if program.isExperimental {
                    // first check whether it works natively; if not, create no card and just say so briefly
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
        guard !start.isRecomp else { return }
        // Oodle game without JIT: first StikDebug, then build, so that nobody has to switch in the middle of the build (iOS ends
        // NSPiOS in the background). All other games build without JIT as before.
        if JIT.gameNeedsJIT(start), !JIT.enabled {
            message = L("\(start.name) needs JIT: StikDebug opens, the build starts when you come back.",
                        "\(start.name) braucht JIT: StikDebug öffnet sich, der Bau startet, sobald du zurückkommst.")
            if start.state == .building || start.state == .buildingFinal {
                var waiting = start   // do not leave it as "running" while it is only waiting for JIT
                waiting.state = final && start.program.needsCapture ? .needsCapture : .failed
                waiting.lastError = L("Waiting for JIT (StikDebug). Enable it, then the build starts by itself – or use Rebuild.",
                                      "Wartet auf JIT (StikDebug). Einschalten, dann startet der Bau von selbst – oder „Neu bauen“.")
                save(waiting)
            }
            JIT.request(rebuild: start.titleID)
            return
        }
        // If another build is already running, this one queues up instead of failing with "A build is already running"
        if GameBuilder.shared.running || activeBuilds.contains(where: { $0 != start.titleID }) {
            save(start)   // the queue takes the saved state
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
        // Which shaders it is built with: what the game captures during the build stays marked as "new"
        let atStart = await capturedNames(entry, live: true)
        do {
            let capture = final && entry.program.needsCapture ? try keepCapture(entry) : nil
            let nvnCapture = entry.program.isExperimental ? await keepNVNCapture(entry) : nil
            let program = try sources(entry)
            // Mods: romfs layers and code patches (60 fps, fixes) go in before packing
            let modded = try await ModStore.applyForBuild(program)
            // Which shell: decided once, the setting can change while the build runs
            let ownShell = GameBuilder.usesOwnShell(entry.program, settings: entry.settings)
            let app = try await GameBuilder.shared.build(modded.program, noShaders: !final, vkCapture: capture, nvnCapture: nvnCapture,
                                                         extraVersions: Self.extraVersionSources(for: program),
                                                         ownShell: ownShell)
            Self.keepExeFS(program)
            if let report = modded.report { NSLog("NSPiOS mods for \(entry.titleID): \(report)") }
            if entry.expectedShaders == 0 { entry.expectedShaders = Self.expectedShaderCount(entry.titleID) }
            try install(app, entry: entry)
            entry.state = final ? .ready : .needsCapture
            UserDefaults.standard.removeObject(forKey: "autoResume-\(entry.titleID)")
            entry.builtShaders = final ? atStart.intersection(await capturedNames(entry, live: true))
                .union(await capturedNames(entry, live: false)).count : nil   // saved: also what the packer found itself
            entry.packerTag = GameBuilder.shellTag
            entry.builtShell = ownShell ? (GameBuilder.ownShell?.file ?? GameBuilder.shellFile) : GameBuilder.shellFile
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
                entry.state = .ready   // Rebuild failed, the previous game is still there and works
            } else {
                entry.state = final && entry.program.needsCapture ? .needsCapture : .failed
            }
            entry.lastError = error.localizedDescription
            entry.needsJIT = JIT.needsJIT(entry.lastError) ? true : nil
            save(entry)
            if case GameBuilderError.needsJIT = error {
                message = L("\(entry.name) needs JIT: StikDebug opens, the build starts when you come back.",
                            "\(entry.name) braucht JIT: StikDebug öffnet sich, der Bau startet, sobald du zurückkommst.")
                JIT.request(rebuild: entry.titleID)
                return
            }
            errorMessage = error.localizedDescription
        }
    }

    /// Games without a profile: save shaders in NSPiOS that the shell did not find in its table while playing
    /// (DM_NVN_SHDUMP=nvncap, <key>.ctl + <key>.code each); the rebuild translates them too (packer.py add_nvn_capture).
    /// Has the build seen Unreal packages that only the game's decoder unpacks (Oodle)? nvncap/oodle_packages.txt
    /// (from the packer) or the shader search of the last build (<folder>/<ID>_pack/shader_probe.txt) mentions DM_OODLE_UE3.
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
        // Tens of thousands of small files: in the background, otherwise the interface freezes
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

    /// Saves the capture in NSPiOS (for quick rebuilds without capturing again).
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

    /// Moves the built app to LiveContainer and keeps the data container and LiveContainer's entries.
    private func install(_ app: URL, entry: GameEntry) throws {
        guard let apps = LiveContainer.applicationsDir else {
            throw GameBuilderError.pack(L("Installing needs LiveContainer.", "Zum Installieren wird LiveContainer benötigt."))
        }
        let target = apps.appendingPathComponent(entry.bundleName, isDirectory: true)
        let plistURL = app.appendingPathComponent("Info.plist")
        var plist = Self.readPlist(plistURL) ?? [:]
        plist["CFBundleDisplayName"] = entry.name
        Self.writeIcon(for: entry, into: app, plist: &plist)
        try Self.writePlist(plist, to: plistURL)
        GameTVHook.install(into: app)   // TV + controller → iPhone screen black (NSPiOSTV)

        let previous = Self.readPlist(target.appendingPathComponent("LCAppInfo.plist"))
        try writeLiveContainerInfo(in: app, previous: previous, entry: entry,
                                   bundleID: plist["CFBundleIdentifier"] as? String)

        try replaceApp(at: target, with: app)
        Self.resetShaderPrep(target: target, entry: entry)
    }

    /// Only delete the installed game once the new one is in place: its RomFS can be the only copy of the game data
    private func replaceApp(at target: URL, with app: URL) throws {
        let fm = FileManager.default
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
    }

    private static func backupURL(_ target: URL) -> URL { target.appendingPathExtension("old") }

    /// NSPiOS ended in the middle of the exchange: bring back the old game or delete the rest.
    private func recoverInstall(_ entry: GameEntry) {
        guard let apps = LiveContainer.applicationsDir else { return }
        let fm = FileManager.default
        let target = apps.appendingPathComponent(entry.bundleName, isDirectory: true), backup = Self.backupURL(target)
        guard fm.fileExists(atPath: backup.path) else { return }
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: backup) } else { try? fm.moveItem(at: backup, to: target) }
    }

    /// New package → show the shader preparation again on the next start. The shell remembers "done" in
    /// Library/Caches of the data container by name + size of the library; that often stays the same with a new build,
    /// and the preparation was then skipped. Shaders already compiled come from the system cache (< 1 ms per shader).
    /// `full`: also delete the game's Metal shader cache so that everything is really compiled again ("Reload shaders" menu).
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
        if full {   // Depending on the system, Metal also puts its cache in Caches/<bundle ID>/com.apple.metal
            for sub in (try? fm.contentsOfDirectory(atPath: caches.path)) ?? [] {
                let metal = caches.appendingPathComponent(sub, isDirectory: true).appendingPathComponent("com.apple.metal")
                if fm.fileExists(atPath: metal.path), (try? fm.removeItem(at: metal)) != nil { removed += 1 }
            }
            // Backup of the cache and the marker "everything prepared once" (dm_shader_prep.m, keep_dir)
            let kept = caches.deletingLastPathComponent().appendingPathComponent("Application Support/nspios-metal", isDirectory: true)
            if fm.fileExists(atPath: kept.path), (try? fm.removeItem(at: kept)) != nil { removed += 1 }
        }
        return removed
    }

    /// "Reload shaders" menu: all shaders of the game are prepared again on the next start (with a progress page).
    func reloadShaders(_ entry: GameEntry) {
        guard let app = installedApp(entry) else {
            message = L("\(entry.name): not installed", "\(entry.name): nicht installiert")
            return
        }
        Self.resetShaderPrep(target: app, entry: entry, full: true)
        message = L("\(entry.name): shaders are prepared again at the next start",
                    "\(entry.name): Shader werden beim nächsten Start neu vorbereitet")
    }

    /// LCAppInfo.plist (data container) as LiveContainer itself writes it, without preparation/signature markers, so that
    /// LiveContainer prepares and signs the new binary on the next start from its list.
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

        // Data container with LCContainerInfo.plist, as LiveContainer creates it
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

    /// Retrofit installations without a (complete) LCAppInfo.plist for LiveContainer: if the file or the data container in it
    /// is missing (LiveContainer may create it empty when showing the app), container entries are added.
    /// Existing entries, including LiveContainer's signature markers, are kept.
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
        // Create the container folder + LCContainerInfo.plist (without touching existing markers)
        try? writeLiveContainerInfo(in: app, previous: info, entry: entry, bundleID: plist["CFBundleIdentifier"] as? String,
                                    keepPreparation: true)
        try? writeEnvironment(entry)
    }

    /// Markers by which LiveContainer recognises a prepared/signed binary.
    private static func isPreparationKey(_ key: String) -> Bool {
        key == "LCPatchRevision" || key == "LCJITLessSignID" || key == "LCExpirationDate" || key == "LCTeamId"
    }

    /// Has LiveContainer already prepared and signed the (current) game? Only then does starting from NSPiOS work.
    func isPreparedByLiveContainer(_ entry: GameEntry) -> Bool {
        guard let app = installedApp(entry),
              let info = Self.readPlist(app.appendingPathComponent("LCAppInfo.plist")) else { return false }
        return info["LCPatchRevision"] != nil
    }

    /// App icon from the control data (icon_*.dat = JPEG); the packer cannot write it itself on iOS.
    private static func writeIcon(for entry: GameEntry, into app: URL, plist: inout [String: Any]) {
        // Unpacked folder deleted after the build: take the remembered icon, otherwise the rebuilt app would have none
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

    // MARK: - Cleaning up

    /// Deletes what is no longer needed after building. What makes a rebuild fast is kept:
    /// rewritten game code (build/patched) and the shader capture.
    func cleanUp(_ entry: GameEntry, deleteNCAs: Bool) async {
        let tid = entry.titleID
        let source = URL(fileURLWithPath: entry.exefsPath).deletingLastPathComponent()
        let app = installedApp(entry)
        let freed = await Task.detached(priority: .utility) {
            // Caches stay (translation cache per shader, library cache ≤ 2 GB, shell, packer): otherwise every rebuild
            // translates everything again (Outlast: ~5 min instead of seconds). Only older states of them go.
            Self.cleanOldShaders(tid, installed: app) + Self.cleanWork(tid, keepCaches: true) + (deleteNCAs ? Self.deleteNCAs(in: source) : 0) + Self.cleanTemp()
        }.value
        if freed > 1_000_000 {
            message = L("Cleaned up · \(formatBytes(freed)) freed", "Aufgeräumt · \(formatBytes(freed)) frei")
        }
    }

    /// Clean up all games (Settings › Clean up): leftovers and old shader states. The current state stays so that the
    /// next build is fast. `caches`: delete it too (Settings › Build cache), the next build then translates everything again.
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

    /// Older shader libraries and translation caches of the game; the state in use always stays.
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

    /// Shader libraries of games that no longer exist in NSPiOS.
    nonisolated static func cleanOrphanedShaders(games: Set<String>) -> Int64 {
        let known = Set(games.map { $0.uppercased() })
        return ((try? FileManager.default.contentsOfDirectory(at: shaderCache, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.range(of: "^[0-9A-Fa-f]{16}$", options: .regularExpression) != nil && !known.contains($0.lastPathComponent.uppercased()) }
            .reduce(Int64(0)) { $0 + remove($1) }
    }

    /// Folder names a game uses as its source.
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
        // App trees (the finished app is already in LiveContainer), translated shaders (are in the app), intermediate states
        for name in ["build/vkroot", "build/ios", "build/gl", "gl_prebuilt", "ue_shaders", "extract"] {
            freed += remove(pack.appendingPathComponent(name))
        }
        let shader = pack.appendingPathComponent("shader")
        if keepCaches {
            // Only the finished libraries (b-<chain>.img / b-<chain>/, already in the app); the cache per shader
            // (cas-*.db) stays so that the next build only translates new shaders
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
        // Logs: keep the last 5
        let logs = game.appendingPathComponent("logs")
        let files = ((try? fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)) ?? [])
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in files.dropFirst(5) { freed += remove(old) }
        return freed
    }

    /// Game shell, working copy of the packer and downloaded profiles; NSPiOS fetches or creates them again on the next build.
    nonisolated static func cleanTools() -> Int64 {
        remove(GameBuilder.shellPath.deletingLastPathComponent()) + remove(GameBuilder.packerPath)
            + remove(GameBuilder.root.appendingPathComponent("cache", isDirectory: true))
    }

    /// Temporary files of the engine (Python calls, downloads, test runs).
    nonisolated static func cleanTemp() -> Int64 {
        let tmp = FileManager.default.temporaryDirectory
        let items = (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.lastPathComponent.hasPrefix("nspios-") || $0.lastPathComponent.hasPrefix("NSPiOS-") || $0.pathExtension == "tmp" }
            .reduce(Int64(0)) { $0 + remove($1) }
    }

    /// Encrypted NCA files in the source folder; nobody needs them after building (RomFS/ExeFS are unpacked).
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

    // MARK: - Settings (the game's Documents/env.txt)

    /// Mods and DLC for starting without a rebuild: as hard links (no extra storage) in the game's Documents folder,
    /// so that the game also sees them in another LiveContainer process. Returns the paths relative to Documents
    /// (the shell changes to Documents before the start, as with DM_VK_CAPTURE=vkcap).
    /// Unchanged sources (same files, sizes, times) are not linked again.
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

        // Fingerprint of the sources: if nothing changes, everything stays as it is (the game keeps starting quickly)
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
        // Clean up folders from earlier (links next to the game)
        try? fm.removeItem(at: GameBuilder.gamesRoot.appendingPathComponent(entry.titleID, isDirectory: true).appendingPathComponent("aoc"))
        return (wanted.filter { $0.rel.hasPrefix("nspios/mods/") }.map(\.rel), aocRel)
    }

    /// Mods on/off: update env.txt (romfs overlay) and cheats at once; takes effect on the next start.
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

    /// 60 fps switch of the game settings: set up in the background (the engine may be busy with a build), then report it.
    func setFPS60(_ on: Bool, plan: FPS60.Plan, titleID: String) async {
        guard let start = game(titleID) else { return }
        do {
            let outcome = try await FPS60.set(on, plan: plan, game: start)
            guard var entry = game(titleID) else { return }
            entry.settings[FPS60.key] = outcome.setting
            save(entry)
            applyModsWithoutRebuild(entry)
            if outcome.needsBuild, installedApp(entry) != nil {
                try? await Task.sleep(for: .seconds(0.8))   // until the settings are closed: only then can the question appear
                fps60Rebuild = (entry, on)
            } else {
                message = on && outcome.partial
                    ? L("60 fps is on for \(entry.name), but not every known correction works here. Too fast? Turn it off again.",
                        "60 fps ist an für \(entry.name), aber nicht jede bekannte Korrektur geht hier. Läuft es zu schnell, wieder ausschalten.")
                    : on ? L("60 fps is on for \(entry.name) – from the next start", "60 fps ist an für \(entry.name) – ab dem nächsten Start")
                             : L("60 fps is off for \(entry.name)", "60 fps ist aus für \(entry.name)")
            }
        } catch {
            errorMessage = L("60 fps could not be set up: \(error.localizedDescription)", "60 fps ließ sich nicht einrichten: \(error.localizedDescription)")
        }
    }

    /// Prefix for settings that only apply when playing on the TV (TV mode).
    static let tvPrefix = "TV:"

    /// Heap too small (log of the last start: "SetHeapSize OOM: req X > cap Y"): enlarge the heap region to the request,
    /// following upstream's heap check (dm/games/profile_guess.py heap_signals), which upstream only runs on the Mac.
    /// The values come from the boot lines of the same log; the result stays in the game's settings.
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
        guard !entry.isRecomp, let docs = documents(entry) else { return }
        var entry = entry
        if let data = try? Data(contentsOf: docs.appendingPathComponent("log.txt"), options: .mappedIfSafe),
           data.range(of: Data("SetHeapSize OOM".utf8)) != nil,   // otherwise do not search the whole log (on every start)
           case let log = String(decoding: data, as: UTF8.self),
           let fix = Self.heapFix(log: log), fix.contains(where: { entry.settings[$0.key] != $0.value }) {
            for (key, value) in fix { entry.settings[key] = value }
            save(entry)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        var values = entry.settings.filter { !$0.key.hasPrefix(Self.tvPrefix) }
        if tv {
            // TV mode: the game's own values for the TV take precedence (the shell switches to docked itself)
            for (key, value) in entry.settings where key.hasPrefix(Self.tvPrefix) {
                values[String(key.dropFirst(Self.tvPrefix.count))] = value
            }
        }
        values[GameBuilder.originalShellKey] = nil   // for the build only
        FPS60.apply(to: &values, game: entry)
        // romfs mods at run time (no rebuild): active mod folders before the game's RomFS (the first one wins);
        // DLC: <index>/ → romfs of the DLC (index = DLC ID − game ID − 0x1000), also without a rebuild
        let runtime = syncRuntimeContent(entry, docs: docs)
        if !runtime.overlays.isEmpty, values["DM_ROMFS_OVERLAY"] == nil {
            values["DM_ROMFS_OVERLAY"] = runtime.overlays.joined(separator: ":")
        }
        if values["DM_AOC_DIR"] == nil, let aoc = runtime.aoc { values["DM_AOC_DIR"] = aoc }
        // Games without a profile: log NVN objects so that a crash when the graphics start can be traced to a call
        if entry.program.isExperimental, values["DM_NVN_LOG"] == nil { values["DM_NVN_LOG"] = "1" }
        // Games without a profile: save shaders that are not in the table while playing (the next rebuild translates them)
        if entry.program.isExperimental, values["DM_NVN_SHDUMP"] == nil {
            try? fm.createDirectory(at: docs.appendingPathComponent("nvncap"), withIntermediateDirectories: true)
            values["DM_NVN_SHDUMP"] = "nvncap"
        }
        // Games without a profile: on the first start the shell unpacks all Unreal packages once with the game's own decoder
        // (Oodle, e.g. Outlast) and stores every shader in them like a capture (nvncap/ue3_scan.txt = done);
        // the next rebuild then translates all of them at once instead of bit by bit while playing
        // NSPiOS already read the packages itself during the build (LZ4/zlib, static_keys.txt not empty): the shell does not
        // have to search again at the start
        let staticKeys = GameBuilder.gamesRoot.appendingPathComponent(entry.titleID)
            .appendingPathComponent("nvncap").appendingPathComponent("static_keys.txt")
        // Oodle packages (Outlast 2): only the shell reads those, even if NSPiOS already found open shaders (GlobalShaderCache)
        let oodlePackages = Self.hasOodlePackages(entry.titleID)
        let readByNSPiOS = !oodlePackages && ((try? fm.attributesOfItem(atPath: staticKeys.path)[.size] as? Int) ?? 0) > 0
        if entry.program.isExperimental, values["DM_OODLE_UE3"] == nil, values["DM_NVN_SHDUMP"] != nil, !readByNSPiOS {
            values["DM_OODLE_UE3"] = values["DM_NVN_SHDUMP"]
        }
        // Unreal Engine 3 without a profile (Outlast, Outlast 2 …): like every UE3 profile in nxnative (Batman, Borderlands 3)
        // upload the textures the CPU writes (texture streaming); otherwise they stay empty, and an empty BC block
        // is black and looks like missing light / missing shadows
        // (also Oodle UE3 such as Outlast 2: only the shell reads its packages, DM_OODLE_UE3 is then already set above)
        let isUE3 = readByNSPiOS || values["DM_OODLE_UE3"] != nil
            || fm.fileExists(atPath: staticKeys.deletingLastPathComponent().appendingPathComponent("reading.txt").path)
        if entry.program.isExperimental, isUE3 {
            if values["DM_TEX_FLUSH_UPLOAD"] == nil { values["DM_TEX_FLUSH_UPLOAD"] = "1" }
            if values["DM_TEX_DIRTY_UPLOAD"] == nil { values["DM_TEX_DIRTY_UPLOAD"] = "1" }
        }
        // Shader preparation before the game starts: all cores (the shell otherwise takes cores − 2, at most 6);
        // once and with a progress page, the waiting time matters more than the heat
        if values["DM_SHADER_PREP_THREADS"] == nil {
            values["DM_SHADER_PREP_THREADS"] = String(max(2, ProcessInfo.processInfo.activeProcessorCount))
        }
        var lines = values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        // Shader capture always on: in the capture version for the finished build, in the finished version for shaders
        // that only appear later in the game (a rebuild then takes them in).
        if entry.program.needsCapture {
            try fm.createDirectory(at: docs.appendingPathComponent("vkcap"), withIntermediateDirectories: true)
            lines.append("DM_VK_CAPTURE=vkcap")
        }
        let text = "# NSPiOS – per-game settings (edit them in NSPiOS)\n" + lines.joined(separator: "\n") + "\n"
        try text.write(to: docs.appendingPathComponent("env.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: - Check the capture (when returning to NSPiOS)

    func refresh() async {
        load()
        if let tid = resumeAfterLoad, !buildActive, let entry = game(tid) {
            resumeAfterLoad = nil
            message = L("Continuing the interrupted build of \(entry.name) …", "Setze den unterbrochenen Bau von \(entry.name) fort …")
            Task { await rebuild(entry, recapture: false) }
        }
        for entry in games { repairLiveContainerInfo(entry) }
        if game(MCLA.titleID) != nil { updateRecomp() }
        for entry in games where entry.state == .ready && !entry.isRecomp {
            let count = await capturedNames(entry, live: true).count
            if captured[entry.titleID] != count { captured[entry.titleID] = count }
        }
        for entry in games where entry.state == .needsCapture {
            let count = await capturedNames(entry, live: true).count
            if captured[entry.titleID] != count { captured[entry.titleID] = count }
            // Capture complete → finish the build automatically
            if entry.expectedShaders > 0, count >= Self.autoFinishThreshold(entry.expectedShaders),
               game(entry.titleID)?.state == .needsCapture, !buildActive,
               !autoFinishing.contains(entry.titleID), autoFinishFailed[entry.titleID] != count,
               !GameBuilder.shared.running, !JIT.gameNeedsJIT(entry) || JIT.enabled {
                autoFinishing.insert(entry.titleID)
                await buildAndInstall(entry, final: true)
                autoFinishing.remove(entry.titleID)
                // Failed: do not repeat it with the same capture every time NSPiOS opens
                autoFinishFailed[entry.titleID] = game(entry.titleID)?.state == .needsCapture ? count : nil
            }
        }
    }

    /// From here on the build is finished automatically: 99 %. A few shaders only appear later in the game and are
    /// added by a later rebuild.
    nonisolated static func autoFinishThreshold(_ expected: Int) -> Int {
        max(1, Int((Double(expected) * 0.99).rounded(.down)))
    }

    /// Newly captured shaders since the last finished build (for "Update shaders").
    func newShaders(_ entry: GameEntry) -> Int {
        guard entry.state == .ready, let built = entry.builtShaders else { return 0 }
        return max(0, (captured[entry.titleID] ?? 0) - built)   // refresh() counts; the menu is redrawn often
    }

    func capturedCount(_ entry: GameEntry) -> Int {
        Self.captureNames(docs: documents(entry), titleID: entry.titleID, experimental: entry.program.isExperimental, live: true).count
    }

    /// Captured shaders (file names): saved in NSPiOS and, with `live`, in the game's Documents folder.
    /// Read in the background so that the interface does not freeze (Outlast: over 40,000 file names).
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
        for (folder, ext) in experimental ? [("vkcap", ".spv"), ("nvncap", ".ctl")] : [("vkcap", ".spv")] {   // nvncap: NVN shaders saved while playing
            for dir in live ? [docs, game] : [game] {
                for name in (try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path)) ?? [] where name.hasSuffix(ext) {
                    names.insert(name)
                }
            }
        }
        return names
    }

    // MARK: - Starting / deleting

    func launch(_ entry: GameEntry, tv: Bool = false) {
        if entry.isRecomp {
            guard !recompBusy else {
                errorMessage = L("\(entry.name) is still being unpacked.", "\(entry.name) wird noch entpackt.")
                return
            }
            updateRecomp()
            if let missing = game(entry.titleID)?.lastError { errorMessage = missing; return }
        }
        guard installedApp(entry) != nil else {
            errorMessage = L("The game is not installed in LiveContainer.", "Das Spiel ist nicht in LiveContainer installiert.")
            return
        }
        try? writeEnvironment(entry, tv: tv)
        if !entry.isRecomp { ModStore.syncCheats(entry, documents: documents(entry)) }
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
        guard !activeBuilds.contains(entry.titleID) else {   // otherwise the running build creates the game again
            errorMessage = L("\(entry.name) is being built – cancel the build first.", "\(entry.name) wird gerade gebaut – brich zuerst den Bau ab.")
            return
        }
        guard !(entry.isRecomp && recompBusy) else {
            errorMessage = L("\(entry.name) is still being unpacked.", "\(entry.name) wird noch entpackt.")
            return
        }
        let fm = FileManager.default
        if entry.isRecomp, keepSaves, let docs = documents(entry) {   // several GB of game data next to the saves
            try? fm.removeItem(at: docs.appendingPathComponent(MCLA.dataFolder))
        }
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

    // MARK: - Game with a program of its own (MCLA.swift)

    /// Its files are being unpacked right now (FileStore)
    var recompBusy = false

    private var recompEntry: GameEntry {
        game(MCLA.titleID) ?? GameEntry(
            titleID: MCLA.titleID, name: MCLA.name,
            exefsPath: Self.savedExeFS(MCLA.titleID).path,
            romfsPath: Self.savedExeFS(MCLA.titleID).deletingLastPathComponent().appendingPathComponent("romfs").path,
            dataUUID: MCLA.dataUUID, state: .failed, packerTag: "", expectedShaders: 0, engine: MCLA.engineID)
    }

    /// Where its data belongs, and a folder on the same volume for unpacking; nil without LiveContainer
    func recompFolders() -> (data: URL, work: URL)? {
        guard LiveContainer.isAvailable, let docs = documents(recompEntry) else { return nil }
        return (docs.appendingPathComponent(MCLA.dataFolder, isDirectory: true),
                docs.deletingLastPathComponent().appendingPathComponent("nspios-work", isDirectory: true))
    }

    /// What is there: its program (the app) and the data from the disc
    func recompParts() -> (engine: String?, data: Bool) {
        let entry = recompEntry
        let version = installedApp(entry).map { Self.readPlist($0.appendingPathComponent("Info.plist"))?["CFBundleShortVersionString"] as? String ?? "?" }
        return (version, recompFolders().map { MCLA.firstMissing(in: $0.data) == nil } ?? false)
    }

    /// Puts the app next to the other games in LiveContainer; saves and settings stay.
    func installRecompEngine(_ app: URL) throws {
        guard let apps = LiveContainer.applicationsDir else { throw RecompError.needsLiveContainer }
        let entry = recompEntry
        let target = apps.appendingPathComponent(entry.bundleName, isDirectory: true)
        let plistURL = app.appendingPathComponent("Info.plist")
        var plist = Self.readPlist(plistURL) ?? [:]
        plist["CFBundleDisplayName"] = entry.name
        try Self.writePlist(plist, to: plistURL)
        try writeLiveContainerInfo(in: app, previous: Self.readPlist(target.appendingPathComponent("LCAppInfo.plist")), entry: entry,
                                   bundleID: MCLA.bundleID)
        try replaceApp(at: target, with: app)
    }

    /// Card in the Games tab with what is still missing
    func updateRecomp() {
        var entry = recompEntry
        let parts = recompParts()
        entry.state = parts.engine != nil && parts.data ? .ready : .failed
        switch (parts.engine != nil, parts.data) {
        case (true, true): entry.lastError = nil
        case (true, false): entry.lastError = L("Still needed: your game (ISO, ZIP, RAR, 7z or folder)", "Fehlt noch: dein Spiel (ISO, ZIP, RAR, 7z oder Ordner)")
        case (false, true): entry.lastError = L("Still needed: the MCLA 4iOS app (IPA)", "Fehlt noch: die App MCLA 4iOS (IPA)")
        case (false, false): entry.lastError = L("Still needed: your game and the MCLA 4iOS app (IPA)", "Fehlt noch: dein Spiel und die App MCLA 4iOS (IPA)")
        }
        if entry != game(MCLA.titleID) { save(entry) }
    }

    /// Rebuild: finished directly if there is a capture, otherwise a capture run.
    func rebuild(_ entry: GameEntry, recapture: Bool) async {
        guard !entry.isRecomp else { return }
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

    /// Update/other version: new unpacked files (e.g. with an update applied) for the same game.
    func update(_ entry: GameEntry, with program: GameProgram) async {
        var entry = entry
        entry.exefsPath = program.exefs.path
        entry.romfsPath = program.romfs.path
        entry.version = program.version
        save(entry)
        await buildAndInstall(entry, final: !entry.program.needsCapture || capturedCount(entry) > 0)
    }

    /// Built with another game shell than now: "Update game shell" (rebuild with caches, without unpacking again).
    func shellOutdated(_ entry: GameEntry) -> Bool { GameBuilder.shellOutdated(entry) }

    var needsRebuildForShell: [String] {
        games.filter { $0.packerTag != GameBuilder.shellTag }.map(\.titleID)
    }

    /// All programs in the unpacked folders (for "Add game").
    nonisolated static func availablePrograms(in extractedDir: URL, allVersions: Bool = false) -> [GameProgram] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: extractedDir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        var seen = Set<String>()
        let all = folders.flatMap { GameBuilder.findPrograms(in: $0) }
        if allVersions { return all }
        // newest version of each game first
        return all.sorted { $0.version > $1.version }.filter { seen.insert($0.titleID).inserted }
    }
}
