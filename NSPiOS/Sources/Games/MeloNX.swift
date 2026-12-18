import Foundation
import UIKit

/// MeloNX (Ryujinx für iOS) als zweiter Weg neben nxnative: spielt jedes Spiel direkt aus dem NSP/XCI, ohne Profil.
///
/// NSPiOS lädt die offizielle MeloNX-IPA (git.ryujinx.app/projects/MeloNX), legt sie in LiveContainer ab (mit JIT),
/// übernimmt deine prod.keys und verlinkt Spiele, Updates, DLC und Mods in MeloNX' Ordner:
///   Documents/roms/…                       Spiele (NSP/XCI)
///   Documents/system/prod.keys             Keys
///   Documents/updates/<ID>/…, games/<ID>/updates.json
///   Documents/dlc/<ID>/…,     games/<ID>/dlc.json
///   Documents/mods/contents/<ID>/<Mod>/{romfs,exefs,cheats}
/// Gestartet wird über LiveContainer mit `melonx://game?id=<ID>`.
@MainActor
final class MeloNX: ObservableObject {
    static let shared = MeloNX()

    static let version = "2.6"
    // Direkter Anhang-Link: der normale Release-Link führt durch einen Anti-Bot-Check (HTML statt IPA)
    static let ipaURL = URL(string: "https://git.ryujinx.app/attachments/5e736585-3ce4-40f1-a746-a3d6b5913144")!
    static let ipaSHA256 = "27e57f50aba01623f66436442db68bfc0ae975e1f123a1e87ba20cf1eb9cf3b3"
    static let bundleName = "MeloNX.app"
    private static let installedVersionKey = "meloNXInstalledVersion"

    @Published private(set) var busy: String?
    @Published var errorMessage: String?

    var installedApp: URL? {
        guard let apps = LiveContainer.applicationsDir else { return nil }
        let url = apps.appendingPathComponent(Self.bundleName, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    var isInstalled: Bool { installedApp != nil }
    var installedVersion: String? { isInstalled ? UserDefaults.standard.string(forKey: Self.installedVersionKey) : nil }
    var needsUpdate: Bool { isInstalled && installedVersion != Self.version }

    /// Hat LiveContainer MeloNX schon einmal signiert (erster Start aus der LiveContainer-Liste)?
    var isPrepared: Bool {
        guard let app = installedApp, let info = GameLibrary.readPlist(app.appendingPathComponent("LCAppInfo.plist")) else { return false }
        return info["LCPatchRevision"] != nil
    }

    var documents: URL? {
        guard let app = installedApp, let root = LiveContainer.dataRoot,
              let info = GameLibrary.readPlist(app.appendingPathComponent("LCAppInfo.plist")),
              let uuid = info["LCDataUUID"] as? String, !uuid.isEmpty else { return nil }
        return root.appendingPathComponent(uuid, isDirectory: true).appendingPathComponent("Documents", isDirectory: true)
    }

    // MARK: - Installieren

    func install() async {
        guard let apps = LiveContainer.applicationsDir else {
            errorMessage = L("Installing needs LiveContainer.", "Zum Installieren wird LiveContainer benötigt.")
            return
        }
        busy = L("Downloading MeloNX \(Self.version) …", "Lade MeloNX \(Self.version) …")
        defer { busy = nil }
        do {
            let (temp, response) = try await URLSession.shared.download(from: Self.ipaURL)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw GameBuilderError.shellDownload("HTTP \(http.statusCode)")
            }
            guard (try? GameBuilder.sha256(of: temp)) == Self.ipaSHA256 else {
                try? FileManager.default.removeItem(at: temp)
                throw GameBuilderError.pack(L("The download is not the MeloNX \(Self.version) IPA (the server may have shown a check page). Try again later.",
                                              "Der Download ist nicht die MeloNX-\(Self.version)-IPA (der Server zeigte evtl. eine Prüfseite). Versuche es später erneut."))
            }
            busy = L("Installing MeloNX …", "Installiere MeloNX …")
            let previous = installedApp.flatMap { GameLibrary.readPlist($0.appendingPathComponent("LCAppInfo.plist")) }
            try await Task.detached(priority: .userInitiated) {
                try Self.installIPA(temp, into: apps, previous: previous)
            }.value
            try? FileManager.default.removeItem(at: temp)
            UserDefaults.standard.set(Self.version, forKey: Self.installedVersionKey)
            syncKeys()
            objectWillChange.send()
        } catch {
            errorMessage = L("MeloNX could not be installed: ", "MeloNX ließ sich nicht installieren: ") + error.localizedDescription
        }
    }

    nonisolated private static func installIPA(_ ipa: URL, into apps: URL, previous: [String: Any]?) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("melonx-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try Unzip.extract(ipa, to: work)
        let payload = work.appendingPathComponent("Payload", isDirectory: true)
        guard let app = try fm.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else {
            throw GameBuilderError.pack(L("The MeloNX download holds no app.", "Der MeloNX-Download enthält keine App."))
        }

        // LiveContainer-Infos: eigener Datencontainer, JIT nötig; die Signatur-Marker fallen weg (neue Binärdatei)
        var info = previous ?? [:]
        for key in ["LCPatchRevision", "LCJITLessSignID", "LCExpirationDate", "LCTeamId"] { info.removeValue(forKey: key) }
        let uuid = (info["LCDataUUID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString
        info["LCDataUUID"] = uuid
        var containers = info["LCContainers"] as? [[String: Any]] ?? []
        if !containers.contains(where: { ($0["folderName"] as? String) == uuid }) {
            containers.insert(["folderName": uuid, "name": "MeloNX"], at: 0)
        }
        info["LCContainers"] = containers
        info["isJITNeeded"] = true
        try GameLibrary.writePlist(info, to: app.appendingPathComponent("LCAppInfo.plist"))

        if let dataRoot = LiveContainer.dataRoot {
            let container = dataRoot.appendingPathComponent(uuid, isDirectory: true)
            try fm.createDirectory(at: container.appendingPathComponent("Documents"), withIntermediateDirectories: true)
            let infoURL = container.appendingPathComponent("LCContainerInfo.plist")
            if !fm.fileExists(atPath: infoURL.path) {
                let bundleID = GameLibrary.readPlist(app.appendingPathComponent("Info.plist"))?["CFBundleIdentifier"] as? String
                try GameLibrary.writePlist([
                    "appIdentifier": bundleID ?? "com.stossy11.MeloNX",
                    "name": "MeloNX",
                    "keychainGroupId": 0,
                    "isolateAppGroup": false,
                    "spoofIdentifierForVendor": false,
                ], to: infoURL)
            }
        }

        let target = apps.appendingPathComponent(bundleName, isDirectory: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        try fm.moveItem(at: app, to: target)
    }

    /// prod.keys nach Documents/system (MeloNX liest sie beim Start).
    func syncKeys() {
        guard let docs = documents, FileManager.default.fileExists(atPath: KeyStore.url.path) else { return }
        let system = docs.appendingPathComponent("system", isDirectory: true)
        try? FileManager.default.createDirectory(at: system, withIntermediateDirectories: true)
        let target = system.appendingPathComponent("prod.keys")
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.copyItem(at: KeyStore.url, to: target)
    }

    // MARK: - Spiele, Updates, DLC

    /// Datei in MeloNX' Ordner verlinken (Hardlink: kein zusätzlicher Speicher; sonst Kopie).
    nonisolated static func place(_ source: URL, at target: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
        do {
            try fm.linkItem(at: source, to: target)
        } catch {
            try fm.copyItem(at: source, to: target)
        }
    }

    func romPath(for package: URL) -> URL? {
        documents?.appendingPathComponent("roms/\(package.lastPathComponent)")
    }

    func addGame(_ package: URL) throws -> URL {
        guard let target = romPath(for: package) else {
            throw GameBuilderError.pack(L("Install MeloNX first (Settings › MeloNX).", "Installiere zuerst MeloNX (Einstellungen › MeloNX)."))
        }
        try Self.place(package, at: target)
        syncKeys()
        return target
    }

    /// Update für MeloNX: Datei nach updates/<ID>/ und als gewählte Version in games/<ID>/updates.json eintragen.
    func addUpdate(titleID: String, package: URL) throws {
        guard let docs = documents else { throw GameBuilderError.pack(L("MeloNX is not installed.", "MeloNX ist nicht installiert.")) }
        let tid = titleID.lowercased()
        let relative = "updates/\(tid)/\(package.lastPathComponent)"
        try Self.place(package, at: docs.appendingPathComponent(relative))
        let json = docs.appendingPathComponent("games/\(tid)/updates.json")
        var paths = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: json))) as? [String: Any])?["paths"] as? [String] ?? []
        if !paths.contains(relative) { paths.append(relative) }
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: ["selected": relative, "paths": paths], options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: json, options: .atomic)
    }

    /// DLC für MeloNX: Datei nach dlc/<ID>/ und mit ihren Inhalts-NCAs (aktiv) in games/<ID>/dlc.json eintragen.
    func addDLC(titleID: String, package: URL, keys: KeySet) throws {
        guard let docs = documents else { throw GameBuilderError.pack(L("MeloNX is not installed.", "MeloNX ist nicht installiert.")) }
        let tid = titleID.lowercased()
        let relative = "dlc/\(tid)/\(package.lastPathComponent)"
        try Self.place(package, at: docs.appendingPathComponent(relative))
        let ncas = PackageReader.dataNCAs(of: package, keys: keys)
        guard !ncas.isEmpty else { throw GameBuilderError.pack(L("No DLC content found in the package.", "Kein DLC-Inhalt im Paket gefunden.")) }

        let json = docs.appendingPathComponent("games/\(tid)/dlc.json")
        var list = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: json))) as? [[String: Any]]) ?? []
        list.removeAll { ($0["path"] as? String) == relative }
        list.append([
            "path": relative,
            "dlc_nca_list": ncas.map { ["path": "/\($0.name)", "title_id": $0.titleID, "is_enabled": true] as [String: Any] },
        ])
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted, .withoutEscapingSlashes])
        try data.write(to: json, options: .atomic)
    }

    /// Spiel aus MeloNX entfernen (Spielstände bleiben in MeloNX).
    func removeGame(titleID: String, package: String?) {
        guard let docs = documents else { return }
        let fm = FileManager.default
        if let package { try? fm.removeItem(at: docs.appendingPathComponent("roms/\((package as NSString).lastPathComponent)")) }
        let tid = titleID.lowercased()
        for path in ["updates/\(tid)", "dlc/\(tid)", "mods/contents/\(tid)"] {
            try? fm.removeItem(at: docs.appendingPathComponent(path))
        }
    }

    // MARK: - Starten

    func launch(titleID: String) {
        guard isInstalled else {
            errorMessage = L("Install MeloNX first (Settings › MeloNX).", "Installiere zuerst MeloNX (Einstellungen › MeloNX).")
            return
        }
        syncKeys()
        guard isPrepared else {
            errorMessage = L("First start: open LiveContainer and tap „MeloNX“ there once (with JIT). After that, Play works from NSPiOS.",
                             "Erster Start: Öffne LiveContainer und tippe dort einmal auf „MeloNX“ (mit JIT). Danach startet es direkt aus NSPiOS.")
            return
        }
        let game = "melonx://game?id=\(titleID.lowercased())"
        var components = URLComponents()
        components.scheme = "livecontainer"
        components.host = "livecontainer-launch"
        components.queryItems = [
            URLQueryItem(name: "bundle-name", value: Self.bundleName),
            URLQueryItem(name: "open-url", value: Data(game.utf8).base64EncodedString()),
        ]
        guard let url = components.url else { return }
        UIApplication.shared.open(url) { [weak self] ok in
            guard !ok else { return }
            Task { @MainActor in
                self?.errorMessage = L("Open LiveContainer and start MeloNX there.", "Öffne LiveContainer und starte dort MeloNX.")
            }
        }
    }
}
