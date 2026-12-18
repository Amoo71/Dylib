import Foundation

// Minimaler Ersatz für App-Typen, damit Sources/NCZ.swift + Crypto.swift + BinaryData.swift allein bauen (CI-Test).

func L(_ en: String, _ de: String) -> String { en }

enum PythonEngine {
    static var nativeLibraryPath: String? { ProcessInfo.processInfo.environment["NCZ_ZSTD_LIB"] }
}

enum PackageError: Error {
    case cancelled
}

final class CancelFlag: @unchecked Sendable {
    var isCancelled: Bool { false }
}
