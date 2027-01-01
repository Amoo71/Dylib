import Foundation
import Darwin

/// Detected container format.
enum PackageFormat: String, Sendable {
    case nsp = "NSP"
    case xci = "XCI"
}

/// A file inside an NSP/XCI container.
struct PackageEntry: Identifiable, Hashable, Sendable {
    /// Relative path, for XCI with the partition, e.g. "secure/abc.nca".
    let path: String
    /// Absolute offset of the data in the file.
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
    case noRomFS(ncaCount: Int, details: [String])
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
        case .noRomFS(let ncaCount, let details):
            let summary = ncaCount == 0
                ? L("No NCA files found. Select the folder containing the extracted .nca files.", "Keine NCA-Dateien gefunden. Wähle den Ordner mit den entpackten .nca-Dateien.")
                : L("No RomFS could be extracted from \(ncaCount) NCA file(s). This does not by itself mean the game files are damaged.", "Aus \(ncaCount) NCA-Datei(en) ließ sich kein RomFS entpacken. Das bedeutet nicht automatisch, dass die Spieldateien beschädigt sind.")
            return ([summary] + details).joined(separator: "\n\n")
        case .notEnoughSpace(let needed, let free):
            return L("Not enough space: needs \(formatBytes(needed)), free \(formatBytes(free)).", "Nicht genug Speicher: benötigt \(formatBytes(needed)), frei \(formatBytes(free)).")
        case .cancelled:
            return L("Cancelled.", "Abgebrochen.")
        }
    }
}

/// Thread-safe cancel flag for running unpack jobs.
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

/// Reads and unpacks NSP/NSZ (PFS0) and XCI/XCZ (gamecard header + HFS0 partitions).
///
/// PFS0 / HFS0:
///   0x00  Magic "PFS0" / "HFS0"
///   0x04  UInt32  number of files
///   0x08  UInt32  size of the string table
///   0x0C  UInt32  reserved
///   0x10  entries (PFS0: 0x18 bytes, HFS0: 0x40 bytes): UInt64 offset, UInt64 size, UInt32 name offset, …
///   ...   string table, then the file data
///
/// XCI:
///   0x100 magic "HEAD" (+0x1000 in dumps with a key area)
///   0x130 UInt64 offset of the root HFS0 → partitions update / normal / secure / logo,
///         each partition is an HFS0 again.
enum PackageReader {
    /// 16 MiB: large blocks = few syscalls, full flash bandwidth.
    static let bufferSize = 16 * 1024 * 1024

    static let supportedExtensions: Set<String> = ["nsp", "nsz", "xci", "xcz"]

    // MARK: - Reading headers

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
            guard !entries.isEmpty else { throw PackageError.corruptHeader("no files") }
            return PackageInfo(format: .nsp, entries: entries)
        }

        // XCI / XCZ (with or without a key area in front)
        for base: UInt64 in [0, 0x1000] {
            guard try magic(handle, at: base + 0x100, fileSize: fileSize) == "HEAD" else { continue }
            let rootOffset = try base &+ readUInt64(handle, at: base + 0x130, fileSize: fileSize)
            let partitions = try parseTable(handle, at: rootOffset, magic: "HFS0", entrySize: 0x40, fileSize: fileSize)

            var entries: [PackageEntry] = []
            for (pIndex, partition) in partitions.enumerated() where partition.size > 0 {
                let partitionName = sanitize(partition.name, index: pIndex)
                // Skip empty/unusual partitions (e.g. "logo" in older dumps)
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
            guard !entries.isEmpty else { throw PackageError.corruptHeader("no partitions with files") }
            return PackageInfo(format: .xci, entries: entries)
        }

        throw PackageError.invalidMagic
    }

    // MARK: - Unpacking

    struct ExtractOptions: Sendable {
        /// XCI only, e.g. "secure": just the game data, directly without subfolders. `nil` = all partitions.
        var partition: String? = nil
        /// Decrypt RomFS / ExeFS from the NCAs (needs `keys`).
        var decrypt = false
        /// Also keep decrypted NCAs as files.
        var keepNCA = false
        /// Only the contents of these DLCs (title IDs, hex): no game, no container files, also from large combined packages.
        var onlyDLC: [String]? = nil
        var keys: KeySet? = nil
    }

    struct ExtractResult: Sendable {
        let fileCount: Int
        let decryptedCount: Int
        /// Number of NCAs in the package (for the note "Load keys for RomFS").
        let ncaCount: Int
        let warnings: [String]
    }

    /// An NCA source: file index (in `fds`), offset, size.
    struct NCACandidate {
        let name: String
        let path: String
        let file: Int
        let offset: UInt64
        let size: UInt64
    }

    /// NSZ/XCZ: unpack every .ncz to the original NCA (temp folder `temp`, same volume as the target) and pass it on as a
    /// normal NCA candidate (new entry in `fds`, the path stays that of the container).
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

    /// Unpacks the container to `destination`, optionally including RomFS/ExeFS.
    ///
    /// Uses POSIX `pread`/`write` with fixed 16 MiB buffers and hardware-accelerated AES-CTR:
    /// no allocations per block, no Foundation overhead, constant RAM use.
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

        // 1) container files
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

        // NCAs (for XCI only from the secure partition)
        let relevant = info.entries.filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
        var candidates = relevant
            .filter { entry in
                let lower = entry.name.lowercased()
                return lower.hasSuffix(".nca") || lower.hasSuffix(".ncz")
            }
            .map { NCACandidate(name: $0.name, path: $0.path, file: 0, offset: $0.dataOffset, size: $0.size) }

        // 2) RomFS / ExeFS from the NCAs
        if options.decrypt, let keys = options.keys {
            var tickets: [Data: Data] = [:]
            for entry in relevant where entry.name.lowercased().hasSuffix(".tik") && entry.size <= 0x10000 {
                if let data = readFully(inFD, offset: entry.dataOffset, count: Int(entry.size)),
                   let ticket = try? NCAReader.parseTicket(data) {
                    tickets[ticket.rightsID] = ticket.encryptedTitleKey
                }
            }
            // NSZ/XCZ: .ncz to the original NCA first (only contents that are not excluded)
            candidates = try resolveNCZ(candidates, fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
            let plan = planDecryption(fds: fds, candidates: candidates, tickets: tickets, keys: keys, usedPaths: &usedPaths)
            if !plan.needUpdate.isEmpty, options.onlyDLC == nil {
                // Base game only complete with its update: in the same package → merge both, otherwise say so
                let updates = contents(of: source, keys: keys).filter { $0.isUpdate && plan.needUpdate.contains($0.baseTitleID) }
                guard !updates.isEmpty else { throw NCAError.baseNeedsUpdate }
                return try extractMerged(base: source, update: source, to: destination, keys: keys, cancel: cancel, progress: progress)
            }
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

    /// Create RomFS / ExeFS / control afterwards from NCA files that are already unpacked.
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
        if !plan.needUpdate.isEmpty, !plan.jobs.contains(where: { $0.path.hasPrefix("romfs/") }) { throw NCAError.baseNeedsUpdate }
        guard !plan.jobs.isEmpty else {
            throw PackageError.noRomFS(ncaCount: candidates.count, details: plan.warnings)
        }
        try run(plan.jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
        return ExtractResult(fileCount: plan.jobs.count, decryptedCount: plan.decryptedNCAs.count, ncaCount: candidates.count, warnings: plan.warnings)
    }

    /// What a package contains (from its CNMT NCAs): game, update or DLC with title ID and version.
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
        // Fallback if a CNMT is not readable (missing key of a newer generation, unusual structure,
        // meta NCA with another name): title ID from the NCA header (needs only header_key), type from the title ID,
        // version from the file name ([v123]). An update is then never unpacked as a base game by mistake.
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
            // No meta NCA at all: program NCAs reveal the title ID as well (update program: …800)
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

    /// Name of the file in which a folder unpacked with an update records its title version (decimal, e.g. 327680).
    static let versionMarker = "nspios-version.txt"

    /// Unpack base game + update into one folder at the update's state (ExeFS/control from the update, RomFS patched).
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
        // NSZ/XCZ: .ncz to the original NCA (separate file entries in fds)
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
        // RomFS sections of the base programs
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
        // Open all NCAs of the update. If the base game is in the same package (XCI/NSP with game + update), its
        // unpatched program is not part of the result: only the program with the update patch counts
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
                // A package with game + update has two CNMTs: the update (type Patch) is decisive, not the base game (v0)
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
                    } else if fs[2] == 1 {
                        planned += try NCAReader.planExeFS(index: index, fd: fds[c.file], section: section, fsHeader: fs, root: "exefs" + suffix)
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
            // CNMT of the update not readable: version from header/file name (otherwise the folder would count as base game v0)
            updateVersion = contents(of: updateURL, keys: keys).filter(\.isUpdate).map(\.version).max() ?? 1
        }
        if let version = updateVersion ?? version {
            try? "\(version)\n".write(to: destination.appendingPathComponent(versionMarker), atomically: true, encoding: .utf8)
        }
        return ExtractResult(fileCount: jobs.count, decryptedCount: programIndex, ncaCount: jobs.count, warnings: warnings)
    }

    /// For other files (update on an installed game).
    static func runJobs(_ jobs: [CopyJob], fds: [Int32], destination: URL, cancel: CancelFlag,
                        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void) throws {
        try run(jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
    }

    // MARK: - Running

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

        // Create large files in advance (full size), then fill them in parallel: small files one piece each, large ones in 32 MB pieces.
        // All readers are stateless or locked (AES-CTR per piece, LZ4 cache with a lock), so all cores can work.
        // Files made of a single piece are created by the core that fills them: games with tens of thousands of small files
        // otherwise opened each one twice, the first time one after another on a single core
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
        // Large pieces first: at the end no core waits for a single large file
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
                        if now &- lastTick >= 80_000_000 {   // at most ~12 UI updates per second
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

    /// One piece of a file: read `count` bytes from `start` (inside the file), decrypt if needed, write to the right place.
    private static func copyPiece(_ job: CopyJob, from start: UInt64, count: UInt64, fds: [Int32], folder: String,
                                  buffer: UnsafeMutableRawPointer, plain: UnsafeMutableRawPointer, chunkSize: Int,
                                  cancel: CancelFlag, advanced: (UInt64) -> Void) throws {
        guard count > 0 else { return }
        // Whole file in one piece: only create it here (see run)
        let whole = start == 0 && count == job.size
        let outFD = open(folder + job.path, whole ? O_WRONLY | O_CREAT | O_TRUNC : O_WRONLY, 0o644)
        guard outFD >= 0 else { throw posixError() }
        defer { close(outFD) }
        let inFD = fds[job.file]

        var position = start          // Position in the output file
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
                if section.sparse != nil {
                    let part = try section.read(fd: inFD, at: offset + position, count: n)
                    part.withUnsafeBytes { plain.copyMemory(from: $0.baseAddress!, byteCount: n) }
                    data = plain
                    break
                }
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

    /// Plans RomFS/ExeFS/control for the given NCAs.
    private static func planDecryption(
        fds: [Int32],
        candidates: [NCACandidate],
        tickets: [Data: Data],
        keys: KeySet,
        usedPaths: inout Set<String>
    ) -> (jobs: [CopyJob], warnings: [String], decryptedNCAs: Set<String>, needUpdate: Set<UInt64>) {
        var jobs: [CopyJob] = []
        var warnings: [String] = []
        var decrypted = Set<String>()
        var needUpdate = Set<UInt64>()

        guard keys.headerKey != nil else {
            return ([], [NCAError.missingKey("header_key").localizedDescription], [], [])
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
                if header.isProgram, header.sections.contains(where: { $0.section.sparse != nil }) {
                    needUpdate.insert(header.titleID & ~0x800)
                    continue
                }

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
                    continue   // manual, legal information, metadata: nothing the game needs
                }

                var ncaJobs: [CopyJob] = []
                var hasPatch = false
                for (index, fs, section) in header.sections {
                    if section.isPatch {
                        // The NCA is kept: the update can be applied with it later (Games › Install update)
                        hasPatch = true
                        continue
                    }
                    switch fs[2] {
                    case 0: // RomFS
                        ncaJobs += try NCAReader.planRomFS(fd: fd, section: section, fsHeader: fs, root: romfsRoot)
                    case 1: // ExeFS
                        if let exefsRoot {
                            ncaJobs += try NCAReader.planExeFS(index: index, fd: fd, section: section, fsHeader: fs, root: exefsRoot)
                        }
                    default:
                        break
                    }
                }

                warnings += header.warnings.map { "\(candidate.name): \($0)" }
                guard !ncaJobs.isEmpty else {
                    // An update's patch and an empty RomFS (DLC that only unlocks something) are fine
                    if hasPatch || header.sections.contains(where: { $0.fsHeader[2] == 0 }) { continue }
                    let sections = header.sections.map {
                        "\($0.index): fs=\($0.fsHeader[2]), hash=\($0.fsHeader[3]), encryption=\($0.fsHeader[4])"
                    }
                    let detail = sections.isEmpty
                        ? "NCA header contains no usable sections."
                        : "NCA content type \(header.contentType); sections: \(sections.joined(separator: "; "))."
                    warnings.append("\(candidate.name): no supported RomFS or ExeFS section was found. \(detail)")
                    continue
                }

                for job in ncaJobs {
                    let path = uniquePath(job.path, used: &usedPaths)
                    jobs.append(CopyJob(path: path, size: job.size, source: job.source, file: candidate.file))
                }
                if !hasPatch { decrypted.insert(candidate.path) }
            } catch {
                warnings.append("\(candidate.name): \(error.localizedDescription)")
            }
        }
        return (jobs, warnings, decrypted, needUpdate)
    }

    // MARK: - Tables (PFS0 / HFS0)

    private struct RawEntry {
        let name: String
        let offset: UInt64   // absolute
        let size: UInt64
    }

    private static func parseTable(_ handle: FileHandle, at base: UInt64, magic expected: String, entrySize: Int, fileSize: UInt64) throws -> [RawEntry] {
        guard base &+ 16 <= fileSize else { throw PackageError.truncated }
        try handle.seek(toOffset: base)
        let header = try readExactly(handle, count: 16)
        guard header.prefix(4).elementsEqual(expected.utf8) else { throw PackageError.invalidMagic }

        let count = Int(header.le32(4))
        let stringTableSize = Int(header.le32(8))
        guard count <= 65_536 else { throw PackageError.corruptHeader("invalid number of files (\(count))") }
        guard stringTableSize <= 16 * 1024 * 1024 else { throw PackageError.corruptHeader("string table too large") }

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
                throw PackageError.corruptHeader("name offset outside the table")
            }
            let nameBytes = strings.isEmpty ? Data() : strings[(strings.startIndex + nameOffset)...].prefix { $0 != 0 }

            let (absolute, overflowA) = dataStart.addingReportingOverflow(offset)
            let (end, overflowB) = absolute.addingReportingOverflow(size)
            guard !overflowA, !overflowB, end <= fileSize else { throw PackageError.truncated }

            result.append(RawEntry(name: String(decoding: nameBytes, as: UTF8.self), offset: absolute, size: size))
        }
        return result
    }

    // MARK: - Helpers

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

    /// Prevents path tricks such as "../" in file names.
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
