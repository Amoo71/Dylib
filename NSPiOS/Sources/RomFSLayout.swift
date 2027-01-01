import Foundation

struct RomFSLayoutError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
}

enum RomFSLayout {
    struct File {
        let components: [String]
        let offset: UInt64
        let size: UInt64
    }

    struct Plan {
        let regionOffset: UInt64
        let files: [File]
    }

    static func isHeader(_ data: Data) -> Bool {
        data.count >= 0x50 && data.le64(0) == 0x50 && data.le64(72) >= 0x50
    }

    static func find(
        regions: [UInt64],
        streamSize: UInt64,
        read: (UInt64, Int) throws -> Data
    ) throws -> Plan {
        var best: Plan?
        var bestBytes: UInt64 = 0
        var firstError: Error?

        for region in regions {
            do {
                guard fits(region, 0x50, within: streamSize) else { throw invalid("RomFS header outside section") }
                guard isHeader(try read(region, 0x50)) else { throw invalid("RomFS header not found") }
                let candidate = try parse(region: region, streamSize: streamSize, read: read)
                let bytes = candidate.files.reduce(UInt64(0)) { $0 + $1.size }
                // The first region is the data level according to the header: the others only count if it holds nothing
                if best == nil, region == regions.first, !candidate.files.isEmpty { return candidate }
                // Other hash levels can resemble a header; prefer the valid candidate that exposes most content.
                if best == nil || bytes > bestBytes || (bytes == bestBytes && candidate.files.count > best!.files.count) {
                    best = candidate
                    bestBytes = bytes
                }
            } catch {
                if firstError == nil { firstError = error }   // that of the data level says what is wrong
            }
        }

        if let best { return best }
        throw firstError ?? invalid("RomFS header not found at any hash layer")
    }

    private static func parse(
        region: UInt64,
        streamSize: UInt64,
        read: (UInt64, Int) throws -> Data
    ) throws -> Plan {
        let regionSize = streamSize - region
        let header = try read(region, 0x50)
        let dirMetaOffset = header.le64(24), dirMetaSize = header.le64(32)
        let fileMetaOffset = header.le64(56), fileMetaSize = header.le64(64)
        let fileDataOffset = header.le64(72)
        let tableLimit: UInt64 = 256 * 1024 * 1024
        guard dirMetaOffset >= 0x50, fileMetaOffset >= 0x50, fileDataOffset >= 0x50,
              dirMetaSize >= 0x18, dirMetaSize < tableLimit, fileMetaSize < tableLimit,
              fits(dirMetaOffset, dirMetaSize, within: regionSize),
              fits(fileMetaOffset, fileMetaSize, within: regionSize),
              fileDataOffset <= regionSize else {
            throw invalid("RomFS table offsets or sizes are invalid")
        }

        let dirs = try read(region + dirMetaOffset, Int(dirMetaSize))
        let files = try read(region + fileMetaOffset, Int(fileMetaSize))
        let none: UInt32 = 0xFFFF_FFFF

        func name(in table: Data, at offset: Int, lengthAt: Int) -> String? {
            guard offset >= 0, offset + lengthAt + 4 <= table.count else { return nil }
            let length = Int(table.le32(offset + lengthAt))
            let start = offset + lengthAt + 4
            guard length <= table.count - start else { return nil }
            return String(decoding: table.bytes(start, length), as: UTF8.self)
        }

        var result: [File] = []
        var totalFileBytes: UInt64 = 0
        var visited = Set<UInt32>()
        var stack: [(UInt32, [String])] = [(0, [])]

        while let (dirOffset, components) = stack.popLast() {
            guard visited.insert(dirOffset).inserted else { continue }
            guard UInt64(dirOffset) + 0x18 <= UInt64(dirs.count) else { throw invalid("RomFS directory entry is outside its table") }
            let d = Int(dirOffset)

            var fileOffset = dirs.le32(d + 12)
            var guardCount = 0
            while fileOffset != none {
                guard guardCount < 1_000_000, UInt64(fileOffset) + 0x20 <= UInt64(files.count) else {
                    throw invalid("RomFS file entry is outside its table")
                }
                let f = Int(fileOffset)
                let dataOffset = files.le64(f + 8), size = files.le64(f + 16)
                guard let fileName = name(in: files, at: f, lengthAt: 0x1C), !fileName.isEmpty else {
                    throw invalid("RomFS file name is invalid")
                }
                let (relativeOffset, offsetOverflow) = fileDataOffset.addingReportingOverflow(dataOffset)
                guard !offsetOverflow, fits(relativeOffset, size, within: regionSize) else {
                    throw invalid("RomFS file data is outside its section")
                }
                let (absoluteOffset, absoluteOverflow) = region.addingReportingOverflow(relativeOffset)
                let (nextTotal, totalOverflow) = totalFileBytes.addingReportingOverflow(size)
                guard !absoluteOverflow, !totalOverflow else { throw invalid("RomFS file sizes overflow") }
                result.append(File(components: components + [fileName], offset: absoluteOffset, size: size))
                totalFileBytes = nextTotal
                fileOffset = files.le32(f + 4)
                guardCount += 1
            }

            var childOffset = dirs.le32(d + 8)
            guardCount = 0
            while childOffset != none {
                guard guardCount < 1_000_000, UInt64(childOffset) + 0x18 <= UInt64(dirs.count) else {
                    throw invalid("RomFS child directory is outside its table")
                }
                let child = Int(childOffset)
                guard let dirName = name(in: dirs, at: child, lengthAt: 0x14), !dirName.isEmpty else {
                    throw invalid("RomFS directory name is invalid")
                }
                stack.append((childOffset, components + [dirName]))
                childOffset = dirs.le32(child + 4)
                guardCount += 1
            }
        }

        return Plan(regionOffset: region, files: result)
    }

    private static func fits(_ offset: UInt64, _ length: UInt64, within limit: UInt64) -> Bool {
        offset <= limit && length <= limit - offset
    }

    private static func invalid(_ reason: String) -> RomFSLayoutError {
        RomFSLayoutError(reason: reason)
    }
}
