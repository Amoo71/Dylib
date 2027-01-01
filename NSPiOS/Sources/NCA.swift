import Foundation
import Darwin

/// A (decryptable) section inside an NCA.
struct NCASection: Sendable {
    /// Absolute offset of the NCA in the container file.
    let ncaOffset: UInt64
    /// Start of the section inside the NCA.
    let offset: UInt64
    let size: UInt64
    /// `true` = AES-CTR, `false` = unencrypted.
    let encrypted: Bool
    let key: Data
    /// Upper 8 bytes of the CTR counter.
    let counterHigh: [UInt8]
    /// Update patch section (AES-CTR-Ex + BKTR): only readable together with the base game.
    var isPatch = false
    /// Base game without the parts its update replaces (Sparse.swift)
    var sparse: SparseLayer? = nil

    /// IV for a (16-byte aligned) position inside the NCA.
    func iv(atNCAOffset position: UInt64) -> [UInt8] {
        var block = position >> 4
        var low = [UInt8](repeating: 0, count: 8)
        for i in stride(from: 7, through: 0, by: -1) {
            low[i] = UInt8(block & 0xFF)
            block >>= 8
        }
        return counterHigh + low
    }

    /// Reads decrypted bytes (for metadata such as RomFS tables).
    func read(fd: Int32, at position: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        guard position &+ UInt64(count) <= size else { throw PackageError.truncated }
        if let sparse { return try sparse.read(self, fd: fd, at: position, count: count) }

        let absolute = offset + position
        let aligned = absolute & ~UInt64(15)
        let delta = Int(absolute - aligned)
        let length = delta + count

        var buffer = Data(count: length)
        let got = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, length, off_t(ncaOffset + aligned)) }
        guard got == length else { throw PackageError.truncated }

        if encrypted {
            buffer = try AESCTR(key: key, iv: iv(atNCAOffset: aligned)).process(buffer)
        }
        return buffer.bytes(delta, count)
    }
}

/// A file written while unpacking.
struct CopyJob: Sendable {
    enum Source: Sendable {
        /// Raw data from an absolute offset in the container file.
        case raw(UInt64)
        /// Decrypted data from an offset inside an NCA section.
        case section(NCASection, UInt64)
        /// Data of the patched RomFS (base game + update) from a virtual offset.
        case patched(PatchedSection, UInt64)
        /// Compressed section (LZ4 blocks) from a virtual offset.
        case compressed(CompressedSection, UInt64)

        /// The first bytes (for small metadata such as CNMT).
        func read(fds: [Int32], file: Int, count: Int) throws -> Data {
            switch self {
            case .raw(let offset):
                var data = Data(count: count)
                let got = data.withUnsafeMutableBytes { pread(fds[file], $0.baseAddress, count, off_t(offset)) }
                guard got == count else { throw PackageError.truncated }
                return data
            case .section(let s, let offset): return try s.read(fd: fds[file], at: offset, count: count)
            case .patched(let p, let offset): return try p.read(fds: fds, at: offset, count: count)
            case .compressed(let c, let offset): return try c.read(fds: fds, file: file, at: offset, count: count)
            }
        }
    }

    let path: String
    let size: UInt64
    let source: Source
    /// Path of the container entry (raw data only).
    var origin: String? = nil
    /// Index of the source file (several loose NCA files).
    var file: Int = 0

    init(path: String, size: UInt64, source: Source, origin: String? = nil, file: Int = 0) {
        self.path = path
        self.size = size
        self.source = source
        self.origin = origin
        self.file = file
    }
}

enum NCAError: LocalizedError {
    case missingKey(String)
    case badHeader
    case missingTicket
    case personalizedTicket
    case compressed
    case compressedSection
    case sparseSection
    /// Sparse base game: left-out data was asked for
    case sparseHole
    /// Sparse base game on its own
    case baseNeedsUpdate
    /// Nothing usable among the NCAs; with the reasons
    case nothingFound([String])
    case missingBase(String)
    case baseUnavailable
    case updateNeedsBase(String)

    var errorDescription: String? {
        switch self {
        case .missingKey(let name):
            return name == "header_key"
                ? L("Key „\(name)“ is missing in your prod.keys.", "Schlüssel „\(name)“ fehlt in deiner prod.keys.")
                : L("Key „\(name)“ is missing in your prod.keys: they are older than this game. Load newer ones in Settings › RomFS.",
                    "Schlüssel „\(name)“ fehlt in deiner prod.keys: Sie ist älter als dieses Spiel. Lade eine neuere unter Einstellungen › RomFS.")
        case .badHeader:
            return L("Can’t decrypt NCA header (wrong header_key?).", "NCA-Header lässt sich nicht entschlüsseln (falscher header_key?).")
        case .missingTicket:
            return L("Ticket (.tik) for this NCA is missing.", "Ticket (.tik) für diese NCA fehlt.")
        case .personalizedTicket:
            return L("Personalized ticket – not supported.", "Personalisiertes Ticket – nicht unterstützt.")
        case .compressed:
            return L("NCZ (compressed) – RomFS needs .nca.", "NCZ (komprimiert) – RomFS nur aus .nca.")
        case .compressedSection:
            return L("This NCA's compressed storage could not be read.", "Der komprimierte Speicher dieser NCA lässt sich nicht lesen.")
        case .sparseSection:
            return L("This NCA uses sparse storage – not supported yet.", "Diese NCA nutzt Sparse-Speicher – noch nicht unterstützt.")
        case .sparseHole:
            return L("This update does not fit the base game: data that only its newest update holds is missing. Import the newest update.",
                     "Dieses Update passt nicht zum Basisspiel: Es fehlen Daten, die nur im neuesten Update stecken. Importiere das neueste Update.")
        case .baseNeedsUpdate:
            return L("This base game is only complete together with its update: the parts the update replaces were left out of it. Your file is not damaged. Import the game's update (NSP) as well – NSPiOS then merges both on its own.",
                     "Dieses Basisspiel ist nur zusammen mit seinem Update vollständig: Teile, die das Update ersetzt, fehlen darin absichtlich. Deine Datei ist nicht kaputt. Importiere auch das Update (NSP) des Spiels – NSPiOS führt dann beide von selbst zusammen.")
        case .nothingFound(let reasons):
            return ([L("No game data found in these files.", "In diesen Dateien wurden keine Spieldaten gefunden.")]
                    + (reasons.isEmpty ? [L("Import the game's NSP/XCI again and unpack it from there.", "Importiere das NSP/XCI des Spiels neu und entpacke es von dort.")] : reasons))
                .joined(separator: "\n\n")
        case .baseUnavailable:
            return L("This part of the update needs the base game's package.", "Dieser Teil des Updates braucht das Paket des Basisspiels.")
        case .updateNeedsBase(let why):
            return L("The update can't be applied to the installed game alone (\(why)). Import the base game's NSP/XCI once.",
                     "Das Update lässt sich nicht allein auf das installierte Spiel anwenden (\(why)). Importiere einmal das NSP/XCI des Basisspiels.")
        case .missingBase(let tid):
            return L("The base game for \(tid) is missing (the update only holds changes).", "Das Basisspiel für \(tid) fehlt (das Update enthält nur Änderungen).")
        }
    }
}

struct NCAHeader {
    let contentType: UInt8
    let titleID: UInt64
    /// (section index, FS header, section)
    let sections: [(index: Int, fsHeader: Data, section: NCASection)]
    var warnings: [String]

    var isProgram: Bool { contentType == 0 }
    var isControl: Bool { contentType == 2 }
    var isData: Bool { contentType == 4 || contentType == 5 }
}

enum NCAReader {
    // MARK: - Tickets

    /// Reads the rights ID and (common) title key from a ticket.
    static func parseTicket(_ ticket: Data) throws -> (rightsID: Data, encryptedTitleKey: Data) {
        guard ticket.count >= 8 else { throw PackageError.truncated }
        let signatureBlock: Int
        switch ticket.le32(0) {
        case 0x10000, 0x10003: signatureBlock = 0x200 + 0x3C
        case 0x10001, 0x10004: signatureBlock = 0x100 + 0x3C
        case 0x10002, 0x10005: signatureBlock = 0x3C + 0x40
        default: throw PackageError.corruptHeader("unknown ticket signature type")
        }
        let base = 4 + signatureBlock
        guard ticket.count >= base + 0x170 else { throw PackageError.truncated }
        if ticket[ticket.startIndex + base + 0x141] != 0 { throw NCAError.personalizedTicket }
        return (ticket.bytes(base + 0x160, 16), ticket.bytes(base + 0x40, 16))
    }

    // MARK: - Header

    /// Only the content type and title ID from the header (needs just header_key, no key area or title keys).
    /// Also works for NCZ (the header stays unchanged there).
    static func peek(fd: Int32, ncaOffset: UInt64, keys: KeySet) -> (contentType: UInt8, titleID: UInt64)? {
        guard let headerKey = keys.headerKey else { return nil }
        var raw = Data(count: 0x400)
        let got = raw.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 0x400, off_t(ncaOffset)) }
        guard got == 0x400, let header = try? AES.xtsDecryptNintendo(raw, key: headerKey) else { return nil }
        let magic = String(decoding: header.bytes(0x200, 4), as: UTF8.self)
        guard magic == "NCA3" || magic == "NCA2" else { return nil }
        return (header[header.startIndex + 0x205], header.le64(0x210))
    }

    static func open(fd: Int32, ncaOffset: UInt64, ncaSize: UInt64, keys: KeySet, tickets: [Data: Data]) throws -> NCAHeader {
        guard let headerKey = keys.headerKey else { throw NCAError.missingKey("header_key") }
        guard ncaSize >= 0xC00 else { throw PackageError.truncated }

        var raw = Data(count: 0xC00)
        let got = raw.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 0xC00, off_t(ncaOffset)) }
        guard got == 0xC00 else { throw PackageError.truncated }

        var header = try AES.xtsDecryptNintendo(raw, key: headerKey)
        let magic = String(decoding: header.bytes(0x200, 4), as: UTF8.self)
        if magic == "NCA2" {
            // NCA2: every FS header is encrypted separately with sector 0
            for i in 0..<4 {
                let start = 0x400 + i * 0x200
                let fs = try AES.xtsDecryptNintendo(raw.bytes(start, 0x200), key: headerKey)
                header.replaceSubrange(start..<(start + 0x200), with: fs)
            }
        } else if magic != "NCA3" {
            throw NCAError.badHeader
        }

        let contentType = header[0x205]
        let keyAreaIndex = header[0x207]
        let generation = Int(max(header[0x206], header[0x220]))
        let revision = generation > 0 ? generation - 1 : 0
        let titleID = header.le64(0x210)
        let rightsID = header.bytes(0x230, 16)

        // Determine the content key
        let contentKey: Data
        if rightsID.allSatisfy({ $0 == 0 }) {
            let kak = keys.keyAreaKey(index: keyAreaIndex, revision: revision)
            guard let kakKey = kak.key else { throw NCAError.missingKey(kak.name) }
            let keyArea = try AES.ecb(header.bytes(0x300, 0x40), key: kakKey, decrypt: true)
            contentKey = keyArea.bytes(0x20, 16)
        } else {
            guard let encrypted = tickets[rightsID] else { throw NCAError.missingTicket }
            let kek = keys.titleKek(revision: revision)
            guard let kekKey = kek.key else { throw NCAError.missingKey(kek.name) }
            contentKey = try AES.ecb(encrypted, key: kekKey, decrypt: true)
        }

        var sections: [(index: Int, fsHeader: Data, section: NCASection)] = []
        var warnings: [String] = []
        for i in 0..<4 {
            let start = UInt64(header.le32(0x240 + i * 0x10)) * 0x200
            let end = UInt64(header.le32(0x240 + i * 0x10 + 4)) * 0x200
            guard end > start else { continue }

            let fs = header.bytes(0x400 + i * 0x200, 0x200)
            // A sparse section may be larger than the file
            let isSparse = magic == "NCA3" && hasSparseLayer(fs)
            guard isSparse || end <= ncaSize else {
                warnings.append(L("Section \(i) goes beyond the end of the file – the file is incomplete.", "Section \(i) geht über das Dateiende hinaus – die Datei ist unvollständig."))
                continue
            }
            let encryption = fs[0x4]
            let counterHigh = (0..<8).map { fs[0x140 + 7 - $0] }

            let encrypted: Bool
            var isPatch = false
            switch encryption {
            case 1: encrypted = false
            case 3, 5: encrypted = true   // 5/6: hash levels unencrypted, data as in 3/4
            case 4, 6:
                encrypted = true
                isPatch = true
            default:
                warnings.append(L("Section \(i): encryption type \(encryption) not supported – skipped.", "Section \(i): Verschlüsselungstyp \(encryption) nicht unterstützt – übersprungen."))
                continue
            }

            sections.append((i, fs, NCASection(
                ncaOffset: ncaOffset,
                offset: start,
                size: end - start,
                encrypted: encrypted,
                key: contentKey,
                counterHigh: counterHigh,
                isPatch: isPatch,
                sparse: isSparse ? try SparseLayer(fd: fd, ncaOffset: ncaOffset, ncaSize: ncaSize, fsHeader: fs,
                                                   key: contentKey, counterHigh: counterHigh) : nil
            )))
        }
        return NCAHeader(contentType: contentType, titleID: titleID, sections: sections, warnings: warnings)
    }

    // MARK: - RomFS

    static func planRomFS(fd: Int32, section: NCASection, fsHeader fs: Data, root: String) throws -> [CopyJob] {
        if section.sparse != nil { throw NCAError.baseNeedsUpdate }
        let region = try romfsRegion(fs)
        if compressionInfo(fs) != nil {
            let (c, start) = try compressed(under: .section(section), fs: fs, region: region, fds: [fd], file: 0, check: isRomFSHeader)
            return try planRomFS(romfsOffset: start, root: root,
                                 read: { try c.read(fds: [fd], file: 0, at: $0, count: $1) },
                                 source: { .compressed(c, $0) })
        }
        return try planRomFS(romfsOffset: region, root: root,
                             read: { try section.read(fd: fd, at: $0, count: $1) },
                             source: { .section(section, $0) })
    }

    /// Patched RomFS (base game + update): tables and files come from the combined stream.
    static func planRomFS(patched: PatchedSection, fds: [Int32], fsHeader fs: Data, root: String) throws -> [CopyJob] {
        if hasSparseLayer(fs) { throw NCAError.sparseSection }
        let region = try romfsRegion(fs)
        if compressionInfo(fs) != nil {
            let (c, start) = try compressed(under: .patched(patched), fs: fs, region: region, fds: fds, file: 0, check: isRomFSHeader)
            return try planRomFS(romfsOffset: start, root: root,
                                 read: { try c.read(fds: fds, file: 0, at: $0, count: $1) },
                                 source: { .compressed(c, $0) })
        }
        return try planRomFS(romfsOffset: region, root: root,
                             read: { try patched.read(fds: fds, at: $0, count: $1) },
                             source: { .patched(patched, $0) })
    }

    static func isRomFSHeader(_ d: Data) -> Bool {
        d.count >= 0x50 && d.le64(0) == 0x50 && d.le64(72) >= 0x50
    }

    /// Where the RomFS (last hash level) starts in the section.
    static func romfsRegion(_ fs: Data) throws -> UInt64 {
        switch fs[fs.startIndex + 3] {
        case 3, 6: // HierarchicalIntegrity (IVFC), SHA-2 or SHA-3
            guard String(decoding: fs.bytes(0x8, 4), as: UTF8.self) == "IVFC" else {
                throw PackageError.corruptHeader("IVFC missing")
            }
            let levels = Int(fs.le32(0x8 + 0xC))
            let last = min(levels - 2, 5)
            guard last >= 0 else { throw PackageError.corruptHeader("IVFC level") }
            return fs.le64(0x8 + 0x10 + last * 0x18)
        case 2, 5: // HierarchicalSha256 / Sha3-256
            let layers = Int(fs.le32(0x2C))
            guard (1...5).contains(layers) else { throw PackageError.corruptHeader("hash layer") }
            return fs.le64(0x30 + (layers - 1) * 0x10)
        default:
            throw PackageError.corruptHeader("unknown RomFS hash type \(fs[fs.startIndex + 3])")
        }
    }

    private static func planRomFS(romfsOffset: UInt64, root: String,
                                  read: (UInt64, Int) throws -> Data,
                                  source: (UInt64) -> CopyJob.Source) throws -> [CopyJob] {
        let header = try read(romfsOffset, 0x50)
        let dirMetaOffset = header.le64(24), dirMetaSize = header.le64(32)
        let fileMetaOffset = header.le64(56), fileMetaSize = header.le64(64)
        let fileDataOffset = header.le64(72)
        let limit: UInt64 = 256 * 1024 * 1024
        guard dirMetaSize < limit, fileMetaSize < limit else { throw PackageError.corruptHeader("RomFS tables too large") }

        let dirs = try read(romfsOffset + dirMetaOffset, Int(dirMetaSize))
        let files = try read(romfsOffset + fileMetaOffset, Int(fileMetaSize))
        let none: UInt32 = 0xFFFF_FFFF

        func name(in table: Data, at offset: Int, lengthAt: Int) -> String? {
            guard offset + lengthAt + 4 <= table.count else { return nil }
            let length = Int(table.le32(offset + lengthAt))
            guard offset + lengthAt + 4 + length <= table.count else { return nil }
            return String(decoding: table.bytes(offset + lengthAt + 4, length), as: UTF8.self)
        }

        var jobs: [CopyJob] = []
        var visited = Set<UInt32>()
        var stack: [(UInt32, String)] = [(0, root)]

        while let item = stack.popLast() {
            let (dirOffset, path) = item
            guard visited.insert(dirOffset).inserted, Int(dirOffset) + 0x18 <= dirs.count else { continue }
            let d = Int(dirOffset)

            // Files of this folder
            var fileOffset = dirs.le32(d + 12)
            var guardCount = 0
            while fileOffset != none, Int(fileOffset) + 0x20 <= files.count, guardCount < 1_000_000 {
                let f = Int(fileOffset)
                let dataOffset = files.le64(f + 8)
                let size = files.le64(f + 16)
                if let fileName = name(in: files, at: f, lengthAt: 0x1C) {
                    jobs.append(CopyJob(
                        path: path + "/" + sanitizeComponent(fileName),
                        size: size,
                        source: source(romfsOffset + fileDataOffset + dataOffset)
                    ))
                }
                fileOffset = files.le32(f + 4)
                guardCount += 1
            }

            // Subfolders
            var childOffset = dirs.le32(d + 8)
            guardCount = 0
            while childOffset != none, Int(childOffset) + 0x18 <= dirs.count, guardCount < 1_000_000 {
                let c = Int(childOffset)
                if let dirName = name(in: dirs, at: c, lengthAt: 0x14) {
                    stack.append((childOffset, path + "/" + sanitizeComponent(dirName)))
                }
                childOffset = dirs.le32(c + 4)
                guardCount += 1
            }
        }
        return jobs
    }

    // MARK: - ExeFS

    static func planExeFS(fd: Int32, section: NCASection, fsHeader fs: Data, root: String) throws -> [CopyJob] {
        guard [2, 5].contains(fs[fs.startIndex + 3]) else { throw PackageError.corruptHeader("ExeFS hash type") }
        if section.sparse != nil { throw NCAError.baseNeedsUpdate }
        let layers = Int(fs.le32(0x2C))
        guard (1...5).contains(layers) else { throw PackageError.corruptHeader("hash layer") }
        let region = fs.le64(0x30 + (layers - 1) * 0x10)
        if compressionInfo(fs) != nil {
            let (c, start) = try compressed(under: .section(section), fs: fs, region: region, fds: [fd], file: 0) {
                $0.count >= 4 && String(decoding: $0.bytes(0, 4), as: UTF8.self) == "PFS0"
            }
            return try planExeFS(pfsOffset: start, root: root,
                                 read: { try c.read(fds: [fd], file: 0, at: $0, count: $1) },
                                 source: { .compressed(c, $0) })
        }
        return try planExeFS(pfsOffset: region, root: root,
                             read: { try section.read(fd: fd, at: $0, count: $1) },
                             source: { .section(section, $0) })
    }

    private static func planExeFS(pfsOffset: UInt64, root: String,
                                  read: (UInt64, Int) throws -> Data,
                                  source: (UInt64) -> CopyJob.Source) throws -> [CopyJob] {
        let head = try read(pfsOffset, 16)
        guard String(decoding: head.bytes(0, 4), as: UTF8.self) == "PFS0" else { throw PackageError.invalidMagic }
        let count = Int(head.le32(4))
        let stringSize = Int(head.le32(8))
        guard count <= 4096, stringSize <= 1024 * 1024 else { throw PackageError.corruptHeader("ExeFS") }

        let table = try read(pfsOffset + 16, count * 0x18 + stringSize)
        let strings = table.bytes(count * 0x18, stringSize)
        let dataStart = pfsOffset + UInt64(16 + count * 0x18 + stringSize)

        return (0..<count).map { i in
            let at = i * 0x18
            let nameOffset = Int(table.le32(at + 16))
            let nameBytes = nameOffset < strings.count ? strings.bytes(nameOffset, strings.count - nameOffset).prefix { $0 != 0 } : Data()
            let fileName = String(decoding: nameBytes, as: UTF8.self)
            return CopyJob(
                path: root + "/" + sanitizeComponent(fileName.isEmpty ? "datei_\(i)" : fileName),
                size: table.le64(at + 8),
                source: source(dataStart + table.le64(at))
            )
        }
    }

    static func sanitizeComponent(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { cleaned = "_" }
        return cleaned
    }
}
