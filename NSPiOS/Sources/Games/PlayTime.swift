import Foundation

/// Zuletzt gespielt und Spielzeit. Das Spiel läuft in LiveContainer, NSPiOS ist dann zu: das Ende einer Runde verrät die
/// letzte Änderung von log.txt (die Spiel-Shell schreibt dort laufend hinein, solange das Spiel läuft).
enum PlayTime {
    private static func startKey(_ tid: String) -> String { "playStart-\(tid)" }
    private static func totalKey(_ tid: String) -> String { "playTotal-\(tid)" }

    static func lastPlayed(_ tid: String) -> Date? {
        let start = UserDefaults.standard.double(forKey: startKey(tid))
        return start > 0 ? Date(timeIntervalSinceReferenceDate: start) : nil
    }

    /// Dauer der letzten Runde; 0, wenn sie sich nicht sicher bestimmen lässt (z. B. später direkt aus LiveContainer gestartet)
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

    /// Direkt vor dem Start: die vorige Runde fest dazuzählen, die neue beginnt jetzt.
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

    /// „vor 2 Stunden · 3 Std. 20 Min.“; nil, wenn noch nie aus NSPiOS gestartet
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
