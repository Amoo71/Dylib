import Foundation

// ncztest <folder with orig.nca, stream.ncz, block.ncz>: unpacks both NCZ files and compares them with the original NCA.
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let expected = try Data(contentsOf: dir.appendingPathComponent("orig.nca"))
var failed = false
for name in ["stream.ncz", "block.ncz"] {
    let src = dir.appendingPathComponent(name)
    let out = dir.appendingPathComponent(name + ".nca")
    let fd = open(src.path, O_RDONLY)
    precondition(fd >= 0, "open \(name)")
    let size = UInt64(try FileManager.default.attributesOfItem(atPath: src.path)[.size] as! NSNumber)
    let start = Date()
    do {
        let n = try NCZ.decode(fd: fd, offset: 0, size: size, to: out, cancel: CancelFlag()) { _, _ in }
        let got = try Data(contentsOf: out)
        if n == UInt64(expected.count) && got == expected {
            print("NCZ \(name): OK (\(n) bytes, \(String(format: "%.2f", Date().timeIntervalSince(start))) s)")
        } else {
            let diff = zip(got, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? -1
            print("NCZ \(name): MISMATCH size \(n)/\(got.count) vs \(expected.count), first difference at \(diff)")
            failed = true
        }
    } catch {
        print("NCZ \(name): ERROR \(error)")
        failed = true
    }
    close(fd)
}
exit(failed ? 1 : 0)
