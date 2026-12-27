import Foundation
import Compression

/// A file, or a stretch of one (a disc image stored uncompressed in a ZIP), read at any position without loading it.
final class ByteSource {
    private let file: OwnedFile
    private let start: UInt64
    let size: UInt64

    private final class OwnedFile {
        let fd: Int32
        init(_ fd: Int32) { self.fd = fd }
        deinit { close(fd) }
    }

    init(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw RecompError.unreadable(url.lastPathComponent) }
        file = OwnedFile(fd)
        start = 0
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw RecompError.unreadable(url.lastPathComponent) }
        size = UInt64(info.st_size)
    }

    private init(file: OwnedFile, start: UInt64, size: UInt64) {
        self.file = file
        self.start = start
        self.size = size
    }

    func part(at offset: UInt64, size count: UInt64) throws -> ByteSource {
        guard offset <= size, count <= size - offset else { throw RecompError.incomplete }
        return ByteSource(file: file, start: start + offset, size: count)
    }

    func read(at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) throws {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { throw RecompError.incomplete }
        var done = 0
        while done < count {
            let n = pread(file.fd, buffer + done, count - done, off_t(start + offset) + off_t(done))
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw RecompError.incomplete }
            done += n
        }
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= size, UInt64(count) <= size - offset else { throw RecompError.incomplete }
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try read(at: offset, into: $0.baseAddress!, count: count) }
        return data
    }
}

/// Where unpacked bytes go: false = stop (cancelled).
typealias ByteSink = (UnsafeRawBufferPointer) throws -> Void

private let chunkSize = 4 << 20

extension ByteSource {
    func copy(at offset: UInt64, count: UInt64, to sink: ByteSink) throws {
        guard offset <= size, count <= size - offset else { throw RecompError.incomplete }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        defer { buffer.deallocate() }
        var done: UInt64 = 0
        while done < count {
            let n = Int(min(UInt64(chunkSize), count - done))
            try read(at: offset + done, into: buffer, count: n)
            try sink(UnsafeRawBufferPointer(start: buffer, count: n))
            done += UInt64(n)
        }
    }
}

/// File system of an Xbox 360 disc (XDVDFS). Reads full discs and images of the game partition alone.
struct XboxDisc {
    struct File {
        let path: String
        let offset: UInt64
        let size: UInt64
    }

    let source: ByteSource
    let files: [File]

    private static let sector: UInt64 = 2048
    private static let magic = Data("MICROSOFT*XBOX*MEDIA".utf8)
    /// Start of the game partition: image of the partition alone, then the disc types XGD2, XGD3 and XGD1
    private static let partitions: [UInt64] = [0, 0xFD9_0000, 0x208_0000, 0x1830_0000]

    /// nil if it is not an Xbox disc
    init?(_ source: ByteSource) throws {
        var found: UInt64?
        for base in Self.partitions where base + 34 * Self.sector <= source.size {
            let head = try source.read(at: base + 32 * Self.sector, count: 2048)
            if head.prefix(20) == Self.magic, head.suffix(20) == Self.magic { found = base; break }
        }
        guard let base = found else { return nil }
        let root = try source.read(at: base + 32 * Self.sector + 20, count: 8)
        var list: [File] = []
        var folders = [(sector: UInt64(root.le32(0)), size: Int(root.le32(4)), path: "", depth: 0)]
        var seenFolders = Set<UInt64>()
        while let folder = folders.popLast() {
            guard folder.depth < 32, folder.size <= 32 << 20, seenFolders.insert(folder.sector).inserted else { throw RecompError.damaged }
            let table = try source.read(at: base + folder.sector * Self.sector, count: folder.size)
            var nodes = [0], seen = Set<Int>()
            while let node = nodes.popLast() {
                let at = node * 4
                guard at + 14 <= table.count, seen.insert(node).inserted else { throw RecompError.damaged }
                if table.le16(at) == 0xFFFF { continue }   // empty folder
                let length = Int(table[table.startIndex + at + 13])
                guard length > 0, at + 14 + length <= table.count else { throw RecompError.damaged }
                let name = String(decoding: table.bytes(at + 14, length), as: UTF8.self)
                guard RecompPath.isSafe(name) else { throw RecompError.damaged }
                let path = folder.path + name.lowercased()
                let start = UInt64(table.le32(at + 4)), size = UInt64(table.le32(at + 8))
                if table[table.startIndex + at + 12] & 0x10 != 0 {
                    // The console's own update, nothing of the game
                    if size > 0, path != "$systemupdate" { folders.append((start, Int(size), path + "/", folder.depth + 1)) }
                } else {
                    let offset = base + start * Self.sector
                    guard size == 0 || (offset <= source.size && size <= source.size - offset) else { throw RecompError.incomplete }
                    list.append(File(path: path, offset: size == 0 ? 0 : offset, size: size))
                }
                for child in [Int(table.le16(at)), Int(table.le16(at + 2))] where child != 0 { nodes.append(child) }
            }
        }
        self.source = source
        files = list.sorted { $0.offset < $1.offset }   // in the order on the disc
    }
}

enum RecompPath {
    /// A single file or folder name that cannot leave its folder
    static func isSafe(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    static func isSafeRelative(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isSafe(String($0)) }
    }
}

/// ZIP of any size (also ZIP64), unpacked file by file as a stream with its checksum.
struct BigZip {
    struct Entry {
        let path: String
        let method: UInt16
        let encrypted: Bool
        let crc: UInt32
        let packed: UInt64
        let size: UInt64
        fileprivate let header: UInt64
    }

    let source: ByteSource
    let entries: [Entry]

    /// nil if it is not a ZIP
    init?(_ source: ByteSource) throws {
        guard source.size >= 22 else { return nil }
        let start = try source.read(at: 0, count: 4)
        guard start.le32(0) == 0x0403_4B50 else { return nil }
        let tailSize = Int(min(source.size, 0xFFFF + 22 + 20))
        let tailAt = source.size - UInt64(tailSize)
        let tail = try source.read(at: tailAt, count: tailSize)
        guard let end = stride(from: tailSize - 22, through: 0, by: -1).first(where: { tail.le32($0) == 0x0605_4B50 }) else {
            throw RecompError.incomplete   // a ZIP whose end is missing
        }
        var count = UInt64(tail.le16(end + 10)), length = UInt64(tail.le32(end + 12)), at = UInt64(tail.le32(end + 16))
        if count == 0xFFFF || length == 0xFFFF_FFFF || at == 0xFFFF_FFFF, end >= 20, tail.le32(end - 20) == 0x0706_4B50 {
            let wide = try source.read(at: tail.le64(end - 12), count: 56)
            guard wide.le32(0) == 0x0606_4B50 else { throw RecompError.damaged }
            count = wide.le64(32); length = wide.le64(40); at = wide.le64(48)
        }
        guard length <= 256 << 20, count <= 2_000_000 else { throw RecompError.damaged }
        let table = try source.read(at: at, count: Int(length))
        var list: [Entry] = [], p = 0
        for _ in 0..<count {
            guard p + 46 <= table.count, table.le32(p) == 0x0201_4B50 else { throw RecompError.damaged }
            let nameLength = Int(table.le16(p + 28)), extraLength = Int(table.le16(p + 30))
            let next = p + 46 + nameLength + extraLength + Int(table.le16(p + 32))
            guard next <= table.count else { throw RecompError.damaged }
            var packed = UInt64(table.le32(p + 20)), size = UInt64(table.le32(p + 24)), header = UInt64(table.le32(p + 42))
            // ZIP64: the sizes that did not fit, in this order
            var x = p + 46 + nameLength
            let extraEnd = x + extraLength
            while x + 4 <= extraEnd {
                let id = table.le16(x), fieldEnd = x + 4 + Int(table.le16(x + 2))
                guard fieldEnd <= extraEnd else { break }
                if id == 1 {
                    var q = x + 4
                    func wide(_ value: inout UInt64) {
                        guard value == 0xFFFF_FFFF, q + 8 <= fieldEnd else { return }
                        value = table.le64(q); q += 8
                    }
                    wide(&size); wide(&packed); wide(&header)
                }
                x = fieldEnd
            }
            let name = String(decoding: table.bytes(p + 46, nameLength), as: UTF8.self).replacingOccurrences(of: "\\", with: "/")
            if !name.hasSuffix("/"), !name.hasPrefix("__MACOSX/") {
                list.append(Entry(path: name, method: table.le16(p + 10), encrypted: table.le16(p + 8) & 1 != 0, crc: table.le32(p + 16),
                                  packed: packed, size: size, header: header))
            }
            p = next
        }
        self.source = source
        entries = list
    }

    private func dataStart(_ entry: Entry) throws -> UInt64 {
        let head = try source.read(at: entry.header, count: 30)
        guard head.le32(0) == 0x0403_4B50 else { throw RecompError.damaged }
        return entry.header + 30 + UInt64(head.le16(26)) + UInt64(head.le16(28))
    }

    /// Uncompressed entry: can be read directly inside the ZIP
    func stored(_ entry: Entry) throws -> ByteSource? {
        guard entry.method == 0, !entry.encrypted else { return nil }
        return try source.part(at: dataStart(entry), size: entry.size)
    }

    func extract(_ entry: Entry, to sink: ByteSink) throws {
        guard !entry.encrypted else { throw RecompError.password }
        let start = try dataStart(entry)
        guard start <= source.size, entry.packed <= source.size - start else { throw RecompError.incomplete }
        var crc = CRC32(), written: UInt64 = 0
        let checked: ByteSink = { bytes in
            crc.update(bytes)
            written += UInt64(bytes.count)
            guard written <= entry.size else { throw RecompError.damaged }
            try sink(bytes)
        }
        switch entry.method {
        case 0: try source.copy(at: start, count: entry.packed, to: checked)
        case 8: try inflate(at: start, count: entry.packed, to: checked)
        default: throw RecompError.zipMethod
        }
        guard written == entry.size, crc.value == entry.crc else { throw RecompError.damaged }
    }

    private func inflate(at start: UInt64, count: UInt64, to sink: ByteSink) throws {
        let input = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { input.deallocate(); output.deallocate(); stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw RecompError.damaged }
        defer { compression_stream_destroy(stream) }
        stream.pointee.src_ptr = UnsafePointer(input)
        stream.pointee.src_size = 0
        var done: UInt64 = 0
        while true {
            if stream.pointee.src_size == 0, done < count {
                let n = Int(min(UInt64(chunkSize), count - done))
                try source.read(at: start + done, into: input, count: n)
                done += UInt64(n)
                stream.pointee.src_ptr = UnsafePointer(input)
                stream.pointee.src_size = n
            }
            stream.pointee.dst_ptr = output
            stream.pointee.dst_size = chunkSize
            let before = stream.pointee.src_size
            let status = compression_stream_process(stream, done == count ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            let produced = chunkSize - stream.pointee.dst_size
            if produced > 0 { try sink(UnsafeRawBufferPointer(start: output, count: produced)) }
            if status == COMPRESSION_STATUS_END { return }
            guard status == COMPRESSION_STATUS_OK else { throw RecompError.damaged }
            // Neither read nor written although everything was handed over: the stream has no end
            if produced == 0, stream.pointee.src_size == before, done == count { throw RecompError.damaged }
        }
    }
}

/// CRC-32 as in ZIP, eight bytes at a time.
struct CRC32 {
    private static let table: [UInt32] = {
        var t = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        for k in 1..<8 {
            for i in 0..<256 {
                let c = t[(k - 1) * 256 + i]
                t[k * 256 + i] = t[Int(c & 0xFF)] ^ (c >> 8)
            }
        }
        return t
    }()

    private var state: UInt32 = 0xFFFF_FFFF
    var value: UInt32 { ~state }

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var c = state
        Self.table.withUnsafeBufferPointer { t in
            var i = 0
            let n = bytes.count
            while i + 8 <= n {
                let v = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)) ^ UInt64(c)
                var next: UInt32 = 0, rest = v
                for k in stride(from: 1792, through: 0, by: -256) {
                    next ^= t[k + Int(rest & 0xFF)]
                    rest >>= 8
                }
                c = next
                i += 8
            }
            while i < n { c = t[Int((c ^ UInt32(bytes[i])) & 0xFF)] ^ (c >> 8); i += 1 }
        }
        state = c
    }
}
