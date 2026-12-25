import Foundation
import CryptoKit
import UIKit

/// Ein Programm (Spiel) in einem entpackten Ordner: exefs/ + romfs/ (bei Doppel-Cartridges exefs_<ID>/romfs_<ID>).
struct GameProgram: Identifiable, Hashable, Sendable {
    let titleID: String
    let exefs: URL
    let romfs: URL
    /// Titelversion der Dateien (0 = Basisspiel; „Mit Update entpacken“ vermerkt die Update-Version).
    var version: UInt32 = 0
    var id: String { titleID }

    /// Version, für die das nxnative-Profil gemacht und getestet ist.
    var wantedVersion: UInt32 { profile?.version ?? 0 }
    /// Weitere Versionen, die das Profil beim Packen zusätzlich braucht (Basisspiel und/oder ein anderes Update).
    var extraVersions: [UInt32] { (profile?.shaderVersions ?? []).filter { $0 != version } }
    var versionMatches: Bool { wantedVersion == 0 || version == wantedVersion }

    /// Hinweis, wenn die Dateien nicht der Version des Profils entsprechen (sonst oft Grafikfehler).
    var versionHint: String? {
        guard !versionMatches, let profile else { return nil }
        let wanted = profile.versionName.isEmpty ? "v\(profile.version)" : "\(profile.versionName) (v\(profile.version))"
        let have = version == 0 ? L("base game", "Basisspiel") : "v\(version)"
        return L("Profile is made for update \(wanted), your files: \(have). Use „Extract with update…“ on the base game, otherwise graphics may break.",
                 "Profil ist für Update \(wanted) gemacht, deine Dateien: \(have). Nutze „Mit Update entpacken …“ beim Basisspiel, sonst kann die Grafik kaputt sein.")
    }

    /// Titel-ID des echten nxnative-Profils: die eigene, sonst die eines Profils, das genau diesen main-Build registriert
    /// (dieselbe Version unter anderer Titel-ID, z. B. eine andere Region – der Packer packt sie mit diesem Profil).
    var profileTitleID: String? {
        if GameBuilder.profileIndex[titleID] != nil { return titleID }
        return GameBuilder.mainBuildID(exefs: exefs).flatMap { GameBuilder.buildIndex[$0] }
    }
    /// Echtes Profil (Index), sonst ein vorläufiges, das NSPiOS aus den Spieldateien erzeugt hat.
    var profile: GameProfileInfo? { profileTitleID.flatMap { GameBuilder.profileIndex[$0] } ?? GameBuilder.provisionalInfo(titleID) }
    var name: String { profile.flatMap { $0.name.isEmpty || $0.name == titleID ? nil : $0.name } ?? GameBuilder.controlName(exefs.deletingLastPathComponent()) ?? titleID }
    /// Ohne echtes Profil: experimentell (vorläufiges Profil aus den Dateien).
    var isExperimental: Bool { profileTitleID == nil }
    var isSupported: Bool { profile == nil || profile?.status == "ok" || profile?.status == "provisional" }
    /// Grafikweg „vulkan-capture“: das Spiel erzeugt seine Shader erst beim Laufen (Aufnahme nötig).
    var needsCapture: Bool { profile?.route == "vulkan-capture" }

    var unsupportedReason: String? {
        switch profile?.status {
        case nil, "ok", "provisional": return nil
        case "mac_only": return L("Shaders only unpack on a Mac", "Shader nur auf einem Mac entpackbar")
        case "multi_program": return L("Launcher title – not supported", "Launcher-Titel – nicht unterstützt")
        case "gl": return L("OpenGL game – not yet", "OpenGL-Spiel – noch nicht")
        case "arm32": return L("32-bit game – Apple chips can't run it", "32-Bit-Spiel – läuft nicht auf Apple-Chips")
        default: return L("Not supported", "Nicht unterstützt")
        }
    }
}

struct GameProfileInfo: Sendable {
    let name: String
    let route: String
    let status: String
    /// Titelversion, für die das Profil gemacht ist (0 = Basisspiel), und ihr Anzeigename (z. B. 1.4.0).
    var version: UInt32 = 0
    var versionName: String = ""
    /// Versionen, aus denen die Shader-Tabellen stammen – alle müssen beim Packen da sein (meist nur `version`).
    var shaderVersions: [UInt32] = []
    /// Build-IDs von main, die das Profil registriert (Kleinbuchstaben, 32 Hex-Ziffern).
    var mainBuilds: [String] = []
    /// Vorläufiges Profil eines Spiels mit virtuellem Adressspeicher und eigenem Heap: das Speicher-Layout ist nur geraten
    /// (upstream prüft es mit einem Probelauf auf dem Mac) – schwarzer Bildschirm möglich.
    var guessedMemory = false
}

enum GameBuilderError: LocalizedError {
    case shellDownload(String)
    case shellChecksum
    case packerMissing
    case pack(String)

    var errorDescription: String? {
        switch self {
        case .shellDownload(let m): return L("Shell download failed: ", "Shell-Download fehlgeschlagen: ") + m
        case .shellChecksum: return L("Shell checksum mismatch.", "Prüfsumme der Shell stimmt nicht.")
        case .packerMissing: return L("Packer is missing from this build.", "Packer fehlt in diesem Build.")
        case .pack(let m): return m
        }
    }
}

/// Baut aus entpackten Spieldateien eine nxnative-App (ns2ios-shell), komplett auf dem Gerät.
@MainActor
final class GameBuilder: ObservableObject {
    /// Titel-ID des Spiels, das gerade gebaut wird.
    @Published private(set) var currentTitle: String?
    static let shared = GameBuilder()

    // ns2ios-shell-Release, zu dem der gebündelte Packer gehört. Jeder Build nimmt das neueste upstream-Release
    // (scripts/fetch_deps.sh) und schreibt es nach py/upstream.json: Shell, Packer und Profile passen immer zusammen.
    private nonisolated static let upstream: [String: String] = {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("py/upstream.json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return [:] }
        return json
    }()
    nonisolated static let shellTag = upstream["tag"] ?? "v0.0.0047"
    nonisolated static let shellFile = upstream["shellFile"] ?? "ns2ios-20261121-ba34f1b-ba34f1b.zip"
    nonisolated static let shellURL = URL(string: upstream["shellURL"] ?? "")
        ?? URL(string: "https://github.com/xinerqu/ns2ios-shell/releases/download/v0.0.0047/ns2ios-20261121-ba34f1b-ba34f1b.zip")!
    nonisolated static let shellSHA256 = upstream["shellSHA256"] ?? "fb5175921a6ac63c82797093d2d66ddf7737952d7e2c56452eebfcc0c23dec4c"

    /// Eigene, aus dem Quellcode gebaute Shell (scripts/build_shell.sh, mit Symboltabelle im Release): nur für Spiele ohne
    /// Profil. Liegt entweder als Download bereit (url) oder schon in der App (shell/, scripts/public_ipa.sh).
    nonisolated static let ownShell: (file: String, url: URL?, sha: String)? = {
        guard let file = upstream["ownShellFile"], let sha = upstream["ownShellSHA256"] else { return nil }
        let url = upstream["ownShellURL"].flatMap { URL(string: $0) }
        guard url != nil || bundledShell(file) != nil else { return nil }
        return (file, url, sha)
    }()

    private nonisolated static func bundledShell(_ file: String) -> URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent("shell/\(file)"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// Commit von ns2ios-shell, zu dem der Packer gehört (Profile werden von genau diesem Stand geladen).
    nonisolated static let packerCommit = upstream["commit"] ?? "ba34f1ba3e22ed18d215d73f50f76dfdb60f015e"

    /// Alle Spiele mit nxnative-Profil (aus profiles_index.tsv im gebündelten Packer).
    nonisolated static let profileIndex: [String: GameProfileInfo] = {
        guard let url = bundledPacker?.appendingPathComponent("profiles_index.tsv"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var index: [String: GameProfileInfo] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4 else { continue }
            index[f[0].uppercased()] = GameProfileInfo(name: f[1], route: f[2], status: f[3],
                                                       version: f.count > 4 ? UInt32(f[4]) ?? 0 : 0,
                                                       versionName: f.count > 5 ? f[5] : "",
                                                       shaderVersions: f.count > 6 ? f[6].split(separator: " ").compactMap { UInt32($0) } : [],
                                                       mainBuilds: f.count > 7 ? f[7].split(separator: " ").map { $0.lowercased() } : [])
        }
        return index
    }()

    /// main-Build-ID → Titel-ID des Profils, das sie registriert.
    nonisolated static let buildIndex: [String: String] = {
        var index: [String: String] = [:]
        for (tid, info) in profileIndex.sorted(by: { $0.key < $1.key }) {
            for bid in info.mainBuilds where index[bid] == nil { index[bid] = tid }
        }
        return index
    }()

    private nonisolated(unsafe) static let buildIDCache = NSCache<NSString, NSString>()   // NSCache ist selbst threadsicher

    /// Build-ID des Hauptprogramms (NSO-Header 0x40, 16 Bytes, wie der Packer sie liest).
    nonisolated static func mainBuildID(exefs: URL) -> String? {
        let key = exefs.path as NSString
        if let hit = buildIDCache.object(forKey: key) { return hit.length == 0 ? nil : hit as String }
        var id = ""
        if let handle = try? FileHandle(forReadingFrom: exefs.appendingPathComponent("main")) {
            defer { try? handle.close() }
            if let head = try? handle.read(upToCount: 0x50), head.count == 0x50, head.prefix(4) == Data("NSO0".utf8) {
                id = head[0x40..<0x50].map { String(format: "%02x", $0) }.joined()
            }
        }
        buildIDCache.setObject(id as NSString, forKey: key)
        return id.isEmpty ? nil : id
    }

    // MARK: - Vorläufige Profile (Spiele ohne nxnative-Profil)

    nonisolated static func provisionalInfo(_ titleID: String) -> GameProfileInfo? {
        let mark = packerPath.appendingPathComponent("dm/games/\(titleID)/NSPIOS_PROVISIONAL")
        guard let data = try? Data(contentsOf: mark),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return GameProfileInfo(name: "", route: json["route"] as? String ?? "nvn", status: json["status"] as? String ?? "provisional",
                               guessedMemory: json["heap_check"] as? Bool ?? false)
    }

    /// Spielname aus control/control.nacp eines entpackten Ordners (erste Sprache mit Namen, Englisch zuerst).
    nonisolated static func controlName(_ folder: URL) -> String? {
        guard let nacp = try? Data(contentsOf: folder.appendingPathComponent("control/control.nacp")), nacp.count >= 0x3000 else { return nil }
        for language in 0..<16 {
            let raw = nacp.bytes(language * 0x300, 0x200).prefix { $0 != 0 }
            if !raw.isEmpty { return String(decoding: raw, as: UTF8.self) }
        }
        return nil
    }

    /// Legt für ein Spiel ohne Profil ein vorläufiges an (profile_guess.py) – oder meldet, warum es nicht geht.
    func prepareProvisional(_ program: GameProgram) async throws {
        guard program.profileTitleID == nil else { return }
        if FileManager.default.fileExists(atPath: Self.packerPath.appendingPathComponent("dm/games/\(program.titleID)/game.tsv").path),
           Self.provisionalInfo(program.titleID)?.status == "provisional" { return }
        progress = L("Analysing the game files …", "Analysiere die Spieldateien …")
        defer { progress = nil }
        let packer = try await ensurePacker()
        let result = try await PythonEngine.shared.call("nspios_engine.provisional", "make", args: [
            "packer": packer.path, "tid": program.titleID, "exefs": program.exefs.path, "romfs": program.romfs.path,
            "name": Self.controlName(program.exefs.deletingLastPathComponent()) ?? program.titleID,
            "version": Int(program.version),
        ])
        let info = result as? [String: Any] ?? [:]
        let status = info["status"] as? String ?? ""
        guard status == "provisional" || status == "registered" else {
            let reason = info["reason"] as? String ?? status
            throw GameBuilderError.pack(L("This game can't run natively on iPhone: \(reason)", "Dieses Spiel kann nicht nativ auf dem iPhone laufen: \(reason)"))
        }
    }

    @Published private(set) var running = false
    /// „Bau abbrechen“: Datei, die der Packer (packer.py) beobachtet; das Flag prüft build() zwischen den Schritten.
    private var cancelURL: URL?
    private(set) var cancelRequested = false

    func cancel() {
        guard running else { return }
        cancelRequested = true
        progress = L("Cancelling …", "Breche ab …")
        if let cancelURL { FileManager.default.createFile(atPath: cancelURL.path, contents: Data()) }
    }

    private func checkCancel() throws {
        if cancelRequested { throw GameBuilderError.pack(L("Build cancelled.", "Bau abgebrochen.")) }
    }
    @Published private(set) var progress: String?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    private func endBackgroundWork() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    nonisolated static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NSPiOS", isDirectory: true)
    }
    nonisolated static var gamesRoot: URL { root.appendingPathComponent("Games", isDirectory: true) }
    /// DLC eines Spiels: <Games>/<ID>/dlc/<DLC-ID>/romfs (bleibt über Neubauten und Updates erhalten).
    nonisolated static func dlcRoot(_ titleID: String) -> URL {
        gamesRoot.appendingPathComponent(titleID, isDirectory: true).appendingPathComponent("dlc", isDirectory: true)
    }

    nonisolated static func dlcIDs(_ titleID: String) -> [String] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(atPath: dlcRoot(titleID).path)) ?? []
        return dirs.filter { fm.fileExists(atPath: dlcRoot(titleID).appendingPathComponent("\($0)/romfs").path) }.sorted()
    }

    nonisolated static var shellPath: URL { root.appendingPathComponent("shell/\(shellFile)") }
    nonisolated static var packerPath: URL { root.appendingPathComponent("packer", isDirectory: true) }
    nonisolated static var bundledPacker: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let url = resources.appendingPathComponent("py/packer", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("scripts/nxn_pack.py").path) ? url : nil
    }

    // MARK: - Programme finden

    /// Sucht exefs/romfs-Paare in einem entpackten Ordner (NSPiOS legt sie als romfs/exefs bzw. romfs_<ID>/exefs_<ID> an).
    nonisolated static func findPrograms(in folder: URL) -> [GameProgram] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        // „ExeFS“ neben „exefs“ (aus der Dateien-App) ist möglich: der erste gilt, statt abzustürzen
        let dirs = Dictionary(children
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .map { ($0.lastPathComponent.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

        let marker = folder.appendingPathComponent(PackageReader.versionMarker)
        let version = (try? String(contentsOf: marker, encoding: .utf8))
            .flatMap { UInt32($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0

        var result: [GameProgram] = []
        for (name, exefs) in dirs where name == "exefs" || name.hasPrefix("exefs_") {
            let suffix = String(name.dropFirst("exefs".count))
            guard let romfs = dirs["romfs" + suffix],
                  let tid = titleID(npdm: exefs.appendingPathComponent("main.npdm")) else { continue }
            result.append(GameProgram(titleID: tid, exefs: exefs, romfs: romfs, version: version))
        }
        return result.sorted { ($0.isSupported ? 0 : 1, $0.name) < ($1.isSupported ? 0 : 1, $1.name) }
    }

    /// Programm-ID aus main.npdm (ACI0), wie der Packer sie liest.
    nonisolated static func titleID(npdm: URL) -> String? {
        guard let data = try? Data(contentsOf: npdm), data.count >= 0x78,
              data.prefix(4) == Data("META".utf8) else { return nil }
        let offset = Int(data.le32(0x70))
        guard offset + 0x18 <= data.count, data.bytes(offset, 4) == Data("ACI0".utf8) else { return nil }
        return String(format: "%016llX", data.le64(offset + 0x10))
    }

    // MARK: - Shell & Packer

    func ensureShell(own: Bool = false) async throws -> URL {
        // Spiele ohne Profil brauchen die eigene Shell (NRO-Module, UE3-Scan …): mit der Upstream-Shell stürzen sie ab.
        // Fehlt sie in diesem NSPiOS-Build (CI konnte sie nicht bauen), lieber gar nicht bauen als ein kaputtes Spiel.
        if own, Self.ownShell == nil {
            throw GameBuilderError.pack(L("This NSPiOS build has no game shell for games without a profile (its CI build failed). The installed game stays as it is – update NSPiOS later and try again.",
                                          "Diesem NSPiOS-Build fehlt die Spiel-Shell für Spiele ohne Profil (ihr CI-Bau ist fehlgeschlagen). Das installierte Spiel bleibt, wie es ist – NSPiOS später aktualisieren und neu versuchen."))
        }
        let mine = own ? Self.ownShell : nil
        if let mine, let bundled = Self.bundledShell(mine.file) { return bundled }
        let path = mine.map { Self.root.appendingPathComponent("shell/\($0.file)") } ?? Self.shellPath
        let sha = mine?.sha ?? Self.shellSHA256
        if FileManager.default.fileExists(atPath: path.path), (try? Self.sha256(of: path)) == sha {
            return path
        }
        progress = L("Downloading game shell …", "Lade Spiel-Shell …")
        let (temp, response) = try await URLSession.shared.download(from: mine?.url ?? Self.shellURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw GameBuilderError.shellDownload("HTTP \(http.statusCode)")
        }
        guard try Self.sha256(of: temp) == sha else { throw GameBuilderError.shellChecksum }
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Shells älterer Stände werden nicht mehr gebraucht (die beiden aktuellen bleiben)
        let keep = Set([Self.shellFile, Self.ownShell?.file].compactMap { $0 })
        for old in (try? FileManager.default.contentsOfDirectory(at: path.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        where !keep.contains(old.lastPathComponent) {
            try? FileManager.default.removeItem(at: old)
        }
        try? FileManager.default.removeItem(at: path)
        try FileManager.default.moveItem(at: temp, to: path)
        return path
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func ensurePacker() async throws -> URL {
        guard let bundled = Self.bundledPacker else { throw GameBuilderError.packerMissing }
        _ = try await PythonEngine.shared.call("nspios_engine.packer", "prepare",
                                               args: ["bundle": bundled.path, "dest": Self.packerPath.path])
        return Self.packerPath
    }

    // MARK: - Profile

    private struct GitHubItem: Decodable {
        let name: String
        let type: String
        let download_url: String?
    }

    /// Lädt das nxnative-Profil (dm/games/<ID>) vom passenden ns2ios-Stand, falls es noch fehlt.
    func ensureProfile(_ titleID: String) async throws {
        let dir = Self.packerPath.appendingPathComponent("dm/games/\(titleID)", isDirectory: true)
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("game.tsv").path) { return }
        progress = L("Downloading game profile …", "Lade Spielprofil …")
        // Erst vollständig daneben laden: ein halb geladenes Profil (Verbindung weg) galt sonst für immer als vorhanden
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("nspios-profile-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await downloadFolder("dm/games/\(titleID)", to: temp)
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.moveItem(at: temp, to: dir)
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("game.tsv").path) else {
            throw GameBuilderError.pack(L("No nxnative profile for \(titleID).", "Kein nxnative-Profil für \(titleID)."))
        }
    }

    private func downloadFolder(_ path: String, to dir: URL) async throws {
        guard let api = URL(string: "https://api.github.com/repos/xinerqu/ns2ios-shell/contents/\(path)?ref=\(Self.packerCommit)") else { return }
        var request = URLRequest(url: api)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("NSPiOS", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw GameBuilderError.pack(L("Profile download failed (HTTP \(http.statusCode)).", "Profil-Download fehlgeschlagen (HTTP \(http.statusCode))."))
        }
        let items = try JSONDecoder().decode([GitHubItem].self, from: data)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for item in items {
            if item.type == "dir" {
                try await downloadFolder("\(path)/\(item.name)", to: dir.appendingPathComponent(item.name, isDirectory: true))
            } else if item.type == "file", let link = item.download_url, let url = URL(string: link) {
                let (temp, reply) = try await URLSession.shared.download(from: url)
                if let http = reply as? HTTPURLResponse, http.statusCode != 200 {
                    throw GameBuilderError.pack(L("Profile download failed (HTTP \(http.statusCode)).", "Profil-Download fehlgeschlagen (HTTP \(http.statusCode))."))
                }
                let target = dir.appendingPathComponent(item.name)
                try? fm.removeItem(at: target)
                try fm.moveItem(at: temp, to: target)
            }
        }
    }

    // MARK: - Bauen

    /// Baut die Spiel-App. `noShaders` = Aufnahme-Lauf (Spiel erzeugt seine Shader beim ersten Start).
    @discardableResult
    func build(_ program: GameProgram, noShaders: Bool, vkCapture: URL? = nil, nvnCapture: URL? = nil, extraVersions: [UInt32: GameProgram] = [:]) async throws -> URL {
        guard !running else { throw GameBuilderError.pack(L("A build is already running.", "Es läuft schon ein Build.")) }
        running = true
        currentTitle = program.titleID
        cancelRequested = false
        let cancelFile = FileManager.default.temporaryDirectory.appendingPathComponent("nspios-cancel-\(UUID().uuidString)")
        cancelURL = cancelFile
        // Bildschirm an lassen und kurz im Hintergrund weiterarbeiten dürfen (Builds dauern Minuten)
        UIApplication.shared.isIdleTimerDisabled = true
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "NSPiOS build") {
            Task { @MainActor in GameBuilder.shared.endBackgroundWork() }
        }
        // Herzschlag: beendet iOS die App mitten im Bau, sagt er beim nächsten Start, woran es lag (Speicher, Hintergrund, JIT)
        let beat = Task { @MainActor [weak self] in
            var lowest = Int.max
            while !Task.isCancelled {
                let mem = SystemCheck.memoryMB()
                lowest = min(lowest, mem.available)
                BuildHeartbeat(titleID: program.titleID, time: Date(), step: self?.progress ?? "", usedMB: mem.used,
                               availableMB: mem.available, lowestMB: lowest,
                               background: UIApplication.shared.applicationState == .background, jit: JIT.enabled).write()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        defer {
            beat.cancel()
            BuildHeartbeat.clear()
            running = false
            currentTitle = nil
            cancelURL = nil
            try? FileManager.default.removeItem(at: cancelFile)
            progress = nil
            UIApplication.shared.isIdleTimerDisabled = false
            endBackgroundWork()
        }

        // Spiele ohne Profil: die selbst gebaute Shell (Symboltabelle zu Absturzadressen im Release, eigene Fixes)
        let shell = try await ensureShell(own: program.profileTitleID == nil)
        try checkCancel()
        progress = L("Preparing packer …", "Bereite Packer vor …")
        let packer = try await ensurePacker()
        try checkCancel()
        let fm0 = FileManager.default
        let oodle = JIT.oodleScanNamesArchives(program.titleID)
        if oodle { Self.forgetBadOodleSplit(program.titleID, profile: program.profileTitleID) }
        if let profileID = program.profileTitleID {
            try await ensureProfile(profileID)
            if profileID != program.titleID {
                // Andere Titel-ID, gleicher Build: der Packer findet das Profil über die Build-ID (same_build). Ein früher
                // erzeugtes vorläufiges Profil unter der eigenen ID würde das verdecken.
                let own = packer.appendingPathComponent("dm/games/\(program.titleID)", isDirectory: true)
                if fm0.fileExists(atPath: own.appendingPathComponent("NSPIOS_PROVISIONAL").path) { try? fm0.removeItem(at: own) }
            }
        } else {
            try await prepareProvisional(program)   // Spiel ohne Profil: vorläufiges aus den Dateien
        }
        try checkCancel()

        // Spielordner: base/exefs + base/romfs (Basisspiel) oder updates/<Version>/… (mit Update entpackt: das ganze
        // Spiel im Update-Stand, so wie es der Packer für einen Dump ohne base/ erwartet) – als Verweise, nichts wird kopiert
        let fm = FileManager.default
        let gameDir = Self.gamesRoot.appendingPathComponent(program.titleID, isDirectory: true)
        let dump = gameDir.appendingPathComponent("dump", isDirectory: true)
        try fm.createDirectory(at: dump, withIntermediateDirectories: true)
        for old in ["base", "updates", "dlc"] {
            try? fm.removeItem(at: dump.appendingPathComponent(old))
        }
        let versionDir = program.version == 0
            ? dump.appendingPathComponent("base", isDirectory: true)
            : dump.appendingPathComponent("updates/\(program.version)", isDirectory: true)
        try fm.createDirectory(at: versionDir, withIntermediateDirectories: true)
        for (name, target) in [("exefs", program.exefs), ("romfs", program.romfs)] {
            try fm.createSymbolicLink(at: versionDir.appendingPathComponent(name), withDestinationURL: target)
        }
        // Weitere Versionen, aus denen das Profil seine Shader-Tabellen hat (Basisspiel / anderes Update): der Packer
        // packt die neueste und teilt die Shader aus allen auf
        for (version, other) in extraVersions where version != program.version {
            let dir = version == 0
                ? dump.appendingPathComponent("base", isDirectory: true)
                : dump.appendingPathComponent("updates/\(version)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for (name, target) in [("exefs", other.exefs), ("romfs", other.romfs)] {
                let link = dir.appendingPathComponent(name)
                try? fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: target)
            }
        }
        // Der Packer erkennt einen Dump nur mit base/exefs + base/romfs (sonst will er NSPs und prod.keys: "give prod.keys
        // with -k"). Gibt es kein Basisspiel (mit Update entpackt), steht dort der Update-Stand: gepackt wird die Version
        // aus updates/, base/ liefert nur die Titel-ID
        let baseDir = dump.appendingPathComponent("base", isDirectory: true)
        if !fm.fileExists(atPath: baseDir.appendingPathComponent("exefs/main.npdm").path) {
            try? fm.removeItem(at: baseDir)
            try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            for (name, target) in [("exefs", program.exefs), ("romfs", program.romfs)] {
                try fm.createSymbolicLink(at: baseDir.appendingPathComponent(name), withDestinationURL: target)
            }
        }
        // DLC: dlc/<DLC-ID>/<Add-on-Index>/romfs – Index = DLC-ID − Spiel-ID − 0x1000 (ab 1); der Packer macht daraus aoc/<Index>
        for id in Self.dlcIDs(program.titleID) {
            guard let dlcTID = UInt64(id, radix: 16), let gameTID = UInt64(program.titleID, radix: 16),
                  dlcTID > gameTID + 0x1000 else { continue }
            let dir = dump.appendingPathComponent("dlc/\(id)/\(dlcTID - gameTID - 0x1000)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: dir.appendingPathComponent("romfs"),
                                      withDestinationURL: Self.dlcRoot(program.titleID).appendingPathComponent("\(id)/romfs"))
        }

        let logs = gameDir.appendingPathComponent("logs", isDirectory: true)
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        let log = logs.appendingPathComponent("pack-\(Int(Date().timeIntervalSince1970)).log")

        var args: [String: Any] = [
            "packer": packer.path, "shell": shell.path, "dump": dump.path, "log": log.path,
            "no_shaders": noShaders, "cancel": cancelFile.path,
        ]
        if let vkCapture { args["vk_capture"] = vkCapture.path }
        if let nvnCapture { args["nvn_capture"] = nvnCapture.path }

        progress = L("Packing …", "Packe …")
        let watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                if let line = Self.lastLine(of: log) { self?.progress = line }
            }
        }
        defer { watcher.cancel() }

        let result: Any
        do {
            result = try await PythonEngine.shared.call("nspios_engine.packer", "pack", args: args)
        } catch {
            try checkCancel()   // abgebrochen: das sagen statt der Packer-Ausgabe
            let text = error.localizedDescription
            let jit = await MainActor.run { JIT.enabled }
            if !jit, text.contains("only its own Oodle decoder") || text.contains("gamedec") {
                // Shader Oodle-/LZ5-komprimiert: entpacken kann sie nur der Decoder im Spielcode. NSPiOS führt ihn nativ
                // aus (Native/gamedec.c), braucht dafür aber JIT (StikDebug)
                throw GameBuilderError.pack(L(
                    "\(program.name) keeps its shaders Oodle-compressed. Only the decoder inside the game's own code can unpack them, and running it needs JIT: tap the game → \"Enable JIT (StikDebug) & rebuild\".",
                    "\(program.name) speichert seine Shader Oodle-komprimiert. Entpacken kann sie nur der Decoder im Spielcode, und den auszuführen braucht JIT: Spiel antippen → „JIT aktivieren (StikDebug) & neu bauen“."))
            }
            throw error
        }
        try checkCancel()
        guard let app = (result as? [String: Any])?["app"] as? String else {
            throw GameBuilderError.pack(L("Packer returned no app.", "Packer lieferte keine App."))
        }
        // Oodle-Spiel: lief der Decoder nicht, fehlen fast alle Shader still – lieber hier scheitern als ein Spiel mit
        // schwarzem Bild installieren
        if oodle, !noShaders, let why = Self.oodleSplitProblem(program.titleID) {
            throw GameBuilderError.pack(L("The game's Oodle decoder did not work, so most shaders are missing (the game would stay black): \(why) – details in Logs → Shaders.",
                                          "Der Oodle-Decoder des Spiels hat nicht funktioniert, dadurch fehlen fast alle Shader (das Spiel bliebe schwarz): \(why) – Details unter Logs → Shader."))
        }
        return URL(fileURLWithPath: app)
    }

    nonisolated static func gamedecLog(_ titleID: String) -> String? {
        try? String(contentsOf: gamesRoot.appendingPathComponent(titleID).appendingPathComponent("gamedec.log"), encoding: .utf8)
    }

    /// Was am Decoder-Lauf des letzten Baus nicht stimmte, oder nil. Ein Split, der einmal mit funktionierendem Decoder
    /// entstand, wird vom Packer wiederverwendet (dann fragt er den Decoder nicht): das merkt sich oodle_split_ok.
    nonisolated static func oodleSplitProblem(_ titleID: String) -> String? {
        let marker = gamesRoot.appendingPathComponent(titleID).appendingPathComponent("oodle_split_ok")
        let good = FileManager.default.fileExists(atPath: marker.path)
        guard let log = gamedecLog(titleID) else { return good ? nil : L("no decoder log", "kein Decoder-Log") }
        let lines = log.split(separator: "\n").map(String.init)
        if let open = lines.first(where: { $0.contains("[RED] gamedec:") }) { return open }
        if lines.contains(where: { $0.contains("JIT off") }) { return L("JIT was off", "JIT war aus") }
        let (asked, failed) = oodleCounts(lines)
        if asked == 0 {
            return good ? nil : L("the decoder was never asked (no Oodle data read)", "der Decoder wurde nie gefragt (keine Oodle-Daten gelesen)")
        }
        if asked >= 10, failed == asked {
            try? FileManager.default.removeItem(at: marker)
            return L("all \(asked) blocks failed", "alle \(asked) Blöcke fehlgeschlagen")
        }
        FileManager.default.createFile(atPath: marker.path, contents: Data())
        return nil
    }

    /// „N requests so far, M failed“ / „N requests, M failed“: der Stand mit den meisten Anfragen im Decoder-Log
    nonisolated static func oodleCounts(_ lines: [String]) -> (Int, Int) {
        var asked = 0, failed = 0
        for line in lines {
            guard let r = line.range(of: #"(\d+) requests( so far)?, (\d+) failed"#, options: .regularExpression) else { continue }
            let nums = line[r].split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if nums.count >= 2, nums[0] >= asked { asked = nums[0]; failed = nums[1] }   // der größte Decoder-Stand
        }
        return (asked, failed)
    }

    /// Blöcke, an denen der Decoder beim letzten Split scheiterte (ihre Shader fehlen): der Split wird beim nächsten Bau neu gemacht.
    nonisolated static func oodleFailedBlocks(_ titleID: String) -> Int {
        guard let log = gamedecLog(titleID) else { return 0 }
        return oodleCounts(log.split(separator: "\n").map(String.init)).1
    }

    /// Ein Shader-Split, der ohne funktionierenden Decoder entstand, darf nicht wiederverwendet werden: Cache, Arbeitsordner
    /// und die Tabellen, die der Packer daraus ins Profil geschrieben hat (Profil neu laden).
    nonisolated static func forgetBadOodleSplit(_ titleID: String, profile: String?) {
        guard oodleSplitProblem(titleID) != nil || oodleFailedBlocks(titleID) > 0 else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: root.appendingPathComponent("cache/split/\(titleID)", isDirectory: true))
        let game = gamesRoot.appendingPathComponent(titleID)
        for dir in (try? fm.contentsOfDirectory(at: game, includingPropertiesForKeys: nil)) ?? [] {
            for work in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] where work.lastPathComponent.hasSuffix("_pack") {
                try? fm.removeItem(at: work.appendingPathComponent("shader", isDirectory: true))
            }
        }
        for id in Set([titleID, profile ?? titleID]) {
            try? fm.removeItem(at: packerPath.appendingPathComponent("dm/games/\(id)", isDirectory: true))
        }
    }

    nonisolated static func lastLine(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 2048 ? size - 2048 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix(160)) }
    }

    // MARK: - CI-Probe

    /// `-nspios-packtest`: Shell laden, Packer vorbereiten und mit einem Fake-Spiel bis nach dem Entpacken laufen lassen.
    static func smokeTest() async -> String {
        do {
            let shell = try await shared.ensureShell()
            let packer = try await shared.ensurePacker()
            let result = try await PythonEngine.shared.call("nspios_engine.packer", "smoke",
                                                            args: ["packer": packer.path, "shell": shell.path])
            let dict = result as? [String: Any] ?? [:]
            let rc = dict["rc"] as? Int ?? -1
            let log = dict["log"] as? String ?? ""
            return (rc == 0 ? "NSPIOS_PACKTEST_OK" : "NSPIOS_PACKTEST_FAIL rc=\(rc)") + "\n" + log
        } catch {
            return "NSPIOS_PACKTEST_FAIL \(error.localizedDescription)"
        }
    }
}

/// Letzter Stand eines laufenden Baus (jede Sekunde geschrieben, nach dem Bau gelöscht).
struct BuildHeartbeat: Codable {
    var titleID: String
    var time: Date
    var step: String
    var usedMB: Int
    var availableMB: Int
    var lowestMB: Int
    var background: Bool
    var jit: Bool

    nonisolated static var url: URL { GameBuilder.gamesRoot.appendingPathComponent("heartbeat.json") }

    func write() {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.url, options: .atomic) }
    }

    nonisolated static func read() -> BuildHeartbeat? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(BuildHeartbeat.self, from: data)
    }

    nonisolated static func clear() { try? FileManager.default.removeItem(at: url) }

    /// Warum der Bau wohl endete – aus dem letzten Herzschlag.
    var reason: String {
        let at = step.isEmpty ? "" : L(" Last step: \(step)", " Letzter Schritt: \(step)")
        if availableMB < 250 {
            return L("iOS closed NSPiOS because memory ran out (\(usedMB) MB in use, \(availableMB) MB left).",
                     "iOS hat NSPiOS wegen Speichermangel beendet (\(usedMB) MB belegt, nur noch \(availableMB) MB frei).") + at
        }
        if background {
            return L("NSPiOS was in the background – iOS stops apps there after a short time. Keep NSPiOS open while it builds.",
                     "NSPiOS war im Hintergrund – dort beendet iOS Apps nach kurzer Zeit. Während des Baus NSPiOS offen lassen.") + at
        }
        if jit {
            return L("NSPiOS ended while StikDebug was attached. If that connection drops (StikDebug closed, LocalDevVPN off), iOS ends the app with it.",
                     "NSPiOS wurde beendet, während StikDebug verbunden war. Reißt die Verbindung ab (StikDebug beendet, LocalDevVPN aus), beendet iOS die App mit.") + at
        }
        return L("NSPiOS ended in the middle of the build (\(usedMB) MB in use, at least \(lowestMB) MB were free).",
                 "NSPiOS wurde mitten im Bau beendet (\(usedMB) MB belegt, mindestens \(lowestMB) MB waren frei).") + at
    }
}
