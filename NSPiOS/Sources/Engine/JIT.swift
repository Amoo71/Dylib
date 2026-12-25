import Foundation
import MachO
import UIKit

/// JIT through StikDebug: needed for games with Oodle-compressed shaders (e.g. Stray). Native/gamedec.c then runs the
/// decoder from the game's code natively. On iOS 26 (TXM) the script universal.js hands out the executable memory
/// (brk #0xf00d), so the script is only accepted if NSPiOS itself requested JIT in this process.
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

    /// JIT usable: memory prepared by StikDebug is ready, or a debugger is attached to the process.
    static var enabled: Bool { (sym("nspios_jit_ready", IntFn.self)?() ?? 0) != 0 }

    /// Is a debugger attached to the process (CS_DEBUGGED)?
    static var debugged: Bool { (sym("nspios_jit_debugged", IntFn.self)?() ?? 0) != 0 }

    private typealias PoolFn = @convention(c) (Int, Int32, UnsafeMutablePointer<CChar>?, Int) -> Int32

    /// Executable memory for the Oodle decoder (the game's main + stubs), fetched right after attaching.
    static let poolBytes = 384 << 20

    /// Right after returning from StikDebug: fetch the memory and let go of the debugger (StikJIT order). From then on
    /// NSPiOS no longer depends on StikDebug; asking minutes later during the build ended the app.
    static func preparePool() -> String? {
        guard let fn = sym("nspios_jit_prepare_pool", PoolFn.self) else { return "nspios_jit_prepare_pool missing" }
        var err = [CChar](repeating: 0, count: 512)
        let rc = err.withUnsafeMutableBufferPointer { fn(poolBytes, 1, $0.baseAddress, $0.count) }
        return rc == 0 ? nil : String(cString: err)
    }

    /// Game that is rebuilt after turning JIT on.
    private(set) static var pendingTitle: String?
    private static var requested = false

    /// Bundle ID of the host app (LiveContainer) StikDebug attaches to, not that of NSPiOS inside LiveContainer.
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

    /// Request JIT from StikDebug; `titleID` is rebuilt after returning.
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

    /// App active again: rebuild the waiting game as soon as JIT works.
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

    /// Does this game need JIT? Only games with Oodle-compressed shaders: remembered by the packer, from its last
    /// error message or from its Oodle scan (cache/oodle/<title ID>/*.json with archives named).
    nonisolated static func gameNeedsJIT(_ entry: GameEntry) -> Bool {
        // entry.needsJIT alone no longer counts: older builds set it for every packer message containing "Oodle" (the
        // info line "Oodle scan reused … 0 archive(s) named"), and Outlast 2 then suddenly asked for JIT
        if needsJIT(entry.lastError) { return true }
        return oodleScanNamesArchives(entry.titleID)
    }

    /// The packer's Oodle scan (cache/oodle/<title ID>/*.json) names archives only the game's decoder unpacks.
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

    /// Error text of the packer: does the game need the Oodle decoder (that is, JIT)?
    nonisolated static func needsJIT(_ error: String?) -> Bool {
        guard let error else { return false }
        // Only the abort line ([x] …) counts, and only if it asks for the game's decoder. The packer log before it mentions
        // "Oodle" even for games that do not need it at all ("Oodle scan reused from the cache: 0 archive(s) named").
        let lines = error.split(separator: "\n").map(String.init)
        let fatal = lines.filter { $0.contains("[x]") }
        return (fatal.isEmpty ? lines : fatal).contains { line in
            if line.contains("Oodle scan") || line.contains("0 archive(s)") || line.contains("DM_OODLE_UE3") { return false }
            // Refusal of versions before b189; these games build now, and the build itself says whether it needs JIT
            if line.contains("with the shaders inline in the cooked packages") { return false }
            return line.contains("gamedec") || line.contains("Oodle")
        }
    }
}
