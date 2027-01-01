import Foundation
import Darwin

/// Sparse NCA section: a base game from which everything was left out that its update replaces anyway.
///
/// The section header gives the full (virtual) size, often more than the whole NCA file has. A bucket tree ("BKTR", entries as
/// in an update's indirect table: virtual offset, physical offset, 0 = stored / 1 = left out) says where the rest lies.
/// The counter of the data follows the virtual position, that of the table the real one with a generation of its own.
/// On its own such a base game is not complete; together with the update it is (PatchedSection reads through this).
final class SparseLayer: Sendable {
    private struct Entry {
        let virtual: UInt64
        let physical: UInt64
        let stored: Bool
    }

    private let entries: [Entry]
    /// Start of the stored data inside the NCA
    private let physicalStart: UInt64
    private let physicalSize: UInt64

    /// SparseInfo in the FS header: 0x148 table offset, size, header[0x10]; 0x168 physical offset; 0x170 generation (0 = not sparse)
    init(fd: Int32, ncaOffset: UInt64, ncaSize: UInt64, fsHeader fs: Data, key: Data, counterHigh: [UInt8]) throws {
        let tableOffset = fs.le64(0x148), tableSize = fs.le64(0x150)
        physicalStart = fs.le64(0x168)
        physicalSize = tableOffset
        let count = Int(Int32(bitPattern: fs.le32(0x160)))
        guard count > 0 else { entries = []; return }   // everything left out
        guard String(decoding: fs.bytes(0x158, 4), as: UTF8.self) == "BKTR", tableSize > 0, tableSize < 256 * 1024 * 1024 else {
            throw PackageError.corruptHeader("sparse table")
        }
        let (tableStart, overflow) = physicalStart.addingReportingOverflow(tableOffset)
        guard !overflow, tableStart <= ncaSize, tableSize <= ncaSize - tableStart else { throw PackageError.truncated }

        // The table's counter has the sparse generation in its upper half (big endian) instead of the section's
        let generation = fs.le16(0x170)
        var high = counterHigh
        high[4] = UInt8(generation >> 8)
        high[5] = UInt8(generation & 0xFF)
        high[6] = 0
        high[7] = 0
        let meta = NCASection(ncaOffset: ncaOffset, offset: tableStart, size: tableSize, encrypted: true, key: key, counterHigh: high)
        var list: [Entry] = []
        _ = try PatchedSection.bucketEntries(try meta.read(fd: fd, at: 0, count: Int(tableSize)), entrySize: 0x14, count: count) { d, at in
            list.append(Entry(virtual: d.le64(at), physical: d.le64(at + 8), stored: d.le32(at + 16) == 0))
        }
        for (a, b) in zip(list, list.dropFirst()) where b.virtual <= a.virtual {
            throw PackageError.corruptHeader("sparse table (order)")
        }
        entries = list
    }

    private func index(of position: UInt64) -> Int? {
        var lo = 0, hi = entries.count - 1
        var found: Int?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if entries[mid].virtual <= position { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    /// Decrypted bytes from a position inside the (virtual) section. The caller has checked the limits.
    func read(_ section: NCASection, fd: Int32, at position: UInt64, count: Int) throws -> Data {
        var out = Data(capacity: count)
        while out.count < count {
            let v = position + UInt64(out.count)
            guard let i = index(of: v), entries[i].stored else { throw NCAError.sparseHole }
            let end = i + 1 < entries.count ? entries[i + 1].virtual : section.size
            guard end > v else { throw PackageError.corruptHeader("sparse table (gap)") }
            let chunk = Int(min(UInt64(count - out.count), end - v))
            let (physical, overflow) = entries[i].physical.addingReportingOverflow(v - entries[i].virtual)
            guard !overflow, physical <= physicalSize, UInt64(chunk) <= physicalSize - physical else { throw PackageError.truncated }

            // Counter by the virtual position: bytes in front of a block boundary are only filled up
            let absolute = section.offset + v
            let delta = Int(absolute & 15)
            var buffer = Data(count: delta + chunk)
            let got = buffer.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress! + delta, chunk, off_t(section.ncaOffset + physicalStart + physical))
            }
            guard got == chunk else { throw PackageError.truncated }
            if section.encrypted {
                buffer = try AESCTR(key: section.key, iv: section.iv(atNCAOffset: absolute - UInt64(delta))).process(buffer)
            }
            out.append(buffer.bytes(delta, chunk))
        }
        return out
    }
}

extension PackageReader {
    /// Title IDs of the games in a package that only work together with their update (sparse). Reads only the NCA headers:
    /// needs just header_key, also for NCZ (the header is unchanged there).
    static func titlesNeedingUpdate(_ url: URL, keys: KeySet) -> Set<UInt64> {
        guard let headerKey = keys.headerKey, let info = try? inspect(url) else { return [] }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var result = Set<UInt64>()
        for entry in info.entries where (info.format == .nsp || entry.path.hasPrefix("secure/")) && entry.size >= 0xC00
            && ["nca", "ncz"].contains((entry.name as NSString).pathExtension.lowercased()) {
            var raw = Data(count: 0xC00)
            let got = raw.withUnsafeMutableBytes { pread(fd, $0.baseAddress, 0xC00, off_t(entry.dataOffset)) }
            guard got == 0xC00, let header = try? AES.xtsDecryptNintendo(raw, key: headerKey),
                  header.bytes(0x200, 4) == Data("NCA3".utf8), header[0x205] == 0 else { continue }
            let used = (0..<4).filter { header.le32(0x240 + $0 * 0x10 + 4) > header.le32(0x240 + $0 * 0x10) }
            if used.contains(where: { NCAReader.hasSparseLayer(header.bytes(0x400 + $0 * 0x200, 0x200)) }) {
                result.insert(header.le64(0x210) & ~0x800)
            }
        }
        return result
    }
}
