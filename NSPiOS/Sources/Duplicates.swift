import Foundation

/// Doppelte Pakete und entpackte Ordner („Spiel.nsp“ und „Spiel 2.nsp“) sowie alte Shader-Bibliotheken finden und löschen.
/// Doppelt heißt: Byte für Byte gleich. Ein Exemplar bleibt immer.
enum Duplicates {
    private static var fm: FileManager { .default }

    /// Löscht in `dir` jeden Eintrag, der einem anderen genau gleicht. `inUse`: Namen, die ein Spiel benutzt – die bleiben.
    static func remove(in dir: URL, inUse: Set<String> = []) -> (count: Int, freed: Int64) {
        var groups: [String: [(url: URL, files: [String: Int64])]] = [:]
        for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where !name.hasPrefix(".") && !name.hasSuffix(".part") {
            let url = dir.appendingPathComponent(name)
            guard let files = tree(url), files.values.contains(where: { $0 > 0 }) else { continue }
            // Nur wer dieselben Dateien mit denselben Größen hat, wird überhaupt gelesen
            groups[files.map { "\($0.key):\($0.value)" }.sorted().joined(separator: "\n"), default: []].append((url, files))
        }
        var count = 0
        var freed: Int64 = 0
        for group in groups.values where group.count > 1 {
            // Benutzte zuerst, dann der kürzere Name („Spiel“ vor „Spiel 2“)
            let sorted = group.sorted {
                let a = $0.url.lastPathComponent, b = $1.url.lastPathComponent
                if inUse.contains(a) != inUse.contains(b) { return inUse.contains(a) }
                return a.count != b.count ? a.count < b.count : a < b
            }
            var kept: [URL] = []
            for item in sorted {
                if !inUse.contains(item.url.lastPathComponent), kept.contains(where: { same($0, item.url, files: item.files.keys) }),
                   (try? fm.removeItem(at: item.url)) != nil {
                    count += 1
                    freed += item.files.values.reduce(0, +)
                } else {
                    kept.append(item.url)
                }
            }
        }
        return (count, freed)
    }

    /// Alle Dateien (Pfad im Ordner → Größe; bei einer einzelnen Datei ist der Pfad leer). nil: Verweise oder nicht lesbar.
    private static func tree(_ url: URL) -> [String: Int64]? {
        guard let kind = attributes(url) else { return nil }
        if kind.type == .typeRegular { return ["": kind.size] }
        guard kind.type == .typeDirectory, let paths = try? fm.subpathsOfDirectory(atPath: url.path) else { return nil }
        var files: [String: Int64] = [:]
        for path in paths {
            guard let item = attributes(url.appendingPathComponent(path)) else { return nil }
            if item.type == .typeRegular { files[path] = item.size } else if item.type != .typeDirectory { return nil }
        }
        return files
    }

    private static func attributes(_ url: URL) -> (type: FileAttributeType, size: Int64)? {
        guard let a = try? fm.attributesOfItem(atPath: url.path), let type = a[.type] as? FileAttributeType else { return nil }
        return (type, (a[.size] as? NSNumber)?.int64Value ?? 0)
    }

    private static func same(_ a: URL, _ b: URL, files: Dictionary<String, Int64>.Keys) -> Bool {
        files.allSatisfy { path in
            path.isEmpty ? sameFile(a, b) : sameFile(a.appendingPathComponent(path), b.appendingPathComponent(path))
        }
    }

    /// Inhalt vergleichen; ein Lesefehler zählt als „verschieden“.
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        guard let first = try? FileHandle(forReadingFrom: a), let second = try? FileHandle(forReadingFrom: b) else { return false }
        defer { try? first.close(); try? second.close() }
        while true {
            let equal: Bool? = autoreleasepool {
                do {
                    let x = try first.read(upToCount: 4 << 20) ?? Data(), y = try second.read(upToCount: 4 << 20) ?? Data()
                    if x != y { return false }
                    return x.isEmpty ? true : nil   // beide zu Ende
                } catch { return false }
            }
            if let equal { return equal }
        }
    }

    // MARK: Shader

    /// Fertige Shader-Bibliotheken (`cache/<ID>/<Schlüssel>.img`, je mehrere hundert MB): die benutzte bleibt, ältere Stände gehen.
    /// Benutzt = dieselbe Datei wie die im Arbeitsordner oder im installierten Spiel, sonst die neueste.
    static func removeOldLibraries(in dir: URL, used: [URL]) -> Int64 {
        let images = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "img" }
        guard images.count > 1 else { return 0 }
        let numbers = Set(used.compactMap(fileNumber))
        let newest = images.max { modified($0) < modified($1) }
        let keep = images.first { fileNumber($0).map(numbers.contains) ?? false } ?? newest
        var freed: Int64 = 0
        for image in images where image != keep {
            freed += removeFile(image)
            freed += removeFile(image.deletingPathExtension().appendingPathExtension("json"))
        }
        return freed
    }

    /// Übersetzungs-Cache je Shader (`cas-<Kette>.db`): nur der neueste Stand. Ein Bau übernimmt aus den älteren, was er braucht.
    static func removeOldGenerations(in cache: URL) -> Int64 {
        let names = (try? fm.contentsOfDirectory(atPath: cache.path)) ?? []
        let stores = names.filter { $0.hasPrefix("cas") && $0.hasSuffix(".db") }.map { cache.appendingPathComponent($0) }
        guard stores.count > 1, let keep = stores.max(by: { written($0) < written($1) }) else { return 0 }
        var freed: Int64 = 0
        for store in stores where store != keep {
            for suffix in ["", "-wal", "-shm", "-journal", ".lock"] { freed += removeFile(URL(fileURLWithPath: store.path + suffix)) }
        }
        return freed
    }

    /// SQLite schreibt zuerst ins Protokoll daneben (-wal)
    private static func written(_ store: URL) -> Date { max(modified(store), modified(URL(fileURLWithPath: store.path + "-wal"))) }

    private static func removeFile(_ url: URL) -> Int64 {
        let size = attributes(url)?.size ?? 0
        return (try? fm.removeItem(at: url)) != nil ? size : 0
    }

    private static func fileNumber(_ url: URL) -> Int? {
        ((try? fm.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? NSNumber)?.intValue
    }

    private static func modified(_ url: URL) -> Date {
        ((try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date) ?? .distantPast
    }
}
