import Foundation
import Darwin

/// Unpacks RAR, 7z, tar … through the system's libarchive (iOS ships it without public headers,
/// so it is loaded at run time). ZIP still goes through `Unzip`.
enum Archive {
    enum Failure: LocalizedError {
        case unavailable
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .unavailable:
                return L("This archive type can't be unpacked on this device.", "Dieser Archivtyp lässt sich auf diesem Gerät nicht entpacken.")
            case .failed(let why):
                return L("Unpacking failed: \(why)", "Entpacken fehlgeschlagen: \(why)")
            }
        }
    }

    static let extensions: Set<String> = ["rar", "7z", "tar", "gz", "tgz", "bz2", "xz", "lzh", "cab"]

    static func canOpen(_ url: URL) -> Bool { extensions.contains(url.pathExtension.lowercased()) }

    private typealias New = @convention(c) () -> OpaquePointer?
    private typealias Support = @convention(c) (OpaquePointer?) -> Int32
    private typealias OpenFile = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int) -> Int32
    private typealias NextHeader = @convention(c) (OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> Int32
    private typealias EntryPath = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?
    private typealias EntryType = @convention(c) (OpaquePointer?) -> UInt16
    private typealias ReadData = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int) -> Int
    private typealias ErrorString = @convention(c) (OpaquePointer?) -> UnsafePointer<CChar>?

    private struct API {
        let new: New, formats: Support, filters: Support, open: OpenFile, next: NextHeader
        let path: EntryPath, utf8Path: EntryPath?, type: EntryType, read: ReadData, skip: Support
        let error: ErrorString, free: Support
    }

    private static let api: API? = {
        let paths: [String] = ["/usr/lib/libarchive.2.dylib", "libarchive.2.dylib", "/usr/lib/libarchive.dylib"]
        var found: UnsafeMutableRawPointer?
        for path in paths where found == nil {
            found = dlopen(path, RTLD_NOW)
        }
        guard let handle = found else { return nil }
        func sym<T>(_ name: String, _: T.Type) -> T? {
            dlsym(handle, name).map { unsafeBitCast($0, to: T.self) }
        }
        guard let new = sym("archive_read_new", New.self),
              let formats = sym("archive_read_support_format_all", Support.self),
              let filters = sym("archive_read_support_filter_all", Support.self),
              let open = sym("archive_read_open_filename", OpenFile.self),
              let next = sym("archive_read_next_header", NextHeader.self),
              let path = sym("archive_entry_pathname", EntryPath.self),
              let type = sym("archive_entry_filetype", EntryType.self),
              let read = sym("archive_read_data", ReadData.self),
              let skip = sym("archive_read_data_skip", Support.self),
              let error = sym("archive_error_string", ErrorString.self),
              let free = sym("archive_read_free", Support.self) else { return nil }
        return API(new: new, formats: formats, filters: filters, open: open, next: next, path: path,
                   utf8Path: sym("archive_entry_pathname_utf8", EntryPath.self), type: type, read: read, skip: skip,
                   error: error, free: free)
    }()

    static var isAvailable: Bool { api != nil }

    /// Unpacks all regular files to `destination` (paths stay inside it: no "..", no absolute paths).
    static func extract(_ source: URL, to destination: URL, cancelled: () -> Bool = { false }) throws {
        guard let api else { throw Failure.unavailable }
        guard let a = api.new() else { throw Failure.unavailable }
        defer { _ = api.free(a) }
        _ = api.formats(a)
        _ = api.filters(a)
        func why() -> String { api.error(a).map { String(cString: $0) } ?? "?" }
        guard api.open(a, source.path, 1 << 16) == 0 else { throw Failure.failed(why()) }

        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let root = destination.standardizedFileURL.path
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
        defer { buffer.deallocate() }
        var count = 0
        while true {
            var entry: OpaquePointer?
            let status = api.next(a, &entry)
            if status == 1 { break }                       // ARCHIVE_EOF
            guard status == 0 || status == -20, let entry else { throw Failure.failed(why()) }   // OK / WARN
            let raw = (api.utf8Path?(entry) ?? api.path(entry)).map { String(cString: $0) } ?? ""
            let parts = raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            let isFile = api.type(entry) & 0o170000 == 0o100000
            guard isFile, !parts.isEmpty, !parts.contains(where: { $0 == "__MACOSX" }) else {
                _ = api.skip(a)
                continue
            }
            let target = URL(fileURLWithPath: root).appendingPathComponent(parts.joined(separator: "/"))
            guard target.standardizedFileURL.path.hasPrefix(root + "/") else { _ = api.skip(a); continue }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(target.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { throw Failure.failed(String(cString: strerror(errno))) }
            defer { close(fd) }
            while true {
                if cancelled() { throw PackageError.cancelled }
                let n = api.read(a, buffer, 1 << 16)
                if n == 0 { break }
                guard n > 0 else { throw Failure.failed(why()) }
                var written = 0
                while written < n {
                    let w = write(fd, buffer + written, n - written)
                    guard w > 0 else { throw Failure.failed(String(cString: strerror(errno))) }
                    written += w
                }
            }
            count += 1
        }
        guard count > 0 else { throw Failure.failed(L("archive is empty", "Archiv ist leer")) }
    }
}
