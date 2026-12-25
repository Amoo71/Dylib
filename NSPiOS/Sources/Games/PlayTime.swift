import Foundation

/// Last played and play time. The game runs in LiveContainer while NSPiOS is closed: the last change of log.txt
/// reveals the end of a session (the game shell keeps writing to it while the game is running).
enum PlayTime {
    private static func startKey(_ tid: String) -> String { "playStart-\(tid)" }
    private static func totalKey(_ tid: String) -> String { "playTotal-\(tid)" }

    static func lastPlayed(_ tid: String) -> Date? {
        let start = UserDefaults.standard.double(forKey: startKey(tid))
        return start > 0 ? Date(timeIntervalSinceReferenceDate: start) : nil
    }

    /// Length of the last session; 0 if it cannot be determined for certain (e.g. started later directly from LiveContainer)
    private static func session(_ tid: String, documents: URL?) -> TimeInterval {
        guard let start = lastPlayed(tid), let documents,
              let end = (try? FileManager.default.attributesOfItem(atPath: documents.appendingPathComponent("log.txt").path))?[.modificationDate] as? Date
        else { return 0 }
        let length = end.timeIntervalSince(start)
        return length > 0 && length < 12 * 3600 ? length : 0
    }

    static func total(_ tid: String, documents: URL?) -> TimeInterval {
        UserDefaults.standard.double(forKey: totalKey(tid)) + session(tid, documents: documents)
    }

    /// Right before the start: add the previous session for good, the new one begins now.
    static func begin(_ tid: String, documents: URL?) {
        let sum = total(tid, documents: documents)
        UserDefaults.standard.set(sum, forKey: totalKey(tid))
        UserDefaults.standard.set(Date().timeIntervalSinceReferenceDate, forKey: startKey(tid))
    }

    static func forget(_ tid: String) {
        UserDefaults.standard.removeObject(forKey: startKey(tid))
        UserDefaults.standard.removeObject(forKey: totalKey(tid))
    }

    static var locale: Locale { Locale(identifier: L("en", "de")) }

    /// "2 hours ago · 3 hr 20 min"; nil if never started from NSPiOS
    static func line(last: Date?, total: TimeInterval) -> String? {
        guard let last else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.dateTimeStyle = .named
        var text = formatter.localizedString(for: min(last, Date()), relativeTo: Date())
        let minutes = Int(total / 60)
        if minutes >= 60 {
            text += " · \(minutes / 60) \(L("h", "Std."))" + (minutes % 60 > 0 ? " \(minutes % 60) \(L("min", "Min."))" : "")
        } else if minutes > 0 {
            text += " · \(minutes) \(L("min", "Min."))"
        }
        return text
    }
}
