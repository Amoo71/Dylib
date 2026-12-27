import Foundation
import CryptoKit

enum RecompError: LocalizedError, Equatable {
    case unreadable(String), incomplete, damaged, password, zipMethod
    case notRecognised, otherGame, otherVersion, missing(String), space(Int64), engineInvalid, engineVersion(String)
    case needsLiveContainer

    var errorDescription: String? {
        switch self {
        case .unreadable(let name): return L("\(name) can't be read.", "\(name) lässt sich nicht lesen.")
        case .incomplete: return L("The file is incomplete. Copy or download it again.", "Die Datei ist unvollständig. Kopiere oder lade sie noch einmal.")
        case .damaged: return L("The file is damaged.", "Die Datei ist beschädigt.")
        case .password: return L("The archive has a password. Unpack it first.", "Das Archiv hat ein Passwort. Entpacke es zuerst.")
        case .zipMethod: return L("This kind of ZIP compression isn't supported. Pack it as a normal ZIP.", "Diese ZIP-Kompression wird nicht unterstützt. Packe es als normales ZIP.")
        case .notRecognised:
            return L("No supported game was found in it. NSPiOS takes Switch games (NSP, NSZ, XCI, XCZ) and Midnight Club: Los Angeles – Complete Edition for Xbox 360 (ISO, ZIP, RAR, 7z or folder).",
                     "Darin wurde kein unterstütztes Spiel gefunden. NSPiOS nimmt Switch-Spiele (NSP, NSZ, XCI, XCZ) und Midnight Club: Los Angeles – Complete Edition für Xbox 360 (ISO, ZIP, RAR, 7z oder Ordner).")
        case .otherGame: return L("This is another Xbox 360 game. Only Midnight Club: Los Angeles – Complete Edition is supported.",
                                  "Das ist ein anderes Xbox-360-Spiel. Unterstützt wird nur Midnight Club: Los Angeles – Complete Edition.")
        case .otherVersion: return L("This is Midnight Club: Los Angeles, but another version. The Complete Edition (USA/Europe), unchanged, is needed.",
                                     "Das ist Midnight Club: Los Angeles, aber eine andere Version. Nötig ist die unveränderte Complete Edition (USA/Europa).")
        case .missing(let name): return L("The game is incomplete: \(name) is missing.", "Das Spiel ist unvollständig: \(name) fehlt.")
        case .space(let bytes):
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            return L("Not enough storage: \(size) must be free.", "Zu wenig Speicher: \(size) müssen frei sein.")
        case .engineInvalid: return L("This IPA isn't the MCLA 4iOS app.", "Diese IPA ist nicht die App MCLA 4iOS.")
        case .engineVersion(let v): return L("MCLA 4iOS \(v) is too old. Version 1.0.4 or newer is needed.", "MCLA 4iOS \(v) ist zu alt. Nötig ist Version 1.0.4 oder neuer.")
        case .needsLiveContainer: return L("Installing needs LiveContainer.", "Zum Installieren wird LiveContainer benötigt.")
        }
    }
}

/// Midnight Club: Los Angeles – Complete Edition (Xbox 360) through the MCLA 4iOS app: that app is the game's program, already
/// translated for the iPhone; the data comes from the user's own disc. NSPiOS finds the data in whatever file it gets,
/// checks it and puts both together.
enum MCLA {
    static let engineID = "mcla"
    static let titleID = "545407F8"
    static let name = "Midnight Club: Los Angeles"
    static let bundleID = "com.koreanseats.mcla"
    static let dataFolder = "MCLA_Game_Files"
    /// Always the same data folder, so that saves are found again after deleting and adding the game
    static let dataUUID = "4D434C41-2D4E-4150-8000-0000545407F8"
    static let downloadPage = URL(string: "https://github.com/KoreanSeats1/MCLA-4iOS/releases/tag/v1.0.4")!

    /// default.xex of the discs whose program code is the translated one (SHA-256)
    static let programs: Set<String> = [
        "c386f4001fa569e6ad4b982f441f67412f00b3f47c166134555cd4b59854a432",
        "6e78e00a84beee89aa23f4f3f5ed4ff7cc443e6efe356b50ec6ee8d29a8632c7",
    ]
    static let required = ["default.xex", "xarchive_audio.rpf", "xarchive_audlo.rpf", "xarchive_cache.rpf", "xarchive_music.rpf"]

    static let extensions: Set<String> = ["iso", "xiso", "zip", "ipa", "rar", "7z"]

    /// By name only: may this be something for here (and not a Switch package)?
    static func mayTake(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
            || (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    enum Outcome: Sendable { case game, engine(URL) }   // engine: unpacked app in the work folder

    /// Everything that is there of the game in `folder`; nil = complete
    static func firstMissing(in folder: URL) -> String? {
        required.first { name in
            let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.size] as? NSNumber
            return (size?.int64Value ?? 0) == 0
        }
    }

    /// Deletes what an unpacking left behind; if the app was ended just while the data was exchanged, the old data comes back.
    static func clearWork(_ work: URL, data: URL) {
        let fm = FileManager.default, old = work.appendingPathComponent("old", isDirectory: true)
        if fm.fileExists(atPath: old.path), firstMissing(in: data) != nil {
            try? fm.removeItem(at: data)
            try? fm.moveItem(at: old, to: data)
        }
        try? fm.removeItem(at: work)
    }

    /// Recognises `source` and unpacks it. Game: complete and checked in `target` afterwards (the old one is only replaced then).
    /// `work`: folder for the time in between, on the same volume; the caller deletes it.
    static func unpack(_ source: URL, to target: URL, work: URL, free: Int64, cancelled: @escaping () -> Bool,
                       progress: @escaping (UInt64, UInt64, String) -> Void) throws -> Outcome {
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let writer = Writer(folder: work.appendingPathComponent("game", isDirectory: true), free: free, cancelled: cancelled, progress: progress)

        if (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            try takeFolder(source, writer: writer, move: false, work: work)
        } else {
            let file = try ByteSource(source)
            if let disc = try XboxDisc(file) {
                try takeDisc(disc, writer: writer)
            } else if let zip = try BigZip(file) {
                if zip.entries.contains(where: { $0.path.hasPrefix("Payload/") && $0.path.hasSuffix(".app/Info.plist") }) {
                    return .engine(try takeEngine(source, work: work))
                }
                try takeZip(zip, writer: writer, work: work)
            } else if Archive.canOpen(source) {
                let out = work.appendingPathComponent("archive", isDirectory: true)
                let size = file.size
                guard free > Int64(size) + reserve else { throw RecompError.space(Int64(size) + reserve) }
                progress(0, 0, source.lastPathComponent)
                try Archive.extract(source, to: out, cancelled: cancelled)
                try takeFolder(out, writer: writer, move: true, work: work)
            } else {
                throw RecompError.notRecognised
            }
        }

        if let name = firstMissing(in: writer.folder) { throw RecompError.missing(name) }
        if cancelled() { throw PackageError.cancelled }
        let old = work.appendingPathComponent("old", isDirectory: true)
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.moveItem(at: target, to: old) }
        do {
            try fm.moveItem(at: writer.folder, to: target)
        } catch {
            if fm.fileExists(atPath: old.path) { try? fm.moveItem(at: old, to: target) }
            throw error
        }
        return .game
    }

    /// Room that stays free for the system and the game
    private static let reserve: Int64 = 500 << 20

    // MARK: The kinds of files

    private static func takeDisc(_ disc: XboxDisc, writer: Writer) throws {
        guard let program = disc.files.first(where: { $0.path == "default.xex" }) else { throw RecompError.notRecognised }
        try check { try disc.source.copy(at: program.offset, count: program.size, to: $0) }
        let wanted = disc.files.filter { $0.path != "default.xexp" }
        for name in required where !wanted.contains(where: { $0.path == name && $0.size > 0 }) { throw RecompError.missing(name) }
        try writer.begin(wanted.reduce(0) { $0 + $1.size })
        for file in wanted {
            try writer.write(file.path) { try disc.source.copy(at: file.offset, count: file.size, to: $0) }
        }
    }

    private static func takeZip(_ zip: BigZip, writer: Writer, work: URL) throws {
        let programs = zip.entries.filter { lastName($0.path) == "default.xex" }
        // The game's folder can be inside others: the one nearest to the top counts
        if let program = programs.min(by: { depth($0.path) < depth($1.path) }) {
            try check { try zip.extract(program, to: $0) }
            let root = String(program.path.dropLast("default.xex".count))
            let wanted = zip.entries.filter { $0.path.hasPrefix(root) }.map { ($0, String($0.path.dropFirst(root.count)).lowercased()) }
                .filter { isGameFile($0.1) }
            for name in required where !wanted.contains(where: { $0.1 == name && $0.0.size > 0 }) { throw RecompError.missing(name) }
            try writer.begin(wanted.reduce(0) { $0 + $1.0.size })
            for (entry, path) in wanted { try writer.write(path) { try zip.extract(entry, to: $0) } }
            return
        }
        // Disc image in the ZIP
        guard let image = zip.entries.filter({ isImage($0.path) }).max(by: { $0.size < $1.size }) else { throw RecompError.notRecognised }
        if let inside = try zip.stored(image) {   // not compressed: read it right there, without a copy
            guard let disc = try XboxDisc(inside) else { throw RecompError.notRecognised }
            return try takeDisc(disc, writer: writer)
        }
        let copy = work.appendingPathComponent("disc.iso")
        try writer.begin(image.size, factor: 2)
        try writer.write(to: copy, label: lastName(image.path)) { try zip.extract(image, to: $0) }
        try takeImage(copy, writer: writer)
    }

    private static func takeImage(_ url: URL, writer: Writer) throws {
        guard let disc = try XboxDisc(ByteSource(url)) else { throw RecompError.notRecognised }
        try takeDisc(disc, writer: writer)
        try? FileManager.default.removeItem(at: url)
    }

    /// Folder of the user (copied, on the same volume without using storage twice) or an unpacked archive (`move`)
    private static func takeFolder(_ folder: URL, writer: Writer, move: Bool, work: URL) throws {
        let fm = FileManager.default
        var files: [(url: URL, path: String, size: UInt64)] = []
        let base = folder.resolvingSymlinksInPath().path + "/"
        if let walker = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) {
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true else { continue }
                let path = url.resolvingSymlinksInPath().path
                guard path.hasPrefix(base) else { continue }
                files.append((url, String(path.dropFirst(base.count)), UInt64(values.fileSize ?? 0)))
            }
        }
        guard let program = files.filter({ lastName($0.path) == "default.xex" }).min(by: { depth($0.path) < depth($1.path) }) else {
            guard let image = files.filter({ isImage($0.path) }).max(by: { $0.size < $1.size }) else { throw RecompError.notRecognised }
            if move { return try takeImage(image.url, writer: writer) }
            guard let disc = try XboxDisc(ByteSource(image.url)) else { throw RecompError.notRecognised }
            return try takeDisc(disc, writer: writer)
        }
        let source = try ByteSource(program.url)
        try check { try source.copy(at: 0, count: source.size, to: $0) }
        let root = String(program.path.dropLast("default.xex".count))
        let wanted = files.filter { $0.path.hasPrefix(root) }.map { ($0.url, String($0.path.dropFirst(root.count)).lowercased(), $0.size) }
            .filter { isGameFile($0.1) }
        for name in required where !wanted.contains(where: { $0.1 == name && $0.2 > 0 }) { throw RecompError.missing(name) }
        try writer.begin(wanted.reduce(0) { $0 + $1.2 }, factor: move ? 0 : 1)
        for (url, path, size) in wanted {
            if move {
                try writer.place(url, path, size: size)
            } else {
                let file = try ByteSource(url)
                try writer.write(path) { try file.copy(at: 0, count: file.size, to: $0) }
            }
        }
    }

    private static func takeEngine(_ ipa: URL, work: URL) throws -> URL {
        let out = work.appendingPathComponent("engine", isDirectory: true)
        try Unzip.extract(ipa, to: out)
        let payload = out.appendingPathComponent("Payload", isDirectory: true)
        let apps = (try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? []
        guard let app = apps.first(where: { $0.pathExtension == "app" }),
              let data = try? Data(contentsOf: app.appendingPathComponent("Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              let program = info["CFBundleExecutable"] as? String,
              FileManager.default.fileExists(atPath: app.appendingPathComponent(program).path) else { throw RecompError.engineInvalid }
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        guard version.compare("1.0.4", options: .numeric) != .orderedAscending else { throw RecompError.engineVersion(version) }
        return app
    }

    // MARK: Checks

    private static func lastName(_ path: String) -> String { (path.split(separator: "/").last.map(String.init) ?? "").lowercased() }
    private static func depth(_ path: String) -> Int { path.split(separator: "/").count }
    private static func isImage(_ path: String) -> Bool { [".iso", ".xiso"].contains { lastName(path).hasSuffix($0) } }

    /// Not: the console's update, a title update (the translated program is the one of the disc), leftovers of the computer
    private static func isGameFile(_ path: String) -> Bool {
        !path.hasPrefix("$systemupdate/") && path != "default.xexp" && !["ds_store", "ini"].contains((lastName(path) as NSString).pathExtension)
            && lastName(path) != ".ds_store" && lastName(path) != "preparation.txt" && RecompPath.isSafeRelative(path)
    }

    /// Is it the program the engine was translated from? Before anything is unpacked.
    private static func check(_ read: (ByteSink) throws -> Void) throws {
        var hash = SHA256(), head = Data()
        try read { bytes in
            hash.update(bufferPointer: bytes)
            if head.count < 1 << 16 { head.append(contentsOf: bytes.prefix((1 << 16) - head.count)) }
        }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard !programs.contains(hex) else { return }
        guard head.prefix(4) == Data("XEX2".utf8) else { throw RecompError.damaged }
        throw title(head) == 0x5454_07F8 ? RecompError.otherVersion : RecompError.otherGame
    }

    /// Title ID from the head of an XEX (optional header 0x40006, big-endian)
    static func title(_ head: Data) -> UInt32? {
        func be32(_ at: Int) -> UInt32? { at + 4 <= head.count ? head.le32(at).byteSwapped : nil }
        guard let count = be32(20), count < 4096 else { return nil }
        for i in 0..<Int(count) where be32(24 + i * 8) == 0x4_0006 {
            return be32(28 + i * 8).flatMap { be32(Int($0) + 12) }
        }
        return nil
    }

    /// Writes the files and reports the progress; checks the storage before the first one.
    private final class Writer {
        let folder: URL
        private let free: Int64
        private let cancelled: () -> Bool
        private let progress: (UInt64, UInt64, String) -> Void
        private var total: UInt64 = 0, done: UInt64 = 0
        private var paths = Set<String>()

        init(folder: URL, free: Int64, cancelled: @escaping () -> Bool, progress: @escaping (UInt64, UInt64, String) -> Void) {
            self.folder = folder; self.free = free; self.cancelled = cancelled; self.progress = progress
        }

        /// `factor`: how often the size is needed on the way (disc image first unpacked, then its files)
        func begin(_ bytes: UInt64, factor: UInt64 = 1) throws {
            let needed = Int64(clamping: bytes.multipliedReportingOverflow(by: factor).partialValue)
            // The second part of an unpacked image was already counted with the first
            if total == 0, factor > 0, free < needed + reserve { throw RecompError.space(needed + reserve) }
            total += bytes
        }

        func write(_ path: String, _ read: (ByteSink) throws -> Void) throws {
            guard RecompPath.isSafeRelative(path), paths.insert(path).inserted else { throw RecompError.damaged }
            try write(to: folder.appendingPathComponent(path), label: path, read)
        }

        func write(to url: URL, label: String, _ read: (ByteSink) throws -> Void) throws {
            if cancelled() { throw PackageError.cancelled }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            try read { bytes in
                if cancelled() { throw PackageError.cancelled }
                var written = 0
                while written < bytes.count {
                    let n = Foundation.write(fd, bytes.baseAddress! + written, bytes.count - written)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    written += n
                }
                done += UInt64(bytes.count)
                progress(done, total, label)
            }
        }

        func place(_ url: URL, _ path: String, size: UInt64) throws {
            guard RecompPath.isSafeRelative(path), paths.insert(path).inserted else { throw RecompError.damaged }
            let target = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: url, to: target)
            done += size
            progress(done, total, path)
        }
    }
}
