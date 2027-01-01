import Foundation

private func put(_ value: UInt64, at offset: Int, width: Int, in data: inout Data) {
    for i in 0..<width {
        data[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8))
    }
}

private func installRomFS(_ data: inout Data, at base: Int, name: String, fileSize: Int) {
    let nameData = Data(name.utf8)
    put(0x50, at: base, width: 8, in: &data)
    put(0x50, at: base + 24, width: 8, in: &data)
    put(0x18, at: base + 32, width: 8, in: &data)
    put(0x80, at: base + 56, width: 8, in: &data)
    put(UInt64(0x20 + nameData.count), at: base + 64, width: 8, in: &data)
    put(0x100, at: base + 72, width: 8, in: &data)

    let directory = base + 0x50
    put(UInt64(UInt32.max), at: directory + 8, width: 4, in: &data)
    put(0, at: directory + 12, width: 4, in: &data)

    let file = base + 0x80
    put(UInt64(UInt32.max), at: file + 4, width: 4, in: &data)
    put(UInt64(fileSize), at: file + 16, width: 8, in: &data)
    put(UInt64(nameData.count), at: file + 28, width: 4, in: &data)
    data.replaceSubrange((file + 0x20)..<(file + 0x20 + nameData.count), with: nameData)
    data.replaceSubrange((base + 0x100)..<(base + 0x100 + fileSize),
                         with: Data(repeating: 0xA5, count: fileSize))
}

var section = Data(repeating: 0, count: 0x2000)
installRomFS(&section, at: 0, name: "false.bin", fileSize: 8)
installRomFS(&section, at: 0x400, name: "tinykin.pak", fileSize: 0x800)

var fsHeader = Data(repeating: 0, count: 0x200)
fsHeader[3] = 3
fsHeader.replaceSubrange(8..<12, with: Data("IVFC".utf8))
put(3, at: 0x14, width: 4, in: &fsHeader)
put(0x400, at: 0x18, width: 8, in: &fsHeader)
put(0, at: 0x30, width: 8, in: &fsHeader)

let plan = try RomFSLayout.find(regions: [0x400, 0], streamSize: UInt64(section.count)) { offset, count in
    guard offset <= UInt64(section.count), UInt64(count) <= UInt64(section.count) - offset else {
        throw NSError(domain: "RomFS test", code: 1)
    }
    let start = Int(offset)
    return section.subdata(in: start..<(start + count))
}

precondition(plan.regionOffset == 0x400, "selected a false RomFS-looking hash layer")
precondition(plan.files.count == 1)
precondition(plan.files[0].components == ["tinykin.pak"])
precondition(plan.files[0].offset == 0x500)
precondition(plan.files[0].size == 0x800)
print("romfs layout selection: ok")
