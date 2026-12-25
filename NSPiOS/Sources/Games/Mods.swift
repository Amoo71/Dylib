import Foundation

/// A mod of a game: romfs/ (replace/add files), exefs/ (code patches: .pchtxt, .ips, e.g. 60 fps mods),
/// cheats/ (Atmosphère cheats, <BuildID>.txt).
struct GameMod: Identifiable, Hashable {
    let name: String
    var enabled: Bool
    let romfsFiles: Int
    let patches: Int
    let cheats: Int
    var id: String { name }

    var summary: String {
        var parts: [String] = []
        if romfsFiles > 0 { parts.append(L("\(romfsFiles) files", "\(romfsFiles) Dateien")) }
        if patches > 0 { parts.append(L("\(patches) code patches", "\(patches) Code-Patches")) }
        if cheats > 0 { parts.append(L("\(cheats) cheat files", "\(cheats) Cheat-Dateien")) }
        return parts.isEmpty ? L("empty", "leer") : parts.joined(separator: " · ")
    }
}

enum ModStoreError: LocalizedError {
    case nothingFound
    var errorDescription: String? {
        L("No mod found: expected a romfs/ or exefs/ folder, .pchtxt/.ips patches or cheat .txt files.",
          "Kein Mod gefunden: erwartet wird ein romfs/- oder exefs/-Ordner, .pchtxt/.ips-Patches oder Cheat-.txt-Dateien.")
    }
}

/// Mods per game: <Games>/<ID>/mods/<name>/{romfs,exefs,cheats}, active/inactive in mods.json.
/// nxnative: romfs and code patches go in when building (code is signed on the iPhone, so patches come before that),
/// cheats go to Documents/ns2ios/cheats at the start.
enum ModStore {
    static func root(_ tid: String) -> URL {
        GameBuilder.gamesRoot.appendingPathComponent(tid, isDirectory: true).appendingPathComponent("mods", isDirectory: true)
    }

    private static func stateURL(_ tid: String) -> URL { root(tid).appendingPathComponent("mods.json") }

    private static func states(_ tid: String) -> [String: Bool] {
        guard let data = try? Data(contentsOf: stateURL(tid)),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Bool] else { return [:] }
        return dict
    }

    private static func saveStates(_ tid: String, _ dict: [String: Bool]) {
        try? FileManager.default.createDirectory(at: root(tid), withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: stateURL(tid), options: .atomic)
        }
    }

    private static func files(in dir: URL, where filter: (URL) -> Bool = { _ in true }) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        var result: [URL] = []
        for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true && filter(url) {
            result.append(url)
        }
        return result
    }

    private static func isPatch(_ url: URL) -> Bool { ["pchtxt", "ips"].contains(url.pathExtension.lowercased()) }

    static func list(_ tid: String) -> [GameMod] {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: root(tid), includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        let state = states(tid)
        return dirs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .map { dir in
                GameMod(name: dir.lastPathComponent,
                        enabled: state[dir.lastPathComponent] ?? true,
                        romfsFiles: files(in: dir.appendingPathComponent("romfs")).count,
                        patches: files(in: dir.appendingPathComponent("exefs"), where: isPatch).count,
                        cheats: files(in: dir.appendingPathComponent("cheats")) { $0.pathExtension.lowercased() == "txt" }.count)
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func setEnabled(_ tid: String, _ name: String, _ enabled: Bool) {
        var state = states(tid)
        state[name] = enabled
        saveStates(tid, state)
    }

    static func delete(_ tid: String, _ name: String) {
        try? FileManager.default.removeItem(at: root(tid).appendingPathComponent(name, isDirectory: true))
        var state = states(tid)
        state[name] = nil
        saveStates(tid, state)
    }

    // MARK: - Import

    /// Imports a ZIP, a folder or a single patch/cheat file. An archive with several mods results in several entries.
    @discardableResult
    static func importMod(_ tid: String, from source: URL) throws -> [String] {
        let fm = FileManager.default
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let work = fm.temporaryDirectory.appendingPathComponent("mod-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try fm.createDirectory(at: work, withIntermediateDirectories: true)

        var input = work.appendingPathComponent("in", isDirectory: true)
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let baseName = source.deletingPathExtension().lastPathComponent
        if isDirectory {
            try fm.copyItem(at: source, to: input)
        } else if source.pathExtension.lowercased() == "zip" {
            try Unzip.extract(source, to: input)
        } else if Archive.canOpen(source) {
            try Archive.extract(source, to: input)       // RAR, 7z, tar …
        } else {
            try fm.createDirectory(at: input, withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: input.appendingPathComponent(source.lastPathComponent))
        }
        // A single folder in the archive: that is the mod
        let top = (try? fm.contentsOfDirectory(at: input, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        if top.count == 1, (try? top[0].resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true,
           !["romfs", "exefs", "cheats", "atmosphere", "contents"].contains(top[0].lastPathComponent.lowercased()) {
            input = top[0]
        }

        // Mod roots: folders containing romfs/exefs/cheats (Atmosphère, Ryujinx, Yuzu, however deep)
        var roots: [URL] = []
        if let walker = fm.enumerator(at: input, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in walker where (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if ["romfs", "exefs", "cheats"].contains(url.lastPathComponent.lowercased()) {
                    let parent = url.deletingLastPathComponent()
                    if !roots.contains(parent) { roots.append(parent) }
                    walker.skipDescendants()
                }
            }
        }
        var created: [String] = []
        for modRoot in roots {
            let name = uniqueName(tid, modRoot == input ? baseName : modRoot.lastPathComponent)
            let target = root(tid).appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for kind in ["romfs", "exefs", "cheats"] {
                let children = (try? fm.contentsOfDirectory(at: modRoot, includingPropertiesForKeys: nil)) ?? []
                if let dir = children.first(where: { $0.lastPathComponent.lowercased() == kind }) {
                    try fm.copyItem(at: dir, to: target.appendingPathComponent(kind, isDirectory: true))
                }
            }
            created.append(name)
        }
        // Loose patch and cheat files (e.g. a .pchtxt alone, or in the archive without an exefs/ folder)
        let loosePatches = files(in: input) { isPatch($0) && !$0.path.lowercased().contains("/exefs/") }
        let looseCheats = roots.isEmpty
            ? files(in: input) { $0.pathExtension.lowercased() == "txt" && $0.deletingPathExtension().lastPathComponent.count == 16 }
            : []
        if !loosePatches.isEmpty || !looseCheats.isEmpty {
            let name = uniqueName(tid, baseName)
            let target = root(tid).appendingPathComponent(name, isDirectory: true)
            for (urls, kind) in [(loosePatches, "exefs"), (looseCheats, "cheats")] where !urls.isEmpty {
                let dir = target.appendingPathComponent(kind, isDirectory: true)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                for url in urls { try? fm.copyItem(at: url, to: dir.appendingPathComponent(url.lastPathComponent)) }
            }
            created.append(name)
        }
        guard !created.isEmpty else { throw ModStoreError.nothingFound }
        var state = states(tid)
        for name in created { state[name] = true }
        saveStates(tid, state)
        return created
    }

    private static func uniqueName(_ tid: String, _ wanted: String) -> String {
        let clean = wanted.replacingOccurrences(of: "/", with: "_").trimmingCharacters(in: .whitespaces)
        var name = clean.isEmpty ? "Mod" : clean
        var n = 2
        while FileManager.default.fileExists(atPath: root(tid).appendingPathComponent(name).path) {
            name = "\(clean) \(n)"; n += 1
        }
        return name
    }

    // MARK: - Applying

    static func enabled(_ tid: String) -> [URL] {
        list(tid).filter(\.enabled).map { root(tid).appendingPathComponent($0.name, isDirectory: true) }
    }

    /// romfs folders of active mods, for DM_ROMFS_OVERLAY: nxnative looks there first at the start (the first mod wins),
    /// then in the game's RomFS, so romfs mods need no rebuild.
    static func romfsOverlays(_ tid: String) -> [URL] {
        enabled(tid).map { $0.appendingPathComponent("romfs", isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Does the mod have code patches (those still have to be built into the game)?
    static func hasCodePatches(_ tid: String, _ name: String) -> Bool {
        !files(in: root(tid).appendingPathComponent(name, isDirectory: true).appendingPathComponent("exefs"), where: isPatch).isEmpty
    }

    /// Hard-link copy of a folder (mods do not take up storage twice).
    static func linkTree(_ source: URL, to target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let base = source.standardizedFileURL.path
        for file in files(in: source) {
            let relative = String(file.standardizedFileURL.path.dropFirst(base.count))
            let dest = URL(fileURLWithPath: target.path + relative)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            do { try fm.linkItem(at: file, to: dest) } catch { try fm.copyItem(at: file, to: dest) }
        }
    }

    /// nxnative: cheats of active mods go to Documents/ns2ios/cheats (the shell reads <BuildID>.txt at the start).
    static func syncCheats(_ entry: GameEntry, documents: URL?) {
        guard let documents else { return }
        let fm = FileManager.default
        let dir = documents.appendingPathComponent("ns2ios/cheats", isDirectory: true)
        let manifest = dir.appendingPathComponent(".nspios-cheats")
        let previous = (try? String(contentsOf: manifest, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
        for name in previous { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
        var written: [String] = []
        for mod in enabled(entry.titleID) {
            for file in files(in: mod.appendingPathComponent("cheats")) where file.pathExtension.lowercased() == "txt" {
                let name = file.lastPathComponent.uppercased().replacingOccurrences(of: ".TXT", with: ".txt")
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let target = dir.appendingPathComponent(name)
                if written.contains(name) {   // several mods with cheats for the same version: one file for the shell
                    guard let first = try? String(contentsOf: target, encoding: .utf8), let more = try? String(contentsOf: file, encoding: .utf8),
                          (try? (first + "\n\n" + more).write(to: target, atomically: true, encoding: .utf8)) != nil else { continue }
                } else {
                    try? fm.removeItem(at: target)
                    guard (try? fm.copyItem(at: file, to: target)) != nil else { continue }
                    written.append(name)
                }
                // The shell only turns cheats on if their name is in <BuildID>.enabled. Cheats selected in NSPiOS
                // are all wanted; imported files (often dozens of cheats) are left to the shell's menu.
                if [Community.cheatModName, FPS60.modName].contains(mod.lastPathComponent) {
                    let on = Community.parse((try? String(contentsOf: file, encoding: .utf8)) ?? "").map(\.title)
                    let state = name.replacingOccurrences(of: ".txt", with: ".enabled"), stateFile = dir.appendingPathComponent(state)
                    let before = written.contains(state) ? (try? String(contentsOf: stateFile, encoding: .utf8)) ?? "" : ""
                    if (try? (before + on.joined(separator: "\n") + "\n").write(to: stateFile, atomically: true, encoding: .utf8)) != nil,
                       !written.contains(state) { written.append(state) }
                }
            }
        }
        if !written.isEmpty || !previous.isEmpty {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? written.joined(separator: "\n").write(to: manifest, atomically: true, encoding: .utf8)
        }
    }

    /// nxnative: program with active code patches (folder under <Games>/<ID>/modded, hard links). romfs mods are no longer
    /// built in: the game loads them at the start through DM_ROMFS_OVERLAY (env.txt), on/off without a rebuild.
    /// Without code patches the program stays unchanged.
    static func applyForBuild(_ program: GameProgram) async throws -> (program: GameProgram, report: String?) {
        let mods = enabled(program.titleID)
        let layers: [URL] = []
        let patches = mods.flatMap { files(in: $0.appendingPathComponent("exefs"), where: isPatch) }
        let out = GameBuilder.gamesRoot.appendingPathComponent(program.titleID, isDirectory: true).appendingPathComponent("modded", isDirectory: true)
        try? FileManager.default.removeItem(at: out)
        guard !layers.isEmpty || !patches.isEmpty else { return (program, nil) }

        let result = try await PythonEngine.shared.call("nspios_engine.mods", "prepare", args: [
            "exefs": program.exefs.path,
            "exefs_out": out.appendingPathComponent("exefs").path,
            "patches": patches.map(\.path),
            "romfs": program.romfs.path,
            "romfs_out": out.appendingPathComponent("romfs").path,
            "layers": layers.map(\.path),
        ])
        let dict = result as? [String: Any] ?? [:]
        var modded = program
        if let exefs = dict["exefs"] as? String { modded = GameProgram(titleID: modded.titleID, exefs: URL(fileURLWithPath: exefs), romfs: modded.romfs, version: modded.version) }
        if let romfs = dict["romfs"] as? String { modded = GameProgram(titleID: modded.titleID, exefs: modded.exefs, romfs: URL(fileURLWithPath: romfs), version: modded.version) }
        return (modded, dict["report"] as? String)
    }
}
