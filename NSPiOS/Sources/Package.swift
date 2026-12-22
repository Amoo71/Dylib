import Foundation
import Darwin

/// Erkanntes Container-Format.
enum PackageFormat: String, Sendable {
    case nsp = "NSP"
    case xci = "XCI"
}

/// Eine Datei innerhalb eines NSP/XCI-Containers.
struct PackageEntry: Identifiable, Hashable, Sendable {
    /// Relativer Pfad, bei XCI mit Partition, z. B. "secure/abc.nca".
    let path: String
    /// Absoluter Offset der Daten in der Datei.
    let dataOffset: UInt64
    let size: UInt64

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var folder: String? {
        let dir = (path as NSString).deletingLastPathComponent
        return dir.isEmpty ? nil : dir
    }
}

struct PackageInfo: Sendable {
    let format: PackageFormat
    let entries: [PackageEntry]
}

enum PackageError: LocalizedError {
    case invalidMagic
    case truncated
    case corruptHeader(String)
    case notEnoughSpace(needed: Int64, free: Int64)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidMagic:
            return L("Not a valid NSP or XCI file.", "Keine gültige NSP- oder XCI-Datei.")
        case .truncated:
            return L("The file is incomplete or damaged.", "Die Datei ist unvollständig oder beschädigt.")
        case .corruptHeader(let detail):
            return L("Damaged header: \(detail)", "Beschädigter Header: \(detail)")
        case .notEnoughSpace(let needed, let free):
            return L("Not enough space: needs \(formatBytes(needed)), free \(formatBytes(free)).", "Nicht genug Speicher: benötigt \(formatBytes(needed)), frei \(formatBytes(free)).")
        case .cancelled:
            return L("Cancelled.", "Abgebrochen.")
        }
    }
}

/// Threadsicheres Abbruch-Flag für laufende Entpack-Vorgänge.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock(); value = true; lock.unlock()
    }
}

/// Liest und entpackt NSP/NSZ (PFS0) und XCI/XCZ (Gamecard-Header + HFS0-Partitionen).
///
/// PFS0 / HFS0:
///   0x00  Magic "PFS0" / "HFS0"
///   0x04  UInt32  Anzahl Dateien
///   0x08  UInt32  Größe der String-Tabelle
///   0x0C  UInt32  reserviert
///   0x10  Einträge (PFS0: 0x18 Byte, HFS0: 0x40 Byte): UInt64 Offset, UInt64 Größe, UInt32 Namens-Offset, …
///   ...   String-Tabelle, danach Dateidaten
///
/// XCI:
///   0x100 Magic "HEAD" (bei Dumps mit Key-Area +0x1000)
///   0x130 UInt64 Offset der Root-HFS0 → Partitionen update / normal / secure / logo,
///         jede Partition ist wieder eine HFS0.
enum PackageReader {
    /// 16 MiB – große Blöcke = wenige Syscalls, volle Flash-Bandbreite.
    static let bufferSize = 16 * 1024 * 1024

    static let supportedExtensions: Set<String> = ["nsp", "nsz", "xci", "xcz"]

    // MARK: - Header lesen

    static func entries(of url: URL) throws -> [PackageEntry] {
        try inspect(url).entries
    }

    static func inspect(_ url: URL) throws -> PackageInfo {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()

        var usedPaths = Set<String>()

        // NSP / NSZ
        if try magic(handle, at: 0, fileSize: fileSize) == "PFS0" {
            let raw = try parseTable(handle, at: 0, magic: "PFS0", entrySize: 0x18, fileSize: fileSize)
            let entries = raw.enumerated().map { index, item in
                PackageEntry(
                    path: uniquePath(sanitize(item.name, index: index), used: &usedPaths),
                    dataOffset: item.offset,
                    size: item.size
                )
            }
            guard !entries.isEmpty else { throw PackageError.corruptHeader("keine Dateien") }
            return PackageInfo(format: .nsp, entries: entries)
        }

        // XCI / XCZ (mit oder ohne vorangestellte Key-Area)
        for base: UInt64 in [0, 0x1000] {
            guard try magic(handle, at: base + 0x100, fileSize: fileSize) == "HEAD" else { continue }
            let rootOffset = try base &+ readUInt64(handle, at: base + 0x130, fileSize: fileSize)
            let partitions = try parseTable(handle, at: rootOffset, magic: "HFS0", entrySize: 0x40, fileSize: fileSize)

            var entries: [PackageEntry] = []
            for (pIndex, partition) in partitions.enumerated() where partition.size > 0 {
                let partitionName = sanitize(partition.name, index: pIndex)
                // Leere/ungewöhnliche Partitionen (z. B. "logo" bei älteren Dumps) überspringen
                guard let files = try? parseTable(handle, at: partition.offset, magic: "HFS0", entrySize: 0x40, fileSize: fileSize) else {
                    continue
                }
                for (fIndex, file) in files.enumerated() {
                    let path = partitionName + "/" + sanitize(file.name, index: fIndex)
                    entries.append(PackageEntry(
                        path: uniquePath(path, used: &usedPaths),
                        dataOffset: file.offset,
                        size: file.size
                    ))
                }
            }
            guard !entries.isEmpty else { throw PackageError.corruptHeader("keine Partitionen mit Dateien") }
            return PackageInfo(format: .xci, entries: entries)
        }

        throw PackageError.invalidMagic
    }

    // MARK: - Entpacken

    struct ExtractOptions: Sendable {
        /// Nur bei XCI – z. B. "secure": nur Spieldaten direkt ohne Unterordner. `nil` = alle Partitionen.
        var partition: String? = nil
        /// RomFS / ExeFS aus den NCAs entschlüsseln (benötigt `keys`).
        var decrypt = false
        /// Entschlüsselte NCAs zusätzlich als Datei behalten.
        var keepNCA = false
        /// Nur die Inhalte dieser DLCs (Titel-IDs, hex): kein Spiel, keine Container-Dateien – auch aus großen Kombi-Paketen.
        var onlyDLC: [String]? = nil
        var keys: KeySet? = nil
    }

    struct ExtractResult: Sendable {
        let fileCount: Int
        let decryptedCount: Int
        /// Anzahl NCAs im Paket (für den Hinweis „Keys laden für RomFS“).
        let ncaCount: Int
        let warnings: [String]
    }

    /// Eine NCA-Quelle: Datei-Index (in `fds`), Offset, Größe.
    struct NCACandidate {
        let name: String
        let path: String
        let file: Int
        let offset: UInt64
        let size: UInt64
    }

    /// NSZ/XCZ: jede .ncz zur Original-NCA entpacken (Temp-Ordner `temp`, gleiches Volume wie das Ziel) und als normale
    /// NCA-Kandidatin weiterreichen (neuer Eintrag in `fds`, Pfad bleibt der des Containers).
    static func resolveNCZ(_ candidates: [NCACandidate], fds: inout [Int32], temp: URL, cancel: CancelFlag,
                           progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void) throws -> [NCACandidate] {
        let compressed = candidates.filter { NCZ.isNCZ($0.name) }
        guard !compressed.isEmpty else { return candidates }
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let total = compressed.reduce(UInt64(0)) { $0 + $1.size }
        var done: UInt64 = 0
        var result: [NCACandidate] = []
        for c in candidates {
            guard NCZ.isNCZ(c.name) else { result.append(c); continue }
            if cancel.isCancelled { throw PackageError.cancelled }
            let name = String(c.name.dropLast(4)) + ".nca"
            let url = temp.appendingPathComponent("\(result.count)-\(name)")
            let before = done
            let label = L("Unpacking NSZ: ", "NSZ entpacken: ") + c.name
            var lastTick: UInt64 = 0
            let size = try NCZ.decode(fd: fds[c.file], offset: c.offset, size: c.size, to: url, cancel: cancel) { d, _ in
                let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                if now &- lastTick >= 80_000_000 { lastTick = now; progress(before + d, total, label) }
            }
            done += c.size
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw posixError() }
            fds.append(fd)
            result.append(NCACandidate(name: name, path: c.path, file: fds.count - 1, offset: 0, size: size))
        }
        return result
    }

    static func nczTemp(near destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(".nspios-ncz-\(UUID().uuidString)", isDirectory: true)
    }

    /// Entpackt den Container nach `destination` – optional inkl. RomFS/ExeFS.
    ///
    /// Nutzt POSIX `pread`/`write` mit festen 16-MiB-Puffern und hardwarebeschleunigtem AES-CTR:
    /// keine Allokationen pro Block, kein Foundation-Overhead, konstanter RAM-Verbrauch.
    @discardableResult
    static func extract(
        _ source: URL,
        to destination: URL,
        options: ExtractOptions = ExtractOptions(),
        cancel: CancelFlag,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void
    ) throws -> ExtractResult {
        let info = try inspect(source)

        let inFD = open(source.path, O_RDONLY)
        guard inFD >= 0 else { throw posixError() }
        _ = fcntl(inFD, F_RDAHEAD, 1)
        var fds: [Int32] = [inFD]
        let nczTemp = Self.nczTemp(near: destination)
        defer {
            fds.forEach { close($0) }
            try? FileManager.default.removeItem(at: nczTemp)
        }

        // 1) Container-Dateien
        var entries = info.entries.map { (path: $0.path, entry: $0) }
        if info.format == .xci, let partition = options.partition {
            let prefix = partition + "/"
            let selected = info.entries.filter { $0.path.hasPrefix(prefix) }
            if !selected.isEmpty {
                entries = selected.map { (path: String($0.path.dropFirst(prefix.count)), entry: $0) }
            }
        }
        var jobs = entries.map {
            CopyJob(path: $0.path, size: $0.entry.size, source: .raw($0.entry.dataOffset), origin: $0.entry.path)
        }
        var usedPaths = Set(jobs.map(\.path))
        var warnings: [String] = []
        var decryptedNCAs = Set<String>()

        // NCAs (bei XCI nur aus der secure-Partition)
        let relevant = info.entries.filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
        var candidates = relevant
            .filter { entry in
                let lower = entry.name.lowercased()
                return lower.hasSuffix(".nca") || lower.hasSuffix(".ncz")
            }
            .map { NCACandidate(name: $0.name, path: $0.path, file: 0, offset: $0.dataOffset, size: $0.size) }

        // 2) RomFS / ExeFS aus den NCAs
        if options.decrypt, let keys = options.keys {
            var tickets: [Data: Data] = [:]
            for entry in relevant where entry.name.lowercased().hasSuffix(".tik") && entry.size <= 0x10000 {
                if let data = readFully(inFD, offset: entry.dataOffset, count: Int(entry.size)),
                   let ticket = try? NCAReader.parseTicket(data) {
                    tickets[ticket.rightsID] = ticket.encryptedTitleKey
                }
            }
            // NSZ/XCZ: .ncz erst zur Original-NCA (nur Inhalte, die nicht ausgeschlossen sind)
            candidates = try resolveNCZ(candidates, fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
            let plan = planDecryption(fds: fds, candidates: candidates, tickets: tickets, keys: keys, usedPaths: &usedPaths)
            jobs += plan.jobs
            warnings += plan.warnings
            decryptedNCAs = plan.decryptedNCAs
            if !options.keepNCA {
                jobs.removeAll { job in job.origin.map { decryptedNCAs.contains($0) } ?? false }
            }
        }

        if let only = options.onlyDLC {
            let roots = Set(only.map { "romfs_\($0.lowercased())" })
            jobs = jobs.filter { job in roots.contains(where: { job.path.lowercased().hasPrefix($0 + "/") }) }
        }
        try run(jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
        return ExtractResult(fileCount: jobs.count, decryptedCount: decryptedNCAs.count, ncaCount: candidates.count, warnings: warnings)
    }

    /// RomFS / ExeFS / Control nachträglich aus bereits entpackten NCA-Dateien erzeugen.
    static func extractRomFS(
        ncaFiles: [URL],
        ticketFiles: [URL],
        to destination: URL,
        keys: KeySet,
        cancel: CancelFlag,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void
    ) throws -> ExtractResult {
        var fds: [Int32] = []
        let nczTemp = Self.nczTemp(near: destination)
        defer {
            fds.forEach { close($0) }
            try? FileManager.default.removeItem(at: nczTemp)
        }

        var candidates: [NCACandidate] = []
        for url in ncaFiles {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_RDAHEAD, 1)
            fds.append(fd)
            let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            candidates.append(NCACandidate(name: url.lastPathComponent, path: url.path, file: fds.count - 1, offset: 0, size: size))
        }

        var tickets: [Data: Data] = [:]
        for url in ticketFiles {
            if let data = try? Data(contentsOf: url), data.count <= 0x10000,
               let ticket = try? NCAReader.parseTicket(data) {
                tickets[ticket.rightsID] = ticket.encryptedTitleKey
            }
        }

        var usedPaths = Set<String>()
        candidates = try resolveNCZ(candidates, fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
        let plan = planDecryption(fds: fds, candidates: candidates, tickets: tickets, keys: keys, usedPaths: &usedPaths)
        guard !plan.jobs.isEmpty else {
            throw PackageError.corruptHeader(
                ([L("No RomFS found.", "Keine RomFS gefunden.")] + plan.warnings).joined(separator: "\n\n")
            )
        }
        try run(plan.jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
        return ExtractResult(fileCount: plan.jobs.count, decryptedCount: plan.decryptedNCAs.count, ncaCount: candidates.count, warnings: plan.warnings)
    }

    /// Was ein Paket enthält (aus seinen CNMT-NCAs): Spiel, Update oder DLC mit Titel-ID und Version.
    static func contents(of url: URL, keys: KeySet) -> [ContentMeta.Info] {
        guard keys.headerKey != nil, let info = try? inspect(url) else { return [] }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        let entries = info.entries.filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
        var result: [ContentMeta.Info] = []
        var unreadable: [PackageEntry] = []
        for entry in entries where entry.name.lowercased().hasSuffix(".cnmt.nca") {
            if let header = try? NCAReader.open(fd: fd, ncaOffset: entry.dataOffset, ncaSize: entry.size, keys: keys, tickets: [:]),
               let meta = ContentMeta.info(fd: fd, header: header) {
                result.append(meta)
            } else {
                unreadable.append(entry)
            }
        }
        // Rückfall, wenn ein CNMT nicht lesbar ist (fehlender Key einer neueren Generation, ungewöhnlicher Aufbau,
        // anders benannte Meta-NCA): Titel-ID aus dem NCA-Header (braucht nur header_key), Typ aus der Titel-ID,
        // Version aus dem Dateinamen ([v123]). So wird ein Update nie fälschlich als Basisspiel entpackt.
        if result.isEmpty || !unreadable.isEmpty {
            let fileVersion = ContentMeta.versionFromFileName(url.lastPathComponent)
            var seen = Set(result.map(\.titleID))
            let metaNCAs = unreadable.isEmpty
                ? entries.filter { ["nca", "ncz"].contains(($0.name as NSString).pathExtension.lowercased()) && $0.size <= 64 << 20 }
                : unreadable
            for entry in metaNCAs {
                guard let peek = NCAReader.peek(fd: fd, ncaOffset: entry.dataOffset, keys: keys), peek.contentType == 1,
                      seen.insert(peek.titleID).inserted else { continue }
                result.append(ContentMeta.guess(titleID: peek.titleID, fileVersion: fileVersion))
            }
            // Gar keine Meta-NCA: Programm-NCAs verraten die Titel-ID ebenso (Update-Programm: …800)
            if result.isEmpty {
                for entry in entries where ["nca", "ncz"].contains((entry.name as NSString).pathExtension.lowercased()) {
                    guard let peek = NCAReader.peek(fd: fd, ncaOffset: entry.dataOffset, keys: keys), peek.contentType == 0,
                          seen.insert(peek.titleID).inserted else { continue }
                    result.append(ContentMeta.guess(titleID: peek.titleID, fileVersion: fileVersion))
                }
            }
        }
        return result
    }

    /// Name der Datei, in der ein mit Update entpackter Ordner seine Titelversion vermerkt (dezimal, z. B. 327680).
    static let versionMarker = "nspios-version.txt"

    /// Basisspiel + Update zu einem Ordner im Update-Stand entpacken (ExeFS/Control aus dem Update, RomFS gepatcht).
    static func extractMerged(
        base baseURL: URL,
        update updateURL: URL,
        to destination: URL,
        keys: KeySet,
        cancel: CancelFlag,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void
    ) throws -> ExtractResult {
        guard keys.headerKey != nil else { throw NCAError.missingKey("header_key") }
        let baseInfo = try inspect(baseURL)
        let updateInfo = try inspect(updateURL)

        var fds: [Int32] = []
        let nczTemp = Self.nczTemp(near: destination)
        defer {
            fds.forEach { close($0) }
            try? FileManager.default.removeItem(at: nczTemp)
        }
        for url in [baseURL, updateURL] {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw posixError() }
            _ = fcntl(fd, F_RDAHEAD, 1)
            fds.append(fd)
        }

        func candidates(_ info: PackageInfo, file: Int) -> [NCACandidate] {
            info.entries
                .filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
                .filter { $0.name.lowercased().hasSuffix(".nca") || NCZ.isNCZ($0.name) }
                .map { NCACandidate(name: $0.name, path: $0.path, file: file, offset: $0.dataOffset, size: $0.size) }
        }
        // NSZ/XCZ: .ncz zur Original-NCA (eigene Datei-Einträge in fds)
        let baseCandidates = try resolveNCZ(candidates(baseInfo, file: 0), fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
        let updateCandidates = try resolveNCZ(candidates(updateInfo, file: 1), fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
        var tickets: [Data: Data] = [:]
        for (info, fd) in [(baseInfo, fds[0]), (updateInfo, fds[1])] {
            for entry in info.entries where entry.name.lowercased().hasSuffix(".tik") && entry.size <= 0x10000 {
                if let data = readFully(fd, offset: entry.dataOffset, count: Int(entry.size)),
                   let ticket = try? NCAReader.parseTicket(data) {
                    tickets[ticket.rightsID] = ticket.encryptedTitleKey
                }
            }
        }

        var warnings: [String] = []
        // RomFS-Sections der Basis-Programme
        var baseRomFS: [UInt64: (section: NCASection, file: Int)] = [:]
        for c in baseCandidates where !c.name.lowercased().hasSuffix(".cnmt.nca") {
            do {
                let header = try NCAReader.open(fd: fds[c.file], ncaOffset: c.offset, ncaSize: c.size, keys: keys, tickets: tickets)
                guard header.isProgram else { continue }
                for (_, fs, section) in header.sections where fs[2] == 0 && !section.isPatch {
                    baseRomFS[header.titleID] = (section, c.file)
                }
            } catch {
                warnings.append("\(c.name): \(error.localizedDescription)")
            }
        }
        func baseSection(for titleID: UInt64) -> (section: NCASection, file: Int)? {
            baseRomFS[titleID] ?? baseRomFS[titleID & ~0x800] ?? (baseRomFS.count == 1 ? baseRomFS.values.first : nil)
        }

        var jobs: [CopyJob] = []
        var usedPaths = Set<String>()
        var version: UInt32?
        var updateVersion: UInt32?
        var programIndex = 0
        // Alle NCAs des Updates öffnen. Liegt das Basisspiel im selben Paket (XCI/NSP mit Spiel + Update), gehört dessen
        // ungepatchtes Programm nicht zum Ergebnis: nur das Programm mit Update-Patch zählt
        var updateNCAs: [(candidate: NCACandidate, header: NCAHeader)] = []
        for c in updateCandidates {
            do {
                updateNCAs.append((c, try NCAReader.open(fd: fds[c.file], ncaOffset: c.offset, ncaSize: c.size, keys: keys, tickets: tickets)))
            } catch {
                warnings.append("\(c.name): \(error.localizedDescription)")
            }
        }
        let patchedTitles = Set(updateNCAs.filter { $0.header.isProgram && $0.header.sections.contains { $0.section.isPatch } }
                                    .map { $0.header.titleID & ~0x800 })
        for (c, header) in updateNCAs {
            if header.isProgram, patchedTitles.contains(header.titleID & ~0x800),
               !header.sections.contains(where: { $0.section.isPatch }) {
                continue
            }
            if c.name.lowercased().hasSuffix(".cnmt.nca") {
                // Paket mit Spiel + Update hat zwei CNMTs: maßgeblich ist das Update (Typ Patch), nicht das Basisspiel (v0)
                if let meta = ContentMeta.info(fd: fds[c.file], header: header) {
                    if meta.isUpdate {
                        updateVersion = max(updateVersion ?? 0, meta.version)
                    } else {
                        version = max(version ?? 0, meta.version)
                    }
                }
                continue
            }
            let titleHex = String(format: "%016llx", header.titleID & ~0x800)
            var planned: [CopyJob] = []
            if header.isProgram {
                let suffix = programIndex == 0 ? "" : "_\(titleHex)"
                programIndex += 1
                for (index, fs, section) in header.sections {
                    if fs[2] == 0 {
                        if section.isPatch {
                            guard let base = baseSection(for: header.titleID) else {
                                throw NCAError.missingBase(String(format: "%016llX", header.titleID & ~0x800))
                            }
                            let patched = try PatchedSection(base: base.section, baseFile: base.file, patch: section, patchFile: c.file, patchFS: fs, fds: fds)
                            planned += try NCAReader.planRomFS(patched: patched, fds: fds, fsHeader: fs, root: "romfs" + suffix)
                        } else {
                            planned += try NCAReader.planRomFS(fd: fds[c.file], section: section, fsHeader: fs, root: "romfs" + suffix)
                        }
                    } else if fs[2] == 1, index == 0 {
                        planned += try NCAReader.planExeFS(fd: fds[c.file], section: section, fsHeader: fs, root: "exefs" + suffix)
                    }
                }
            } else if header.isControl {
                for (_, fs, section) in header.sections where fs[2] == 0 && !section.isPatch {
                    planned += try NCAReader.planRomFS(fd: fds[c.file], section: section, fsHeader: fs, root: "control")
                }
            }
            for job in planned {
                jobs.append(CopyJob(path: uniquePath(job.path, used: &usedPaths), size: job.size, source: job.source, file: c.file))
            }
        }
        guard programIndex > 0 else {
            throw PackageError.corruptHeader(([L("No program found in the update.", "Kein Programm im Update gefunden.")] + warnings).joined(separator: "\n\n"))
        }

        try run(jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
        if updateVersion == nil, !patchedTitles.isEmpty {
            // CNMT des Updates nicht lesbar: Version aus Header/Dateiname (sonst gälte der Ordner als Basisspiel v0)
            updateVersion = contents(of: updateURL, keys: keys).filter(\.isUpdate).map(\.version).max() ?? 1
        }
        if let version = updateVersion ?? version {
            try? "\(version)\n".write(to: destination.appendingPathComponent(versionMarker), atomically: true, encoding: .utf8)
        }
        return ExtractResult(fileCount: jobs.count, decryptedCount: programIndex, ncaCount: jobs.count, warnings: warnings)
    }

    /// Für andere Dateien (Update auf installiertes Spiel).
    static func runJobs(_ jobs: [CopyJob], fds: [Int32], destination: URL, cancel: CancelFlag,
                        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void) throws {
        try run(jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
    }

    // MARK: - Ausführen

    private static func run(
        _ jobs: [CopyJob],
        fds: [Int32],
        destination: URL,
        cancel: CancelFlag,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void
    ) throws {
        let totalBytes = jobs.reduce(UInt64(0)) { $0 + $1.size }
        let free = FS.freeSpace()
        if free > 0, Int64(clamping: totalBytes) > free {
            throw PackageError.notEnoughSpace(needed: Int64(clamping: totalBytes), free: free)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for folder in Set(jobs.map { ($0.path as NSString).deletingLastPathComponent }) where !folder.isEmpty {
            try fm.createDirectory(at: destination.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }

        // Große Dateien vorab anlegen (volle Größe), dann parallel füllen: kleine Dateien je ein Stück, große in 32-MB-Stücken.
        // Alle Leser sind zustandslos bzw. gesperrt (AES-CTR pro Stück, LZ4-Cache mit Lock) – so arbeiten alle Kerne.
        // Dateien aus nur einem Stück legt der Kern an, der sie füllt: Spiele mit zehntausenden kleinen Dateien öffneten
        // sonst jede zweimal, das erste Mal nacheinander auf einem Kern
        let pieceSize: UInt64 = 32 << 20
        let folder = destination.path + "/"
        for job in jobs where job.size == 0 || job.size > pieceSize {
            let outPath = folder + job.path
            let fd = open(outPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw posixError() }
            if job.size > 0, ftruncate(fd, off_t(job.size)) != 0 { let e = posixError(); close(fd); throw e }
            close(fd)
        }

        struct Piece { let job: Int; let offset: UInt64; let count: UInt64 }
        var pieces: [Piece] = []
        pieces.reserveCapacity(jobs.count)
        for (i, job) in jobs.enumerated() {
            var o: UInt64 = 0
            repeat {
                let n = min(pieceSize, job.size - o)
                pieces.append(Piece(job: i, offset: o, count: n))
                o += n
            } while o < job.size
        }
        // Große Stücke zuerst: am Ende wartet kein Kern auf eine einzelne große Datei
        pieces.sort { $0.count > $1.count }

        let workers = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
        let chunkSize = 4 << 20
        let state = NSLock()
        var next = 0
        var done: UInt64 = 0
        var lastTick: UInt64 = 0
        var failure: Error?
        progress(0, totalBytes, jobs.first?.path ?? "")

        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize + 16, alignment: 16_384)
            defer { buffer.deallocate() }
            let plain = UnsafeMutableRawPointer.allocate(byteCount: chunkSize + 16, alignment: 16_384)
            defer { plain.deallocate() }
            while true {
                state.lock()
                if failure != nil || cancel.isCancelled || next >= pieces.count {
                    if failure == nil, cancel.isCancelled { failure = PackageError.cancelled }
                    state.unlock(); return
                }
                let piece = pieces[next]
                next += 1
                state.unlock()
                do {
                    try copyPiece(jobs[piece.job], from: piece.offset, count: piece.count, fds: fds, folder: folder,
                                  buffer: buffer, plain: plain, chunkSize: chunkSize, cancel: cancel) { n in
                        state.lock()
                        done += n
                        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        if now &- lastTick >= 80_000_000 {   // max. ~12 UI-Updates pro Sekunde
                            lastTick = now
                            progress(done, totalBytes, jobs[piece.job].path)
                        }
                        state.unlock()
                    }
                } catch {
                    state.lock()
                    if failure == nil { failure = error }
                    state.unlock()
                    return
                }
            }
        }
        if let failure { throw failure }
        progress(totalBytes, totalBytes, "")
    }

    /// Ein Stück einer Datei: `count` Bytes ab `start` (innerhalb der Datei) lesen, ggf. entschlüsseln, an die Stelle schreiben.
    private static func copyPiece(_ job: CopyJob, from start: UInt64, count: UInt64, fds: [Int32], folder: String,
                                  buffer: UnsafeMutableRawPointer, plain: UnsafeMutableRawPointer, chunkSize: Int,
                                  cancel: CancelFlag, advanced: (UInt64) -> Void) throws {
        guard count > 0 else { return }
        // Ganze Datei in einem Stück: hier erst anlegen (siehe run)
        let whole = start == 0 && count == job.size
        let outFD = open(folder + job.path, whole ? O_WRONLY | O_CREAT | O_TRUNC : O_WRONLY, 0o644)
        guard outFD >= 0 else { throw posixError() }
        defer { close(outFD) }
        let inFD = fds[job.file]

        var position = start          // Position in der Ausgabedatei
        var remaining = count
        while remaining > 0 {
            if cancel.isCancelled { throw PackageError.cancelled }
            let n = Int(min(UInt64(chunkSize), remaining))
            let data: UnsafeMutableRawPointer
            switch job.source {
            case .patched(let patched, let base):
                try patched.read(fds: fds, at: base + position, into: plain, count: n)
                data = plain
            case .compressed(let compressed, let base):
                try compressed.read(fds: fds, file: job.file, at: base + position, into: plain, count: n)
                data = plain
            case .raw(let offset):
                try readExactly(inFD, buffer, n, offset + position)
                data = buffer
            case .section(let section, let offset):
                guard offset &+ job.size <= section.size else { throw PackageError.truncated }
                let absolute = section.offset + offset + position
                let aligned = section.encrypted ? absolute & ~UInt64(15) : absolute
                let skip = Int(absolute - aligned)
                try readExactly(inFD, buffer, skip + n, section.ncaOffset + aligned)
                if section.encrypted {
                    let ctr = try AESCTR(key: section.key, iv: section.iv(atNCAOffset: aligned))
                    try ctr.process(buffer, plain, count: skip + n)
                    data = plain + skip
                } else {
                    data = buffer + skip
                }
            }
            try pwriteAll(outFD, data, n, position)
            position += UInt64(n)
            remaining -= UInt64(n)
            advanced(UInt64(n))
        }
    }

    private static func readExactly(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
        var got = 0
        while got < count {
            let n = pread(fd, buffer + got, count - got, off_t(offset + UInt64(got)))
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            if n == 0 { throw PackageError.truncated }
            got += n
        }
    }

    private static func pwriteAll(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
        var written = 0
        while written < count {
            let n = pwrite(fd, buffer + written, count - written, off_t(offset + UInt64(written)))
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            written += n
        }
    }

    private static func readFully(_ fd: Int32, offset: UInt64, count: Int) -> Data? {
        guard count > 0 else { return nil }
        var data = Data(count: count)
        let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return got == count ? data : nil
    }

    /// Plant RomFS/ExeFS/Control für die übergebenen NCAs.
    private static func planDecryption(
        fds: [Int32],
        candidates: [NCACandidate],
        tickets: [Data: Data],
        keys: KeySet,
        usedPaths: inout Set<String>
    ) -> (jobs: [CopyJob], warnings: [String], decryptedNCAs: Set<String>) {
        var jobs: [CopyJob] = []
        var warnings: [String] = []
        var decrypted = Set<String>()

        guard keys.headerKey != nil else {
            return ([], [NCAError.missingKey("header_key").localizedDescription], [])
        }

        var programIndex = 0
        for candidate in candidates {
            let lower = candidate.name.lowercased()
            if lower.hasSuffix(".ncz") {
                warnings.append("\(candidate.name): \(NCAError.compressed.localizedDescription)")
                continue
            }
            guard lower.hasSuffix(".nca"), !lower.hasSuffix(".cnmt.nca") else { continue }
            let fd = fds[candidate.file]

            do {
                let header = try NCAReader.open(fd: fd, ncaOffset: candidate.offset, ncaSize: candidate.size, keys: keys, tickets: tickets)
                let titleHex = String(format: "%016llx", header.titleID)

                let romfsRoot: String
                var exefsRoot: String?
                if header.isProgram {
                    let suffix = programIndex == 0 ? "" : "_\(titleHex)"
                    romfsRoot = "romfs" + suffix
                    exefsRoot = "exefs" + suffix
                    programIndex += 1
                } else if header.isControl {
                    romfsRoot = "control"
                } else if header.isData {
                    romfsRoot = "romfs_\(titleHex)"
                } else {
                    continue
                }

                var ncaJobs: [CopyJob] = []
                var hasPatch = false
                for (index, fs, section) in header.sections {
                    if section.isPatch {
                        // Die NCA bleibt erhalten: mit ihr lässt sich das Update später einspielen (Games › Update installieren)
                        hasPatch = true
                        _ = index
                        continue
                    }
                    switch fs[2] {
                    case 0: // RomFS
                        ncaJobs += try NCAReader.planRomFS(fd: fd, section: section, fsHeader: fs, root: romfsRoot)
                    case 1 where index == 0 && exefsRoot != nil: // ExeFS
                        ncaJobs += try NCAReader.planExeFS(fd: fd, section: section, fsHeader: fs, root: exefsRoot!)
                    default:
                        break
                    }
                }

                warnings += header.warnings.map { "\(candidate.name): \($0)" }
                guard !ncaJobs.isEmpty else { continue }

                for job in ncaJobs {
                    let path = uniquePath(job.path, used: &usedPaths)
                    jobs.append(CopyJob(path: path, size: job.size, source: job.source, file: candidate.file))
                }
                if !hasPatch { decrypted.insert(candidate.path) }
            } catch {
                warnings.append("\(candidate.name): \(error.localizedDescription)")
            }
        }
        return (jobs, warnings, decrypted)
    }

    // MARK: - Tabellen (PFS0 / HFS0)

    private struct RawEntry {
        let name: String
        let offset: UInt64   // absolut
        let size: UInt64
    }

    private static func parseTable(_ handle: FileHandle, at base: UInt64, magic expected: String, entrySize: Int, fileSize: UInt64) throws -> [RawEntry] {
        guard base &+ 16 <= fileSize else { throw PackageError.truncated }
        try handle.seek(toOffset: base)
        let header = try readExactly(handle, count: 16)
        guard header.prefix(4).elementsEqual(expected.utf8) else { throw PackageError.invalidMagic }

        let count = Int(header.le32(4))
        let stringTableSize = Int(header.le32(8))
        guard count <= 65_536 else { throw PackageError.corruptHeader("ungültige Dateianzahl (\(count))") }
        guard stringTableSize <= 16 * 1024 * 1024 else { throw PackageError.corruptHeader("String-Tabelle zu groß") }

        let table = try readExactly(handle, count: count * entrySize)
        let strings = try readExactly(handle, count: stringTableSize)
        let dataStart = base + UInt64(16 + count * entrySize + stringTableSize)

        var result: [RawEntry] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let at = index * entrySize
            let offset = table.le64(at)
            let size = table.le64(at + 8)
            let nameOffset = Int(table.le32(at + 16))
            guard nameOffset < max(strings.count, 1) else {
                throw PackageError.corruptHeader("Namens-Offset außerhalb der Tabelle")
            }
            let nameBytes = strings.isEmpty ? Data() : strings[(strings.startIndex + nameOffset)...].prefix { $0 != 0 }

            let (absolute, overflowA) = dataStart.addingReportingOverflow(offset)
            let (end, overflowB) = absolute.addingReportingOverflow(size)
            guard !overflowA, !overflowB, end <= fileSize else { throw PackageError.truncated }

            result.append(RawEntry(name: String(decoding: nameBytes, as: UTF8.self), offset: absolute, size: size))
        }
        return result
    }

    // MARK: - Hilfsfunktionen

    private static func magic(_ handle: FileHandle, at offset: UInt64, fileSize: UInt64) throws -> String? {
        guard offset + 4 <= fileSize else { return nil }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: 4), data.count == 4 else { return nil }
        return String(bytes: data, encoding: .ascii)
    }

    private static func readUInt64(_ handle: FileHandle, at offset: UInt64, fileSize: UInt64) throws -> UInt64 {
        guard offset + 8 <= fileSize else { throw PackageError.truncated }
        try handle.seek(toOffset: offset)
        return try readExactly(handle, count: 8).le64(0)
    }

    private static func writeAll(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int) throws {
        var written = 0
        while written < count {
            let n = write(fd, buffer + written, count - written)
            if n < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            written += n
        }
    }

    private static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func readExactly(_ handle: FileHandle, count: Int) throws -> Data {
        if count == 0 { return Data() }
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw PackageError.truncated
        }
        return data
    }

    private static func uniquePath(_ path: String, used: inout Set<String>) -> String {
        var candidate = path
        var n = 2
        while used.contains(candidate) {
            let dir = (path as NSString).deletingLastPathComponent
            let file = "\(n)_" + (path as NSString).lastPathComponent
            candidate = dir.isEmpty ? file : dir + "/" + file
            n += 1
        }
        used.insert(candidate)
        return candidate
    }

    /// Verhindert Pfad-Tricks wie "../" in Dateinamen.
    private static func sanitize(_ name: String, index: Int) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            cleaned = "datei_\(index)"
        }
        return cleaned
    }
}
