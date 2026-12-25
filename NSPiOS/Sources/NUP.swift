import Foundation

/// NUP container (.nup, SPEC v1): base game, updates and DLC in one file, unencrypted (no prod.keys needed).
/// Unpacked with upstream's reader (py/nspios_engine/nup.py → pack_nup.py).
enum NUP {
    static func isNUP(_ url: URL) -> Bool { url.pathExtension.lowercased() == "nup" }

    /// Does it start with "NUP" (superblock)?
    static func hasMagic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 3)) == Data("NUP".utf8)
    }
}
