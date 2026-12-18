import Foundation

/// NUP-Container (.nup, SPEC v1): Basisspiel, Updates und DLC in einer Datei, unverschlüsselt (keine prod.keys nötig).
/// Entpackt wird mit upstreams Reader (py/nspios_engine/nup.py → pack_nup.py).
enum NUP {
    static func isNUP(_ url: URL) -> Bool { url.pathExtension.lowercased() == "nup" }

    /// Beginnt mit "NUP" (Superblock)?
    static func hasMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 3)) == Data("NUP".utf8)
    }
}
