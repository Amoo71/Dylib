import Foundation
import Darwin
import Compression

/// Compressed NCA section (since SDK 15, "CompressionInfo" in the FS header from 0x178).
///
/// On top of the (encrypted, possibly patched) data lies a bucket tree ("BKTR", 0x4000 nodes) with entries of 0x18 bytes:
///   virtual offset (u64), physical offset (u64), type (u8: 0 raw, 1 zeros, 3 LZ4 block), level (s8), 2 bytes unused,
///   physical size (u32).
/// Each entry covers the virtual range up to the next one. The table comes after the data (table offset).
///
/// Where exactly the layer sits (on top of the hash level as in Atmosphère/LibHac, RomFS from virtual 0, or on top of the
/// whole section) is decided by `NCAReader.compressed(...)`, which checks both readings: the table must be valid and
/// a RomFS header or PFS0 must be at the expected place.
final class CompressedSection: @unchecked Sendable {
    /// Where the physical bytes come from
    enum Under {
        case section(NCASection)
        case patched(PatchedSection)
    }

    struct Entry {
        let virtual: UInt64
        let physical: UInt64
        let type: UInt8
        let physicalSize: UInt32
    }

    let under: Under
    /// Start of the compressed data in `under` (physical offset 0)
    let base: UInt64
    let size: UInt64
    private let entries: [Entry]
    private let lock = NSLock()
    private var cacheIndex = -1
    private var cache = Data()

    init(under: Under, base: UInt64, tableOffset: UInt64, tableSize: UInt64, count: Int, fds: [Int32], file: Int) throws {
        self.under = under
        self.base = base
        guard count > 0, tableSize > 0, tableSize < 256 * 1024 * 1024 else { throw PackageError.corruptHeader("compression table") }
        let table = try Self.readUnder(under, fds: fds, file: file, at: base + tableOffset, count: Int(tableSize))
        var list: [Entry] = []
        let end = try PatchedSection.bucketEntries(table, entrySize: 0x18, count: count) { d, at in
            list.append(Entry(virtual: d.le64(at), physical: d.le64(at + 8), type: d[d.startIndex + at + 0x10],
                              physicalSize: d.le32(at + 0x14)))
        }
        guard let first = list.first, first.virtual == 0, end > 0 else { throw PackageError.corruptHeader("compression table") }
        for (a, b) in zip(list, list.dropFirst()) where b.virtual <= a.virtual {
            throw PackageError.corruptHeader("compression table (order)")
        }
        for e in list {
            guard [0, 1, 3].contains(e.type) else {
                throw PackageError.corruptHeader(L("unknown compression type \(e.type)", "unbekannter Kompressionstyp \(e.type)"))
            }
            guard e.type == 1 || e.physical + UInt64(e.physicalSize) <= tableOffset else {
                throw PackageError.corruptHeader("compression table (limits)")
            }
        }
        self.entries = list
        self.size = end
    }

    private static func readUnder(_ under: Under, fds: [Int32], file: Int, at position: UInt64, count: Int) throws -> Data {
        switch under {
        case .section(let section): return try section.read(fd: fds[file], at: position, count: count)
        case .patched(let patched): return try patched.read(fds: fds, at: position, count: count)
        }
    }

    private func index(of position: UInt64) -> Int {
        var lo = 0, hi = entries.count - 1, found = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if entries[mid].virtual <= position { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    /// Unpacked content of an entry (the last one is remembered: files are read in order).
    private func block(_ i: Int, fds: [Int32], file: Int) throws -> Data {
        lock.lock()
        if cacheIndex == i { let d = cache; lock.unlock(); return d }
        lock.unlock()
        let e = entries[i]
        let length = Int((i + 1 < entries.count ? entries[i + 1].virtual : size) - e.virtual)
        guard length <= 64 * 1024 * 1024 else { throw PackageError.corruptHeader("LZ4 block too large") }
        let data: Data
        do {
            let packed = try Self.readUnder(under, fds: fds, file: file, at: base + e.physical, count: Int(e.physicalSize))
            var out = Data(count: length)
            let written = out.withUnsafeMutableBytes { dst in
                packed.withUnsafeBytes { src in
                    compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, length,
                                              src.bindMemory(to: UInt8.self).baseAddress!, packed.count,
                                              nil, COMPRESSION_LZ4_RAW)
                }
            }
            guard written == length else {
                throw PackageError.corruptHeader(L("LZ4 block at \(e.virtual) does not unpack", "LZ4-Block bei \(e.virtual) lässt sich nicht entpacken"))
            }
            data = out
        }
        lock.lock()
        cacheIndex = i
        cache = data
        lock.unlock()
        return data
    }

    func read(fds: [Int32], file: Int, at position: UInt64, into out: UnsafeMutableRawPointer, count: Int) throws {
        guard position &+ UInt64(count) <= size else { throw PackageError.truncated }
        var done = 0
        while done < count {
            let v = position + UInt64(done)
            let i = index(of: v)
            let e = entries[i]
            let entryEnd = i + 1 < entries.count ? entries[i + 1].virtual : size
            let inBlock = v - e.virtual
            let chunk = Int(min(UInt64(count - done), entryEnd - v))
            guard chunk > 0 else { throw PackageError.corruptHeader("compression table (gap)") }
            switch e.type {
            case 0:   // uncompressed: read directly (can be very large, is not remembered)
                let data = try Self.readUnder(under, fds: fds, file: file, at: base + e.physical + inBlock, count: chunk)
                data.withUnsafeBytes { out.advanced(by: done).copyMemory(from: $0.baseAddress!, byteCount: chunk) }
            case 1:
                memset(out.advanced(by: done), 0, chunk)
            default:
                let data = try block(i, fds: fds, file: file)
                guard Int(inBlock) + chunk <= data.count else { throw PackageError.corruptHeader("compression table (block)") }
                data.withUnsafeBytes { out.advanced(by: done).copyMemory(from: $0.baseAddress! + Int(inBlock), byteCount: chunk) }
            }
            done += chunk
        }
    }

    func read(fds: [Int32], file: Int, at position: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try read(fds: fds, file: file, at: position, into: $0.baseAddress!, count: count) }
        return data
    }
}

extension NCAReader {
    /// Compression table according to the FS header: (offset, size, entries) or nil.
    static func compressionInfo(_ fs: Data) -> (offset: UInt64, size: UInt64, count: Int)? {
        guard fs.count >= 0x1A0, fs.le64(0x180) != 0,
              String(decoding: fs.bytes(0x188, 4), as: UTF8.self) == "BKTR" else { return nil }
        let count = Int(Int32(bitPattern: fs.le32(0x190)))
        return count > 0 ? (fs.le64(0x178), fs.le64(0x180), count) : nil
    }

    static func hasSparseLayer(_ fs: Data) -> Bool {
        guard fs.count >= 0x172 else { return false }
        return (UInt16(fs[fs.startIndex + 0x170]) | UInt16(fs[fs.startIndex + 0x171]) << 8) != 0
    }

    /// The reading of the compressed layer whose result starts with `magic` at `start`.
    /// region: offset/size of the data level (RomFS or PFS0) according to the hash info.
    /// Returns (layer, virtual start of the content).
    static func compressed(under: CompressedSection.Under, fs: Data, region: UInt64, fds: [Int32], file: Int,
                           check: (Data) -> Bool) throws -> (CompressedSection, UInt64) {
        guard let info = compressionInfo(fs) else { throw NCAError.compressedSection }
        var lastError: Error = NCAError.compressedSection
        // 1) on top of the data level (Atmosphère/LibHac): table relative to the level, content from 0
        // 2) on top of the whole section: table relative to the section, content at the level offset
        for (base, start) in [(region, UInt64(0)), (UInt64(0), region)] {
            do {
                let c = try CompressedSection(under: under, base: base, tableOffset: info.offset, tableSize: info.size,
                                              count: info.count, fds: fds, file: file)
                if start + 0x50 <= c.size, check(try c.read(fds: fds, file: file, at: start, count: 0x50)) {
                    return (c, start)
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }
}
