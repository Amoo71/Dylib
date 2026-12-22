import Foundation
import Darwin

/// NCZ (aus NSZ/XCZ, Format von nsz): die NCA mit zstd komprimiert. Aufbau:
///   0x0000–0x4000  NCA-Header, unverändert (verschlüsselt)
///   0x4000         "NCZSECTN", Anzahl (u64), je Section 0x40: Offset, Größe, Krypto-Typ, frei (je u64), Schlüssel[16], Zähler[16]
///   danach         optional "NCZBLOCK": Version, Typ, frei, Block-Exponent (je u8), Blockzahl (u32), entpackte Größe (u64),
///                  komprimierte Blockgrößen (u32 je Block) – sonst ein zstd-Strom
///   Daten          der entschlüsselte NCA-Inhalt ab 0x4000
/// Zurück zur Original-NCA (wie `nsz -D`): entpacken und die Sections mit Krypto-Typ 3/4 wieder mit AES-CTR verschlüsseln
/// (Zähler = erste 8 Byte des Section-Zählers + Offset/16). Danach läuft alles wie bei einer normalen NCA.
enum NCZ {
    enum Failure: LocalizedError {
        case unavailable
        case corrupt(String)
        var errorDescription: String? {
            switch self {
            case .unavailable: return L("zstd is missing from this build.", "zstd fehlt in diesem Build.")
            case .corrupt(let why): return L("NCZ damaged: \(why)", "NCZ beschädigt: \(why)")
            }
        }
    }

    struct Section {
        let offset: UInt64
        let size: UInt64
        let cryptoType: UInt64
        let key: Data
        let counter: [UInt8]
    }

    private struct ZIn { var src: UnsafeRawPointer?; var size: Int; var pos: Int }
    private struct ZOut { var dst: UnsafeMutableRawPointer?; var size: Int; var pos: Int }

    private typealias CreateDCtx = @convention(c) () -> OpaquePointer?
    private typealias FreeDCtx = @convention(c) (OpaquePointer?) -> Int
    private typealias DecompressStream = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Int
    private typealias DecompressDCtx = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int, UnsafeRawPointer?, Int) -> Int
    private typealias IsError = @convention(c) (Int) -> UInt32
    private typealias ErrorName = @convention(c) (Int) -> UnsafePointer<CChar>?

    private struct API {
        let create: CreateDCtx, free: FreeDCtx, stream: DecompressStream, block: DecompressDCtx
        let isError: IsError, errorName: ErrorName
    }

    private static let api: API? = {
        guard let path = PythonEngine.nativeLibraryPath, let lib = dlopen(path, RTLD_NOW) else { return nil }
        func sym<T>(_ name: String, _: T.Type) -> T? { dlsym(lib, name).map { unsafeBitCast($0, to: T.self) } }
        guard let create = sym("ZSTD_createDCtx", CreateDCtx.self), let free = sym("ZSTD_freeDCtx", FreeDCtx.self),
              let stream = sym("ZSTD_decompressStream", DecompressStream.self),
              let block = sym("ZSTD_decompressDCtx", DecompressDCtx.self),
              let isError = sym("ZSTD_isError", IsError.self), let errorName = sym("ZSTD_getErrorName", ErrorName.self)
        else { return nil }
        return API(create: create, free: free, stream: stream, block: block, isError: isError, errorName: errorName)
    }()

    static func isNCZ(_ name: String) -> Bool { name.lowercased().hasSuffix(".ncz") }

    private static func zstdError(_ api: API, _ code: Int) -> Failure {
        .corrupt(api.errorName(code).map { String(cString: $0) } ?? "zstd")
    }

    private static func readExactly(_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
        var got = 0
        while got < count {
            let n = pread(fd, buffer + got, count - got, off_t(offset + UInt64(got)))
            if n < 0 { if errno == EINTR { continue }; throw Failure.corrupt(String(cString: strerror(errno))) }
            if n == 0 { throw Failure.corrupt(L("file ends early", "Datei endet zu früh")) }
            got += n
        }
    }

    private static func read(_ fd: Int32, _ offset: UInt64, _ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { try readExactly(fd, $0.baseAddress!, count, offset) }
        return data
    }

    /// Schreibt den entpackten Inhalt ab `ncaOffset` – Teile in verschlüsselten Sections werden wieder verschlüsselt.
    private static func emit(_ data: UnsafeRawPointer, _ count: Int, at ncaOffset: UInt64, sections: [Section],
                             scratch: UnsafeMutableRawPointer, scratchOut: UnsafeMutableRawPointer, to out: Int32) throws {
        // scratch: count + 16 Bytes
        memcpy(scratch + 16, data, count)
        var cursor = ncaOffset
        let end = ncaOffset + UInt64(count)
        // Abschnitte in Reihenfolge: verschlüsselte Bereiche verschlüsseln, den Rest so schreiben
        var pieces: [(start: UInt64, end: UInt64, section: Section?)] = []
        // sections: nach Offset sortiert, nur Krypto-Typ 3/4 (decode) – die erste, die hier hineinreicht, per Binärsuche
        var lo = 0, hi = sections.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if sections[mid].offset + sections[mid].size <= ncaOffset { lo = mid + 1 } else { hi = mid }
        }
        var i = lo
        while i < sections.count, sections[i].offset < end {
            let s = sections[i]
            if s.offset + s.size > ncaOffset { pieces.append((max(s.offset, ncaOffset), min(s.offset + s.size, end), s)) }
            i += 1
        }
        pieces.sort { $0.start < $1.start }
        var ranges: [(start: UInt64, end: UInt64, section: Section?)] = []
        for p in pieces {
            if p.start > cursor { ranges.append((cursor, p.start, nil)) }
            if p.start >= cursor { ranges.append(p); cursor = p.end }
        }
        if cursor < end { ranges.append((cursor, end, nil)) }

        for r in ranges {
            let n = Int(r.end - r.start)
            let local = Int(r.start - ncaOffset)
            var source = UnsafeRawPointer(scratch + 16 + local)
            if let s = r.section {
                // CTR ab der 16-Byte-Grenze davor; die Bytes davor sind beliebig (CTR verschlüsselt jedes Byte für sich)
                let aligned = r.start & ~UInt64(15)
                let skip = Int(r.start - aligned)
                var iv = Array(s.counter.prefix(8))
                let block = aligned >> 4
                for shift in stride(from: 56, through: 0, by: -8) { iv.append(UInt8(truncatingIfNeeded: block >> UInt64(shift))) }
                let ctr = try AESCTR(key: s.key, iv: iv)
                try ctr.process(scratch + 16 + local - skip, scratchOut, count: n + skip)
                source = UnsafeRawPointer(scratchOut + skip)
            }
            var written = 0
            while written < n {
                let w = pwrite(out, source + written, n - written, off_t(r.start + UInt64(written)))
                if w < 0 { if errno == EINTR { continue }; throw Failure.corrupt(String(cString: strerror(errno))) }
                written += w
            }
        }
    }

    /// NCZ (`size` Bytes ab `offset` in `fd`) → Original-NCA nach `output`. Gibt die Größe der NCA zurück.
    static func decode(fd: Int32, offset: UInt64, size: UInt64, to output: URL, cancel: CancelFlag,
                       progress: (_ done: UInt64, _ total: UInt64) -> Void) throws -> UInt64 {
        guard let api else { throw Failure.unavailable }
        guard size > 0x4010 else { throw Failure.corrupt(L("too small", "zu klein")) }

        let header = try read(fd, offset + 0x4000, 16)
        guard header.prefix(8) == Data("NCZSECTN".utf8) else { throw Failure.corrupt("NCZSECTN") }
        let count = header.le64(8)
        // nsz teilt Update-Sections (BKTR) in viele Teilstücke mit eigenem Zähler – daher keine kleine Obergrenze
        guard count <= 1 << 20, 0x4010 + count * 0x40 <= size else {
            throw Failure.corrupt(L("section table (\(count) entries)", "Section-Tabelle (\(count) Einträge)"))
        }
        let table = count > 0 ? try read(fd, offset + 0x4010, Int(count) * 0x40) : Data()
        var sections: [Section] = []
        for i in 0..<Int(count) {
            let b = i * 0x40
            sections.append(Section(offset: table.le64(b), size: table.le64(b + 8), cryptoType: table.le64(b + 16),
                                    key: table.subdata(in: b + 0x20..<b + 0x30), counter: Array(table[b + 0x30..<b + 0x40])))
        }
        sections = sections.filter { ($0.cryptoType == 3 || $0.cryptoType == 4) && $0.size > 0 }.sorted { $0.offset < $1.offset }
        var dataStart = offset + 0x4010 + count * 0x40
        let end = offset + size

        let out = open(output.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard out >= 0 else { throw Failure.corrupt(String(cString: strerror(errno))) }
        defer { close(out) }
        // NCA-Header unverändert übernehmen
        let head = try read(fd, offset, 0x4000)
        try head.withUnsafeBytes { p in
            guard pwrite(out, p.baseAddress, 0x4000, 0) == 0x4000 else { throw Failure.corrupt(String(cString: strerror(errno))) }
        }

        // Block-Modus?
        var blockInfo: (exponent: Int, sizes: [UInt32], decompressed: UInt64)?
        if dataStart + 24 <= end {
            let b = try read(fd, dataStart, 24)
            if b.prefix(8) == Data("NCZBLOCK".utf8) {
                let exponent = Int(b[b.startIndex + 11])
                let blocks = Int(b.le32(12))
                let decompressed = b.le64(16)
                guard (14...26).contains(exponent), blocks > 0, blocks < 1 << 26 else { throw Failure.corrupt("NCZBLOCK") }
                let list = try read(fd, dataStart + 24, blocks * 4)
                blockInfo = (exponent, (0..<blocks).map { list.le32($0 * 4) }, decompressed)
                dataStart += 24 + UInt64(blocks) * 4
            }
        }

        if let blockInfo {
            let total = 0x4000 + blockInfo.decompressed
            guard ftruncate(out, off_t(total)) == 0 else { throw Failure.corrupt(String(cString: strerror(errno))) }
            try decodeBlocks(api: api, fd: fd, dataStart: dataStart, end: end, blockInfo: blockInfo, sections: sections,
                             out: out, cancel: cancel, progress: progress)
            return total
        }
        return try decodeStream(api: api, fd: fd, dataStart: dataStart, end: end, sections: sections, out: out,
                                cancel: cancel, progress: progress)
    }

    private static func decodeStream(api: API, fd: Int32, dataStart: UInt64, end: UInt64, sections: [Section], out: Int32,
                                     cancel: CancelFlag, progress: (_ done: UInt64, _ total: UInt64) -> Void) throws -> UInt64 {
        guard let ctx = api.create() else { throw Failure.unavailable }
        defer { _ = api.free(ctx) }
        // Entpacken geht nur der Reihe nach, Verschlüsseln und Schreiben nicht: ein Kern füllt Puffer, die übrigen geben sie
        // aus (jeder an seine Stelle in der Datei). Früher machte ein Kern alles nacheinander.
        let inSize = 4 << 20, outSize = 4 << 20, slots = 5
        let input = UnsafeMutableRawPointer.allocate(byteCount: inSize, alignment: 64)
        let buffers = (0..<slots).map { _ in UnsafeMutableRawPointer.allocate(byteCount: outSize, alignment: 64) }
        let scratches = (0..<slots).map { _ in UnsafeMutableRawPointer.allocate(byteCount: 2 * (outSize + 64), alignment: 64) }
        let queue = DispatchQueue(label: "nspios.ncz", qos: .userInitiated, attributes: .concurrent)
        let writing = DispatchGroup()
        let available = DispatchSemaphore(value: slots)
        let lock = NSLock()
        var unused = Array(0..<slots)
        var failure: Error?
        defer {
            writing.wait()   // erst freigeben, wenn niemand mehr daraus schreibt
            input.deallocate(); buffers.forEach { $0.deallocate() }; scratches.forEach { $0.deallocate() }
            for _ in unused.count..<slots { available.signal() }   // eine Semaphore unter ihrem Startwert freizugeben, stürzt ab
        }
        func take() -> Int {
            available.wait()
            lock.lock(); defer { lock.unlock() }
            return unused.removeLast()
        }
        func write(_ slot: Int, _ count: Int, at position: UInt64) {
            queue.async(group: writing) {
                do {
                    try emit(buffers[slot], count, at: position, sections: sections, scratch: scratches[slot],
                             scratchOut: scratches[slot] + outSize + 64, to: out)
                } catch {
                    lock.lock(); if failure == nil { failure = error }; lock.unlock()
                }
                lock.lock(); unused.append(slot); lock.unlock()
                available.signal()
            }
        }
        func check() throws {
            lock.lock(); defer { lock.unlock() }
            if let failure { throw failure }
        }

        var readPos = dataStart
        var ncaPos: UInt64 = 0x4000
        var lastResult = 0
        var slot = take(), filled = 0
        let compressedTotal = end - dataStart
        while readPos < end {
            if cancel.isCancelled { throw PackageError.cancelled }
            try check()
            let n = Int(min(UInt64(inSize), end - readPos))
            try readExactly(fd, input, n, readPos)
            readPos += UInt64(n)
            var zin = ZIn(src: UnsafeRawPointer(input), size: n, pos: 0)
            while true {
                var zout = ZOut(dst: buffers[slot], size: outSize, pos: filled)
                lastResult = withUnsafeMutablePointer(to: &zout) { o in
                    withUnsafeMutablePointer(to: &zin) { i in api.stream(ctx, UnsafeMutableRawPointer(o), UnsafeMutableRawPointer(i)) }
                }
                if api.isError(lastResult) != 0 { throw zstdError(api, lastResult) }
                filled = zout.pos
                let full = filled == outSize
                if full {
                    write(slot, filled, at: ncaPos)
                    ncaPos += UInt64(filled)
                    slot = take(); filled = 0
                }
                // weiter, solange Eingabe übrig ist oder der Ausgabepuffer voll war (dann kann noch mehr kommen). Ist der Strom
                // schon zu Ende (0), nicht noch einmal fragen: zstd erwartete dann einen neuen und meldete „nicht fertig“
                if zin.pos >= zin.size && (!full || lastResult == 0) { break }
            }
            progress(readPos - dataStart, compressedTotal)
        }
        if filled > 0 {
            write(slot, filled, at: ncaPos)
            ncaPos += UInt64(filled)
        }
        writing.wait()
        try check()
        guard lastResult == 0 else { throw Failure.corrupt(L("zstd stream ends early", "zstd-Strom endet zu früh")) }
        return ncaPos
    }

    private static func decodeBlocks(api: API, fd: Int32, dataStart: UInt64, end: UInt64,
                                     blockInfo: (exponent: Int, sizes: [UInt32], decompressed: UInt64), sections: [Section],
                                     out: Int32, cancel: CancelFlag, progress: (_ done: UInt64, _ total: UInt64) -> Void) throws {
        let blockSize = 1 << blockInfo.exponent
        let sizes = blockInfo.sizes
        var offsets = [UInt64](repeating: 0, count: sizes.count)
        var position = dataStart
        for i in 0..<sizes.count { offsets[i] = position; position += UInt64(sizes[i]) }
        guard position <= end else { throw Failure.corrupt(L("block table", "Block-Tabelle")) }
        // Kaputte Datei: mehr Blöcke als Daten – sonst Unterlauf (Absturz) beim letzten Block
        guard UInt64(sizes.count - 1) * UInt64(blockSize) < blockInfo.decompressed else { throw Failure.corrupt(L("block table", "Block-Tabelle")) }

        let lock = NSLock()
        var next = 0
        var done: UInt64 = 0
        var failure: Error?
        let workers = max(2, min(ProcessInfo.processInfo.activeProcessorCount, 6))
        // Mehrere Blöcke je Auftrag (bis ~8 MB), damit kleine Blöcke nicht nur aus Verwaltung bestehen
        let perTask = max(1, (8 << 20) / blockSize)
        let tasks = (sizes.count + perTask - 1) / perTask

        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            guard let ctx = api.create() else {
                lock.lock(); if failure == nil { failure = Failure.unavailable }; lock.unlock(); return
            }
            defer { _ = api.free(ctx) }
            let input = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 64)
            let output = UnsafeMutableRawPointer.allocate(byteCount: blockSize, alignment: 64)
            let scratch = UnsafeMutableRawPointer.allocate(byteCount: blockSize + 32, alignment: 64)
            let scratchOut = UnsafeMutableRawPointer.allocate(byteCount: blockSize + 32, alignment: 64)
            defer { input.deallocate(); output.deallocate(); scratch.deallocate(); scratchOut.deallocate() }
            while true {
                lock.lock()
                if failure != nil || next >= tasks || cancel.isCancelled {
                    if failure == nil, cancel.isCancelled { failure = PackageError.cancelled }
                    lock.unlock(); return
                }
                let task = next
                next += 1
                lock.unlock()
                do {
                    var bytes: UInt64 = 0
                    for i in task * perTask..<min((task + 1) * perTask, sizes.count) {
                        let start = UInt64(i) * UInt64(blockSize)
                        let want = Int(min(UInt64(blockSize), blockInfo.decompressed - start))
                        let stored = Int(sizes[i])
                        guard stored <= blockSize else { throw Failure.corrupt(L("block size", "Blockgröße")) }
                        let data: UnsafeMutableRawPointer
                        if stored < want {
                            try readExactly(fd, input, stored, offsets[i])
                            let got = api.block(ctx, output, want, UnsafeRawPointer(input), stored)
                            if api.isError(got) != 0 { throw zstdError(api, got) }
                            guard got == want else { throw Failure.corrupt(L("block \(i) size", "Block \(i) Größe")) }
                            data = output
                        } else {
                            try readExactly(fd, input, want, offsets[i])   // unkomprimiert gespeichert
                            data = input
                        }
                        try emit(data, want, at: 0x4000 + start, sections: sections, scratch: scratch, scratchOut: scratchOut, to: out)
                        bytes += UInt64(stored)
                    }
                    lock.lock()
                    done += bytes
                    progress(done, end - dataStart)
                    lock.unlock()
                } catch {
                    lock.lock(); if failure == nil { failure = error }; lock.unlock()
                    return
                }
            }
        }
        if let failure { throw failure }
    }
}
