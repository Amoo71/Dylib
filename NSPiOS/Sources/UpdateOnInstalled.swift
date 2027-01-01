import Foundation
import Darwin
import CryptoKit

/// Unchanged parts of the base RomFS, put together from the files of a game that is already installed.
///
/// For unchanged data an update refers to offsets in the original base package. The update itself reveals which file was
/// there: a file whose data comes entirely from the base was there in one piece and exists in the installed game under
/// the same path. This gives a map base offset → (file, position). After that every data block whose checksum the
/// update contains is verified against the IVFC SHA-256; it only continues if everything matches.
final class ReconstructedBase: @unchecked Sendable {
    struct Span {
        let start: UInt64
        let end: UInt64
        let url: URL
    }

    let spans: [Span]
    private var handles: [URL: Int32] = [:]
    private let lock = NSLock()

    init(spans: [Span]) {
        self.spans = spans.sorted { $0.start < $1.start }
    }

    deinit {
        handles.values.forEach { close($0) }
    }

    /// Small gaps between files (alignment in the RomFS) are zeros; larger gaps are unknown data.
    private static let maxPadding: UInt64 = 0x200
    /// Read unknown base ranges as zeros (padding in the original). Only allowed if every affected block is
    /// confirmed against a checksum of the update afterwards (build → verify with mustVerify).
    var unknownAsZero = false

    private func fd(_ url: URL) throws -> Int32 {
        lock.lock(); defer { lock.unlock() }
        if let fd = handles[url] { return fd }
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw NCAError.updateNeedsBase(url.lastPathComponent) }
        handles[url] = fd
        return fd
    }

    private func span(containing p: UInt64) -> (index: Int, inside: Bool) {
        var lo = 0, hi = spans.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if spans[mid].start <= p { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        if found >= 0, p < spans[found].end { return (found, true) }
        return (found, false)
    }

    func covers(_ start: UInt64, _ length: UInt64) -> Bool {
        var p = start
        let end = start + length
        while p < end {
            let (i, inside) = span(containing: p)
            if inside {
                p = spans[i].end
            } else {
                let next = i + 1 < spans.count ? spans[i + 1].start : UInt64.max
                let gapEnd = min(next, end)
                guard gapEnd - p <= Self.maxPadding else { return false }
                p = gapEnd
            }
        }
        return true
    }

    func read(at position: UInt64, into out: UnsafeMutableRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let p = position + UInt64(done)
            let (i, inside) = span(containing: p)
            if inside {
                let s = spans[i]
                let n = Int(min(UInt64(count - done), s.end - p))
                let handle = try fd(s.url)
                var got = 0
                while got < n {
                    let r = pread(handle, out + done + got, n - got, off_t(p - s.start) + off_t(got))
                    if r < 0 && errno == EINTR { continue }
                    guard r > 0 else { throw NCAError.updateNeedsBase(s.url.lastPathComponent) }
                    got += r
                }
                done += n
            } else {
                let next = i + 1 < spans.count ? spans[i + 1].start : UInt64.max
                let n = Int(min(UInt64(count - done), next - p))
                guard UInt64(n) <= Self.maxPadding || unknownAsZero else {
                    throw NCAError.updateNeedsBase(L("unknown base data", "unbekannte Basisdaten"))
                }
                memset(out + done, 0, n)
                done += n
            }
        }
    }

    // MARK: - Building the map

    /// Builds the map for `patched` from the RomFS folder of the installed game and verifies it.
    static func build(patched: PatchedSection, fds: [Int32], patchFS fs: Data, installedRomFS: URL,
                      cancel: CancelFlag, progress: (UInt64, UInt64, String) -> Void) throws -> ReconstructedBase {
        // 1) File list of the patched RomFS (header and tables must come from the update)
        patched.baseSource = .none
        let jobs: [CopyJob]
        do {
            jobs = try NCAReader.planRomFS(patched: patched, fds: fds, fsHeader: fs, root: "")
        } catch NCAError.baseUnavailable {
            throw NCAError.updateNeedsBase(L("the file table is unchanged", "die Dateitabelle ist unverändert"))
        }

        // 2) Files of the installed game
        // relative paths directly from the enumerator (independent of /var ↔ /private/var)
        var installed: [String: (url: URL, size: UInt64)] = [:]
        let fm = FileManager.default
        let root = installedRomFS.resolvingSymlinksInPath()
        if let walker = fm.enumerator(atPath: root.path) {
            while let relative = walker.nextObject() as? String {
                guard let attributes = walker.fileAttributes,
                      attributes[.type] as? FileAttributeType == .typeRegular else { continue }
                let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
                installed["/" + relative] = (root.appendingPathComponent(relative), size)
            }
        }
        guard !installed.isEmpty else { throw NCAError.updateNeedsBase(L("no installed game files", "keine installierten Spieldateien")) }

        // 3) Anchors. Strong: file entirely from the base, in one piece, same size → it was there unchanged.
        //    Changed: file with parts of its old content → possible old start positions, the checksums decide.
        let verifier = BlockVerifier(patched: patched, fds: fds, fs: fs)
        var strong: [Span] = []
        var changedFiles: [(path: String, url: URL, size: UInt64, candidates: [UInt64], pieces: [(virtual: UInt64, length: UInt64)])] = []
        var baseFragments: [(start: UInt64, length: UInt64, path: String, virtual: UInt64)] = []
        var used = Set<String>()
        for job in jobs {
            guard case .patched(_, let virtualStart) = job.source, job.size > 0 else { continue }
            let pieces = patched.fragments(at: virtualStart, count: job.size)
            let fromBase = pieces.filter { !$0.fromPatch }
            guard !fromBase.isEmpty else { continue }
            baseFragments += fromBase.map { ($0.physical, $0.length, job.path, $0.virtual) }
            guard let file = installed[job.path], file.size > 0 else { continue }
            let starts = fromBase.map { $0.physical &- ($0.virtual - virtualStart) }
            if Set(starts).count == 1, fromBase.count == pieces.count, file.size == job.size {
                strong.append(Span(start: starts[0], end: starts[0] + file.size, url: file.url))
                used.insert(job.path)
                continue
            }
            // The old file must contain all its base pieces: start in [largest end − size, smallest beginning]
            let lowest = fromBase.map(\.physical).min()!
            let highestEnd = fromBase.map { $0.physical + $0.length }.max()!
            let lo = highestEnd > file.size ? highestEnd - file.size : 0
            var votes: [UInt64: Int] = [:]
            for c in starts where c >= lo && c <= lowest { votes[c, default: 0] += 1 }
            var candidates = votes.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
            for edge in [lowest, lo, lowest & ~15, (lo + 15) & ~15] where edge >= lo && edge <= lowest && !candidates.contains(edge) {
                candidates.append(edge)
            }
            guard !candidates.isEmpty else { continue }
            changedFiles.append((job.path, file.url, file.size, Array(candidates.prefix(48)),
                                 fromBase.map { ($0.virtual, $0.length) }))
        }

        var spans = strong
        func overlaps(_ span: Span) -> Bool { spans.contains { $0.start < span.end && span.start < $0.end } }
        /// Tries out ranges: the first one whose verified blocks all match (at least one verified) wins;
        /// if none can be verified, the first one.
        func choose(_ options: [Span], pieces: [(virtual: UInt64, length: UInt64)]) -> (span: Span, verified: Bool)? {
            let candidates = options.filter { !overlaps($0) }
            guard let first = candidates.first else { return nil }
            guard let verifier else { return (first, false) }
            let blocks = verifier.blocks(of: pieces)
            var untestable: Span?
            for option in candidates {
                if cancel.isCancelled { return nil }
                patched.baseSource = .files(ReconstructedBase(spans: spans + [option]))
                let result = verifier.sample(blocks, limit: 6)
                if result.failed == 0 && result.passed > 0 { return (option, true) }
                if result.failed == 0 && untestable == nil { untestable = option }
            }
            return untestable.map { ($0, false) }
        }

        // two rounds: in the second one more neighbours are fixed, so more blocks can be verified
        var pending = changedFiles.sorted { $0.size > $1.size }
        for round in 0..<2 {
            var left: [(path: String, url: URL, size: UInt64, candidates: [UInt64], pieces: [(virtual: UInt64, length: UInt64)])] = []
            for (n, file) in pending.enumerated() {
                progress(UInt64(n), UInt64(pending.count), L("Matching changed files …", "Ordne geänderte Dateien zu …"))
                let options = file.candidates.map { Span(start: $0, end: $0 + file.size, url: file.url) }
                // Round 1 only takes confirmed hits, round 2 also unverified ones (the final check reveals mistakes)
                if let pick = choose(options, pieces: file.pieces), pick.verified || round == 1 {
                    spans.append(pick.span)
                    used.insert(file.path)
                } else {
                    left.append(file)
                }
            }
            pending = left
        }

        // 3b) Fill gaps: base pieces that are not in any range yet belong to files that have another name in the
        //     update or are missing. Files still free that fit into the gap and contain the piece are tried.
        var free = installed.filter { !used.contains($0.key) && $0.value.size > 0 }
        func align(_ v: UInt64) -> UInt64 { (v + 15) & ~15 }
        var tried = Set<String>()
        var progressMade = true
        while progressMade {
            progressMade = false
            let probe = ReconstructedBase(spans: spans)
            let sorted = spans.sorted { $0.start < $1.start }
            for fragment in baseFragments where !probe.covers(fragment.start, fragment.length) {
                let key = "\(fragment.start)"
                guard !tried.contains(key) else { continue }
                tried.insert(key)
                let gapStart = align(sorted.last(where: { $0.start <= fragment.start })?.end ?? 0)
                let gapEnd = sorted.first(where: { $0.start > fragment.start })?.start ?? UInt64.max
                guard gapStart <= fragment.start, fragment.start + fragment.length <= gapEnd else { continue }
                let gap = gapEnd == UInt64.max ? UInt64.max : gapEnd - gapStart
                var options: [(span: Span, rest: UInt64, key: String)] = []
                for (path, file) in free where align(file.size) <= gap {
                    for position in Set([gapStart, gapEnd == UInt64.max ? gapStart : (gapEnd - align(file.size)) & ~15]) {
                        guard position <= fragment.start, fragment.start + fragment.length <= position + file.size else { continue }
                        let rest = gap == UInt64.max ? UInt64.max - file.size : gap - align(file.size)
                        options.append((Span(start: position, end: position + file.size, url: file.url), rest, path))
                    }
                }
                options.sort { $0.rest < $1.rest }
                if let chosen = choose(Array(options.prefix(24).map(\.span)), pieces: [(fragment.virtual, fragment.length)]),
                   let pick = options.first(where: { $0.span.start == chosen.span.start && $0.span.url == chosen.span.url }) {
                    spans.append(chosen.span)
                    free.removeValue(forKey: pick.key)
                    progressMade = true
                    break
                }
            }
        }
        let base = ReconstructedBase(spans: spans)

        // 4) Base pieces that are in no file: padding of the original (zeros), but only if every block
        //    with such a piece is confirmed against a checksum of the update. Otherwise rather stop.
        let missing = baseFragments.filter { !base.covers($0.start, $0.length) }
        var paths: [String] = []
        for m in missing where !paths.contains(m.path) && paths.count < 3 { paths.append(m.path) }
        let bytes = missing.reduce(UInt64(0)) { $0 + $1.length }
        let notFound = NCAError.updateNeedsBase(L("\(bytes / 1024) KB of base data not found in the installed game – \(paths.joined(separator: ", "))",
                                                  "\(bytes / 1024) KB Basisdaten nicht im installierten Spiel gefunden – \(paths.joined(separator: ", "))"))
        if !missing.isEmpty {
            NSLog("NSPiOS: update on installed game: \(bytes) bytes of base data outside any file, in \(Set(missing.map(\.path)).sorted()) – read as zeros, every block must verify")
            base.unknownAsZero = true
        }
        patched.baseSource = .files(base)

        // 5) Verify everything against the update's IVFC checksums
        guard let verifier else {
            if !missing.isEmpty { throw notFound }
            return base
        }
        let required = verifier.blocks(of: missing.map { ($0.virtual, $0.length) })
        let all = verifier.baseBlocks()
        var checked: UInt64 = 0, verified = 0
        for k in all {
            if cancel.isCancelled { throw PackageError.cancelled }
            checked += 1
            if checked % 64 == 0 { progress(checked, UInt64(all.count), L("Checking game data …", "Prüfe Spieldaten …")) }
            switch verifier.check(k) {
            case true?: verified += 1
            case false?:
                if required.contains(k) { throw notFound }
                let owner = baseFragments.first { verifier.blocks(of: [($0.virtual, $0.length)]).contains(k) }?.path ?? "?"
                throw NCAError.updateNeedsBase(L("check failed at block \(k) (\(owner))", "Prüfung bei Block \(k) fehlgeschlagen (\(owner))"))
            case nil:
                if required.contains(k) { throw notFound }
            }
        }
        NSLog("NSPiOS: update on installed game: \(verified) of \(all.count) blocks checked against the update's hashes")
        return base
    }
}

/// Verifies data blocks of the patched RomFS against the IVFC checksums (SHA-256 per block) as far as they are in the update.
final class BlockVerifier {
    private let patched: PatchedSection
    private let fds: [Int32]
    private let data: (offset: UInt64, size: UInt64, block: UInt64)
    private let hashes: (offset: UInt64, size: UInt64, block: UInt64)
    private let buffer: UnsafeMutableRawPointer

    init?(patched: PatchedSection, fds: [Int32], fs: Data) {
        guard fs[3] == 3, String(decoding: fs.bytes(0x8, 4), as: UTF8.self) == "IVFC" else { return nil }
        let levels = Int(fs.le32(0x8 + 0xC))
        let dataLevel = min(levels - 2, 5)
        guard dataLevel >= 1 else { return nil }
        func level(_ i: Int) -> (offset: UInt64, size: UInt64, block: UInt64) {
            let at = 0x8 + 0x10 + i * 0x18
            return (fs.le64(at), fs.le64(at + 8), UInt64(1) << UInt64(fs.le32(at + 16)))
        }
        data = level(dataLevel)
        hashes = level(dataLevel - 1)
        guard data.block >= 0x200, data.block <= 0x100000 else { return nil }
        self.patched = patched
        self.fds = fds
        buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(data.block), alignment: 64)
    }

    deinit { buffer.deallocate() }

    func blocks(of pieces: [(virtual: UInt64, length: UInt64)]) -> IndexSet {
        var set = IndexSet()
        for piece in pieces where piece.length > 0 && piece.virtual >= data.offset && piece.virtual < data.offset + data.size {
            let first = (piece.virtual - data.offset) / data.block
            let last = (min(piece.virtual + piece.length, data.offset + data.size) - 1 - data.offset) / data.block
            set.insert(integersIn: Int(first)...Int(last))
        }
        return set
    }

    /// All blocks with a base part.
    func baseBlocks() -> IndexSet {
        blocks(of: patched.fragments(at: data.offset, count: data.size).filter { !$0.fromPatch }.map { ($0.virtual, $0.length) })
    }

    /// true/false: checksum matches/does not match; nil: not verifiable (checksum not in the update or data unknown).
    func check(_ k: Int) -> Bool? {
        let hashAt = hashes.offset + UInt64(k) * 32
        guard hashAt + 32 <= hashes.offset + hashes.size,
              patched.fragments(at: hashAt, count: 32).allSatisfy(\.fromPatch),
              let expected = try? patched.read(fds: fds, at: hashAt, count: 32) else { return nil }
        let blockStart = data.offset + UInt64(k) * data.block
        let length = Int(min(data.block, data.offset + data.size - blockStart))
        do { try patched.read(fds: fds, at: blockStart, into: buffer, count: length) } catch { return nil }
        if Data(SHA256.hash(data: UnsafeRawBufferPointer(start: buffer, count: length))) == expected { return true }
        if length < Int(data.block) {
            memset(buffer + length, 0, Int(data.block) - length)
            return Data(SHA256.hash(data: UnsafeRawBufferPointer(start: buffer, count: Int(data.block)))) == expected
        }
        return false
    }

    /// Verifies up to `limit` verifiable blocks (spread over the set), stops at the first error.
    func sample(_ blocks: IndexSet, limit: Int) -> (passed: Int, failed: Int) {
        let all = Array(blocks)
        guard !all.isEmpty else { return (0, 0) }
        var order: [Int] = []
        let step = max(1, all.count / (limit * 4))
        var i = 0
        while i < all.count { order.append(all[i]); i += step }
        if let last = all.last, order.last != last { order.append(last) }
        var passed = 0
        for k in order {
            switch check(k) {
            case true?: passed += 1
            case false?: return (passed, 1)
            case nil: break
            }
            if passed >= limit { break }
        }
        return (passed, 0)
    }
}

extension PackageReader {
    /// Apply an update to an installed game without the base package: unchanged data comes from its RomFS folder.
    /// `source`: update package (NSP/XCI), an NCA file or a folder with the update's NCAs (+ .tik).
    static func extractUpdate(
        _ source: URL,
        onto installedRomFS: URL,
        to destination: URL,
        keys: KeySet,
        cancel: CancelFlag,
        progress: @escaping (_ done: UInt64, _ total: UInt64, _ currentFile: String) -> Void
    ) throws -> ExtractResult {
        guard keys.headerKey != nil else { throw NCAError.missingKey("header_key") }
        var fds: [Int32] = []
        let nczTemp = PackageReader.nczTemp(near: destination)
        defer {
            fds.forEach { close($0) }
            try? FileManager.default.removeItem(at: nczTemp)
        }
        var ncas: [(name: String, file: Int, offset: UInt64, size: UInt64)] = []
        var tickets: [Data: Data] = [:]

        func openFile(_ url: URL) throws -> Int {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw PackageError.corruptHeader(url.lastPathComponent) }
            _ = fcntl(fd, F_RDAHEAD, 1)
            fds.append(fd)
            return fds.count - 1
        }
        func addTicket(_ data: Data) {
            if let ticket = try? NCAReader.parseTicket(data) { tickets[ticket.rightsID] = ticket.encryptedTitleKey }
        }

        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        if isDirectory || ["nca", "ncz"].contains(source.pathExtension.lowercased()) {
            let found = FS.ncaFiles(in: source)
            for url in found.ncas where ["nca", "ncz"].contains(url.pathExtension.lowercased()) {
                let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                ncas.append((url.lastPathComponent, try openFile(url), 0, size))
            }
            for url in found.tickets {
                if let data = try? Data(contentsOf: url), data.count <= 0x10000 { addTicket(data) }
            }
        } else {
            let info = try inspect(source)
            let file = try openFile(source)
            let entries = info.entries.filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
            for entry in entries where entry.name.lowercased().hasSuffix(".tik") && entry.size <= 0x10000 {
                var data = Data(count: Int(entry.size))
                let got = data.withUnsafeMutableBytes { pread(fds[file], $0.baseAddress, Int(entry.size), off_t(entry.dataOffset)) }
                if got == Int(entry.size) { addTicket(data) }
            }
            for entry in entries where entry.name.lowercased().hasSuffix(".nca") || NCZ.isNCZ(entry.name) {
                ncas.append((entry.name, file, entry.dataOffset, entry.size))
            }
        }
        // NSZ/XCZ: .ncz to the original NCA
        if ncas.contains(where: { NCZ.isNCZ($0.name) }) {
            let resolved = try resolveNCZ(ncas.map { NCACandidate(name: $0.name, path: $0.name, file: $0.file, offset: $0.offset, size: $0.size) },
                                          fds: &fds, temp: nczTemp, cancel: cancel, progress: progress)
            ncas = resolved.map { ($0.name, $0.file, $0.offset, $0.size) }
        }

        var jobs: [CopyJob] = []
        var version: UInt32?
        var programs = 0
        var patchFound = false
        for nca in ncas {
            let fd = fds[nca.file]
            guard let header = try? NCAReader.open(fd: fd, ncaOffset: nca.offset, ncaSize: nca.size, keys: keys, tickets: tickets) else { continue }
            if nca.name.lowercased().hasSuffix(".cnmt.nca") {
                // only the update's CNMT counts (the same package can also contain that of the base game, v0)
                if let meta = ContentMeta.info(fd: fd, header: header), meta.isUpdate {
                    version = max(version ?? 0, meta.version)
                }
                continue
            }
            var planned: [CopyJob] = []
            if header.isProgram {
                guard programs == 0 else { continue }   // a program: the installed game
                programs += 1
                for (index, fs, section) in header.sections {
                    if fs[2] == 0 {
                        if section.isPatch {
                            patchFound = true
                            if NCAReader.compressionInfo(fs) != nil {
                                // compressed RomFS: the checksum search works on the uncompressed base data
                                throw NCAError.updateNeedsBase(L("compressed game data", "komprimierte Spieldaten"))
                            }
                            let patched = try PatchedSection(baseSource: .none, patch: section, patchFile: nca.file, patchFS: fs, fds: fds)
                            _ = try ReconstructedBase.build(patched: patched, fds: fds, patchFS: fs, installedRomFS: installedRomFS,
                                                            cancel: cancel, progress: progress)
                            planned += try NCAReader.planRomFS(patched: patched, fds: fds, fsHeader: fs, root: "romfs")
                        } else {
                            planned += try NCAReader.planRomFS(fd: fd, section: section, fsHeader: fs, root: "romfs")
                        }
                    } else if fs[2] == 1 {
                        planned += try NCAReader.planExeFS(index: index, fd: fd, section: section, fsHeader: fs, root: "exefs")
                    }
                }
            } else if header.isControl {
                for (_, fs, section) in header.sections where fs[2] == 0 && !section.isPatch {
                    planned += try NCAReader.planRomFS(fd: fd, section: section, fsHeader: fs, root: "control")
                }
            }
            jobs += planned.map { CopyJob(path: $0.path, size: $0.size, source: $0.source, file: nca.file) }
        }
        guard programs > 0 else {
            throw PackageError.corruptHeader(L("No update program found here. Pick the update NSP/XCI, or a folder that still holds its .nca files.",
                                               "Hier ist kein Update-Programm. Wähle das Update-NSP/XCI oder einen Ordner, der noch seine .nca-Dateien hat."))
        }
        guard patchFound || jobs.contains(where: { $0.path.hasPrefix("romfs/") }) else {
            throw PackageError.corruptHeader(L("This folder no longer holds the update's RomFS patch (.nca). Pick the update NSP/XCI instead.",
                                               "Dieser Ordner enthält den RomFS-Patch des Updates (.nca) nicht mehr. Wähle stattdessen das Update-NSP/XCI."))
        }
        try runJobs(jobs, fds: fds, destination: destination, cancel: cancel, progress: progress)
        if version == nil, patchFound {
            // CNMT not readable: version from header/file name, otherwise the update would be applied again on the next start
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir), !isDir.boolValue {
                version = PackageReader.contents(of: source, keys: keys).filter(\.isUpdate).map(\.version).max()
            }
            version = version ?? ContentMeta.versionFromFileName(source.lastPathComponent) ?? 1
        }
        if let version {
            try? "\(version)\n".write(to: destination.appendingPathComponent(versionMarker), atomically: true, encoding: .utf8)
        }
        return ExtractResult(fileCount: jobs.count, decryptedCount: programs, ncaCount: ncas.count, warnings: [])
    }
}
