import Foundation
import MachO
import UIKit

/// JIT über StikDebug: nötig für Spiele mit Oodle-komprimierten Shadern (z. B. Stray). Den Decoder aus dem Spielcode
/// führt Native/gamedec.c dann nativ aus. Unter iOS 26 (TXM) gibt das Skript universal.js den ausführbaren Speicher her
/// (brk #0xf00d) – deshalb wird das Skript nur angenommen, wenn NSPiOS JIT in diesem Prozess selbst angefordert hat.
@MainActor
enum JIT {
    private typealias IntFn = @convention(c) () -> Int32
    private typealias SetFn = @convention(c) (Int32) -> Void

    private static let lib: UnsafeMutableRawPointer? = {
        guard let path = PythonEngine.nativeLibraryPath else { return nil }
        return dlopen(path, RTLD_NOW)
    }()

    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let lib else { return nil }
        return dlsym(lib, name).map { unsafeBitCast($0, to: T.self) }
    }

    /// JIT nutzbar: vorbereiteter Speicher von StikDebug liegt bereit, oder ein Debugger hängt am Prozess.
    static var enabled: Bool { (sym("nspios_jit_ready", IntFn.self)?() ?? 0) != 0 }

    /// Hängt ein Debugger am Prozess (CS_DEBUGGED)?
    static var debugged: Bool { (sym("nspios_jit_debugged", IntFn.self)?() ?? 0) != 0 }

    private typealias PoolFn = @convention(c) (Int, Int32, UnsafeMutablePointer<CChar>?, Int) -> Int32

    /// Ausführbarer Speicher für den Oodle-Decoder (main des Spiels + Stubs), gleich nach dem Anhängen geholt.
    static let poolBytes = 384 << 20

    /// Gleich nach der Rückkehr von StikDebug: Speicher holen und den Debugger loslassen (StikJIT-Reihenfolge). Danach
    /// hängt NSPiOS nicht mehr an StikDebug – Minuten später im Bau angefragt, beendete das die App.
    static func preparePool() -> String? {
        guard let fn = sym("nspios_jit_prepare_pool", PoolFn.self) else { return "nspios_jit_prepare_pool missing" }
        var err = [CChar](repeating: 0, count: 512)
        let rc = err.withUnsafeMutableBufferPointer { fn(poolBytes, 1, $0.baseAddress, $0.count) }
        return rc == 0 ? nil : String(cString: err)
    }

    /// Spiel, das nach dem Einschalten von JIT neu gebaut wird.
    private(set) static var pendingTitle: String?
    private static var requested = false

    /// Bundle-ID der Host-App (LiveContainer), an die sich StikDebug hängt – nicht die von NSPiOS in LiveContainer.
    static var hostBundleID: String? {
        if let name = _dyld_get_image_name(0) {
            let exe = URL(fileURLWithPath: String(cString: name))
            let plist = exe.deletingLastPathComponent().appendingPathComponent("Info.plist")
            if let info = NSDictionary(contentsOf: plist), let id = info["CFBundleIdentifier"] as? String { return id }
        }
        return Bundle.main.bundleIdentifier
    }

    static var requestURL: URL? {
        var c = URLComponents()
        c.scheme = "stikdebug"
        c.host = "enable-jit"
        c.queryItems = [URLQueryItem(name: "bundle-id", value: hostBundleID ?? ""),
                        URLQueryItem(name: "pid", value: String(getpid())),
                        URLQueryItem(name: "script-name", value: "universal.js")]
        return c.url
    }

    /// JIT bei StikDebug anfordern; nach der Rückkehr wird `titleID` neu gebaut.
    static func request(rebuild titleID: String?) {
        pendingTitle = titleID
        requested = true
        sym("nspios_jit_set_script", SetFn.self)?(1)
        guard let url = requestURL else { return }
        UIApplication.shared.open(url) { ok in
            if !ok {
                Task { @MainActor in
                    pendingTitle = nil
                    GameLibrary.shared.errorMessage = L("StikDebug is not installed (or does not accept the stikdebug:// link).",
                                                  "StikDebug ist nicht installiert (oder nimmt den stikdebug://-Link nicht an).")
                }
            }
        }
    }

    /// App wieder aktiv: sobald JIT läuft, das wartende Spiel neu bauen.
    static func resume() {
        guard requested, let tid = pendingTitle else { return }
        Task { @MainActor in
            for _ in 0..<20 where !debugged && !enabled { try? await Task.sleep(for: .milliseconds(500)) }
            guard debugged || enabled, pendingTitle == tid else { return }
            pendingTitle = nil
            if debugged, let why = preparePool() {
                GameLibrary.shared.errorMessage = L("StikDebug attached, but gave no executable memory: \(why)",
                                                    "StikDebug ist verbunden, hat aber keinen ausführbaren Speicher gegeben: \(why)")
                return
            }
            let library = GameLibrary.shared
            if let game = library.games.first(where: { $0.titleID == tid }) {
                await library.rebuild(game, recapture: false)
            }
        }
    }

    /// Braucht dieses Spiel JIT? Nur Spiele mit Oodle-komprimierten Shadern: vom Packer gemerkt, aus seiner letzten
    /// Fehlermeldung oder aus seinem Oodle-Scan (cache/oodle/<Titel-ID>/*.json mit genannten Archiven).
    nonisolated static func gameNeedsJIT(_ entry: GameEntry) -> Bool {
        // entry.needsJIT zählt nicht mehr allein: ältere Builds setzten es bei jeder Packer-Meldung mit „Oodle“ darin (die
        // Info-Zeile „Oodle scan reused … 0 archive(s) named“) – Outlast 2 verlangte dann plötzlich JIT
        if needsJIT(entry.lastError) { return true }
        return oodleScanNamesArchives(entry.titleID)
    }

    /// Der Oodle-Scan des Packers (cache/oodle/<Titel-ID>/*.json) nennt Archive, die nur der Decoder des Spiels entpackt.
    nonisolated static func oodleScanNamesArchives(_ titleID: String) -> Bool {
        let dir = GameBuilder.root.appendingPathComponent("cache/oodle/\(titleID)", isDirectory: true)
        for file in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let archives = json["archives"] as? [String: Any], !archives.isEmpty { return true }
        }
        return false
    }

    /// Fehlertext des Packers: braucht das Spiel den Oodle-Decoder (also JIT)?
    nonisolated static func needsJIT(_ error: String?) -> Bool {
        guard let error else { return false }
        // Nur die Abbruchzeile ([x] …) zählt, und nur wenn sie den Decoder des Spiels verlangt. Das Packer-Log davor nennt
        // „Oodle“ auch bei Spielen, die ihn gar nicht brauchen („Oodle scan reused from the cache: 0 archive(s) named“).
        let lines = error.split(separator: "\n").map(String.init)
        let fatal = lines.filter { $0.contains("[x]") }
        return (fatal.isEmpty ? lines : fatal).contains { line in
            if line.contains("Oodle scan") || line.contains("0 archive(s)") || line.contains("DM_OODLE_UE3") { return false }
            return line.contains("gamedec") || line.contains("Oodle")
        }
    }
}
