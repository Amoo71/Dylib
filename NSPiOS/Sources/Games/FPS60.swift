import Foundation

/// "60 fps for this game": finds the best known way for exactly this version of a game and sets it up, for this game only.
///
/// Sources, loaded when the settings of a game are opened (nothing of them is in the app):
/// - FPSLocker-Warehouse (masagrator): a config per title and build ID, plus the list of games locked to 30 fps with what
///   goes wrong above that. py/nspios_engine/fps60.py turns a config into cheat code and, where main itself has to change,
///   into a code patch (built in with the next build).
/// - switch-cheats-db: 60 fps codes (Community.swift).
/// - the game itself: the packer writes the engine's own frame limiter into main.fixups.tsv if it knows it.
///
/// The choice is stored in the game's settings under `key` ("<mode>|<build ID>"); writeEnvironment turns it into the
/// shell's variables: "engine" sets the target only, "display" also shows a picture on every refresh of the display.
enum FPS60 {
    static let key = "NSPIOS_FPS60"
    static let modName = "60 fps"
    private static let warehouse = "https://raw.githubusercontent.com/masagrator/FPSLocker-Warehouse/v4/"

    enum Way: Equatable {
        case builtIn          // the game profile already runs at 60
        case config(String)   // config for this build
        case code             // 60 fps code for this build
        case free             // locked to 30, but known to run correctly at 60 without changes
        case engine           // the engine's own frame limiter is known
        case attempt          // nothing known: just show 60 pictures
    }

    struct Plan {
        var way: Way
        var buildID: String?
        var cheat: Community.Cheat?
        /// Community list: speed, physics or logic of this game depend on the frame rate, and nothing here corrects that
        var speedRisk = false
        /// The lists could not be loaded (no internet)
        var offline = false

        var needsBuild: Bool {
            if case .config(let text) = way { return text.contains("\nMASTER_WRITE:") || text.hasPrefix("MASTER_WRITE:") }
            return false
        }
    }

    // MARK: - Looking for a way

    static func plan(for game: GameEntry, app: URL?) async -> Plan {
        let bid = Community.buildID(of: game)
        let packed = app.map { packedState($0) } ?? (target: nil, engine: false)
        guard let bid else { return Plan(way: packed.target == "60" ? .builtIn : packed.engine ? .engine : .attempt) }
        async let direct = text(warehouse + "SaltySD/plugins/FPSLocker/patches/\(game.titleID.uppercased())/\(bid).yaml")
        async let list = warehouseList()
        async let cheats = Community.ownCheats(titleID: game.titleID, buildID: bid)
        let known = (await list).map { lookup($0, titleID: game.titleID.uppercased(), buildID: bid) }
        var config = await direct
        if config == nil, let path = known?.path { config = await text(warehouse + path) }   // the same build under another region's ID
        let cheat = Community.fps60(in: await cheats)

        var plan = Plan(way: .attempt, buildID: bid, cheat: cheat, speedRisk: known?.speed ?? false, offline: known == nil && config == nil)
        if packed.target == "60" { plan.way = .builtIn }
        else if let config { plan.way = .config(config) }
        else if cheat != nil { plan.way = .code }
        else if packed.engine { plan.way = .engine }
        else if known?.free == true { plan.way = .free }
        return plan
    }

    /// What the packed game says: the frame rate of its profile (dm/env.txt) and whether the shell can write the engine's
    /// own limiter (dm/main.fixups.tsv; the same rows that dm_fps_lock_engine in the shell counts).
    private static func packedState(_ app: URL) -> (target: String?, engine: Bool) {
        let dm = app.appendingPathComponent("dm", isDirectory: true)
        let env = (try? String(contentsOf: dm.appendingPathComponent("env.txt"), encoding: .utf8)) ?? ""
        let target = env.split(whereSeparator: \.isNewline).last { $0.hasPrefix("DM_FPS_TARGET=") }
            .map { $0.dropFirst("DM_FPS_TARGET=".count).trimmingCharacters(in: .whitespaces) }
        let limiters: Set<String> = ["FPS_STATE_OFF", "FPS_TARGET_PTR", "FPS_INTERVAL_U8", "FPS_STARTUP_INTERVAL", "FROMSOFT_FLIPPER_TABLE",
                                     "MONOLITH_INTERVAL", "UE_FIXED_RATE_PTR", "UNITY_TARGET_FPS", "UNITY_NVN_COUNT", "UNITY_QS_PTR",
                                     "UE_CVAR:t.MaxFPS", "UE_CVAR:rhi.SyncInterval", "UE_CVAR:nvn.SyncInterval"]
        let fixups = (try? String(contentsOf: dm.appendingPathComponent("main.fixups.tsv"), encoding: .utf8)) ?? ""
        var engine = false
        for line in fixups.split(whereSeparator: \.isNewline) where line.hasPrefix("# ") {
            let f = line.dropFirst(2).split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard f.count >= 2 else { continue }
            let value = f[1].hasPrefix("0x") ? String(f[1].dropFirst(2)) : String(f[1])
            if f[0] == "NATIVE_FPS_BLOCKED", value != "0" { return (target, false) }
            if limiters.contains(String(f[0])), UInt64(value, radix: 16) ?? 0 != 0 { engine = true }
        }
        return (target, engine)
    }

    /// The list's row(s) for this build, otherwise for this title: `free` = needs no patch, `speed` = open problems with game
    /// speed, physics or logic (problems that a config solves are crossed out there).
    static func lookup(_ list: String, titleID: String, buildID: String) -> (path: String?, free: Bool, speed: Bool) {
        let rows = list.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("|") }
        let own = rows.first { $0.contains("`\(buildID)`") }
        guard let row = own ?? rows.last(where: { $0.contains("`\(titleID)`") }) else { return (nil, false, false) }
        var path: String?, free = false
        if let start = row.range(of: "`\(buildID)` (") {
            let status = row[start.upperBound...]
            if status.hasPrefix("[✅]("), let end = status.firstIndex(of: ")") {
                let found = String(status[status.index(status.startIndex, offsetBy: 4)..<end])
                if found.hasPrefix("SaltySD/"), found.hasSuffix(".yaml"), !found.contains("..") { path = found }
            }
            free = status.hasPrefix("◯")
        } else {
            free = row.contains("(◯") && !row.contains("(❌") && !row.contains("([✅]")   // other versions of the game need nothing: this one hardly will
        }
        let issues = row.split(separator: "|", omittingEmptySubsequences: false).dropLast().last.map(String.init) ?? ""
        let open = issues.replacingOccurrences(of: #"~~.*?~~"#, with: "", options: .regularExpression)
        // [⏱️] speed, [🏃] physics, [🔢] logic; the variation selector is optional
        let speed = !free && ["⏱", "🏃", "🔢"].contains { mark in open.unicodeScalars.contains { $0 == mark.unicodeScalars.first } }
        return (path, free, speed)
    }

    // MARK: - Loading

    private static func text(_ address: String) async -> String? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("NSPiOS", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, data.count < 4_000_000 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The list of games (about 260 KB), kept for a day; without internet the last one.
    private static func warehouseList() async -> String? {
        let fm = FileManager.default
        let file = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("fps-list.md")
        let saved = try? String(contentsOf: file, encoding: .utf8)
        if let saved, let date = (try? fm.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(date) < 86_400 { return saved }
        guard let fresh = await text(warehouse + "README.md"), fresh.contains("TITLE ID") else { return saved }
        try? fresh.write(to: file, atomically: true, encoding: .utf8)
        return fresh
    }

    // MARK: - Setting it up

    private static func modFile(_ tid: String, _ kind: String, _ name: String) -> URL {
        ModStore.root(tid).appendingPathComponent(modName, isDirectory: true).appendingPathComponent(kind, isDirectory: true).appendingPathComponent(name)
    }

    static func isOn(_ game: GameEntry) -> Bool { game.settings[key] != nil }

    /// Is it set up for the version of the game that is there now?
    static func isCurrent(_ game: GameEntry) -> Bool {
        guard let f = game.settings[key]?.split(separator: "|", omittingEmptySubsequences: false), f.count == 2 else { return false }
        return f[0] == "engine" || f[1].isEmpty || Community.buildID(of: game).map { $0 == f[1] } ?? true
    }

    /// The shell's variables for it; a frame rate the user chose comes first.
    static func apply(to values: inout [String: String], game: GameEntry) {
        values[key] = nil
        guard isOn(game), isCurrent(game), values["DM_FPS_TARGET"] == nil else { return }
        values["DM_FPS_TARGET"] = "60"
        if game.settings[key]?.hasPrefix("display") == true, values["DM_PRESENT_INTERVAL"] == nil { values["DM_PRESENT_INTERVAL"] = "display" }
    }

    struct Outcome {
        /// Value for `key` (nil = off)
        var setting: String?
        /// The code patch changed: the game has to be built once
        var needsBuild = false
        /// Parts of the config could not be used
        var partial = false
    }

    private struct Converted { var codes = "", patch = "", complete = true }

    private static func python(_ function: String, _ args: [String: Any]) async throws -> Converted {
        let d = try await PythonEngine.shared.call("nspios_engine.fps60", function, args: args) as? [String: Any] ?? [:]
        if let notes = d["notes"] as? [String], !notes.isEmpty { NSLog("NSPiOS 60 fps: \(notes.joined(separator: "; "))") }
        return Converted(codes: d["codes"] as? String ?? "", patch: d["patch"] as? String ?? "", complete: d["complete"] as? Bool ?? false)
    }

    static func set(_ on: Bool, plan: Plan, game: GameEntry) async throws -> Outcome {
        let tid = game.titleID, fm = FileManager.default
        let patches = { (bid: String) in try? String(contentsOf: modFile(tid, "exefs", "\(bid).pchtxt"), encoding: .utf8) }
        let before = plan.buildID.flatMap(patches) ?? ""
        var result = Converted(), outcome = Outcome()

        if on, let bid = plan.buildID, let main = Community.mainFile(of: game) {
            let args: [String: Any] = ["main": main.path, "build_id": bid]
            if case .config(let text) = plan.way {
                result = try await python("convert", args.merging(["config": text]) { $1 })
            }
            if let cheat = plan.cheat, plan.way == .code || !result.complete {
                let split = try await python("split_cheat", args.merging(["code": cheat.code]) { $1 })
                if plan.way == .code || split.complete { result = split }
            }
            outcome.partial = !result.complete
        }

        if let bid = plan.buildID {   // only one 60 fps code at a time: the one chosen under "Cheats" is replaced by this one
            let own = Community.parse((try? String(contentsOf: Community.cheatFile(titleID: tid, buildID: bid), encoding: .utf8)) ?? "")
            if own.contains(where: \.isFrameRate) { try Community.saveCheats(own.filter { !$0.isFrameRate }, titleID: tid, buildID: bid) }
        }
        ModStore.delete(tid, modName)
        if let bid = plan.buildID {
            for (kind, name, text) in [("cheats", "\(bid).txt", result.codes.isEmpty ? "" : "[60 fps]\n" + result.codes + "\n"),
                                       ("exefs", "\(bid).pchtxt", result.patch)] where !text.isEmpty {
                let file = modFile(tid, kind, name)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try text.write(to: file, atomically: true, encoding: .utf8)
                ModStore.setEnabled(tid, modName, true)
            }
        }
        outcome.needsBuild = before != result.patch
        if on { outcome.setting = (plan.way == .engine ? "engine|" : "display|") + (plan.buildID ?? "") }
        return outcome
    }
}
