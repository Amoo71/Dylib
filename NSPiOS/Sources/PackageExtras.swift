import Foundation
import Darwin

extension PackageReader {
    /// Öffnet ein Paket (NSP/XCI) samt Tickets und liefert seine NCAs mit entschlüsseltem Header.
    static func withNCAs<T>(of url: URL, keys: KeySet, _ body: (Int32, [(name: String, header: NCAHeader)]) throws -> T) throws -> T {
        let info = try inspect(url)
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw PackageError.corruptHeader(url.lastPathComponent) }
        defer { close(fd) }
        let entries = info.entries.filter { info.format == .nsp || $0.path.hasPrefix("secure/") }
        var tickets: [Data: Data] = [:]
        for entry in entries where entry.name.lowercased().hasSuffix(".tik") && entry.size <= 0x10000 {
            var data = Data(count: Int(entry.size))
            let got = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, Int(entry.size), off_t(entry.dataOffset)) }
            if got == Int(entry.size), let ticket = try? NCAReader.parseTicket(data) {
                tickets[ticket.rightsID] = ticket.encryptedTitleKey
            }
        }
        var ncas: [(name: String, header: NCAHeader)] = []
        for entry in entries where entry.name.lowercased().hasSuffix(".nca") {
            if let header = try? NCAReader.open(fd: fd, ncaOffset: entry.dataOffset, ncaSize: entry.size, keys: keys, tickets: tickets) {
                ncas.append((entry.name, header))
            }
        }
        return try body(fd, ncas)
    }

    /// Inhalts-NCAs eines DLC-Pakets (Name im Paket, Titel-ID).
    static func dataNCAs(of url: URL, keys: KeySet) -> [(name: String, titleID: UInt64)] {
        (try? withNCAs(of: url, keys: keys) { _, ncas in
            ncas.filter { $0.header.isData }.map { ($0.name, $0.header.titleID) }
        }) ?? []
    }

    /// Name (Englisch, sonst die erste vorhandene Sprache) und Symbol (JPEG) aus der Control-NCA.
    static func controlInfo(of url: URL, keys: KeySet) -> (name: String?, icon: Data?) {
        (try? withNCAs(of: url, keys: keys) { fd, ncas -> (String?, Data?) in
            guard let control = ncas.first(where: { $0.header.isControl })?.header else { return (nil, nil) }
            for (_, fs, section) in control.sections where fs[2] == 0 && !section.isPatch {
                guard let jobs = try? NCAReader.planRomFS(fd: fd, section: section, fsHeader: fs, root: "") else { continue }
                func read(_ job: CopyJob) -> Data? {
                    guard case .section(let s, let offset) = job.source, job.size < 4 << 20 else { return nil }
                    return try? s.read(fd: fd, at: offset, count: Int(job.size))
                }
                var name: String?
                if let nacp = jobs.first(where: { $0.path.lowercased().hasSuffix("control.nacp") }).flatMap(read), nacp.count >= 0x3000 {
                    for language in 0..<16 {
                        let raw = nacp.bytes(language * 0x300, 0x200).prefix { $0 != 0 }
                        if !raw.isEmpty { name = String(decoding: raw, as: UTF8.self); break }
                    }
                }
                let icons = jobs.filter { $0.path.lowercased().contains("icon_") }
                let icon = (icons.first(where: { $0.path.contains("AmericanEnglish") }) ?? icons.first).flatMap(read)
                return (name, icon)
            }
            return (nil, nil)
        }) ?? (nil, nil)
    }
}
