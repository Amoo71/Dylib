import SwiftUI
import UIKit

struct ExtractionJob {
    let title: String
    let cancel: CancelFlag
    let startedAt = Date()
    var currentFile: String = ""
    var done: UInt64 = 0
    var total: UInt64 = 0

    var fraction: Double { total == 0 ? 0 : Double(done) / Double(total) }

    /// Bytes pro Sekunde seit Start.
    var speed: Double {
        let elapsed = Date().timeIntervalSince(startedAt)
        return elapsed > 0.25 ? Double(done) / elapsed : 0
    }

    /// Geschätzte Restzeit in Sekunden.
    var remainingSeconds: Double? {
        let s = speed
        guard s > 0, total > done else { return nil }
        return Double(total - done) / s
    }
}

struct ExportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
    let asCopy: Bool
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum DeleteScope: Sendable {
    case packages, extracted, everything
}

enum ImportMode {
    case copy, copyAndExtract, extractDirect, keys
}

@MainActor
final class FileStore: ObservableObject {
    nonisolated static let deleteAfterExtractKey = "deleteAfterExtract"
    nonisolated static let xciSecureOnlyKey = "xciSecureOnly"
    nonisolated static let decryptKey = "decryptRomFS"
    nonisolated static let keepNCAKey = "keepNCA"

    /// Anzahl geladener Schlüssel aus prod.keys (0 = keine).
    @Published private(set) var keyCount = 0

    @Published private(set) var packages: [FileItem] = []
    @Published private(set) var extracted: [FileItem] = []
    @Published private(set) var usedBytes: Int64 = 0
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var queuedCount = 0
    /// Wird bei jedem Refresh erhöht, damit Ordneransichten neu laden.
    @Published private(set) var revision = 0
    /// Zähler für Haptik-Feedback nach erfolgreichem Entpacken.
    @Published private(set) var completedCount = 0

    @Published var job: ExtractionJob?
    @Published var busy: String?
    @Published var toast: String?
    @Published var alert: AlertMessage?
    @Published var exportRequest: ExportRequest?
    @Published var inspected: FileItem?
    /// Basisspiel, zu dem gerade ein Update ausgewählt wird („Mit Update entpacken …“).
    @Published var mergeBase: FileItem?

    // Import-Dialog
    @Published var showImporter = false
    private(set) var importMode: ImportMode = .copy

    let documents: URL
    let packagesDir: URL
    let extractedDir: URL

    private struct PendingExtraction {
        let source: URL
        let securityScoped: Bool
        let deleteSource: Bool
        let options: PackageReader.ExtractOptions
        /// `true` = RomFS nachträglich aus NCA-Datei/Ordner erzeugen.
        var romfsOnly = false
        /// Update-Paket: Basisspiel + Update zu einem Ordner im Update-Stand zusammenführen.
        var update: URL? = nil
        /// Nach erfolgreichem Zusammenführen: Ordner des Ergebnisses (z. B. Spiel neu bauen).
        var then: (@MainActor @Sendable (URL) -> Void)? = nil
        /// Ohne Basispaket: unveränderte Daten aus dem RomFS-Ordner des installierten Spiels.
        var installedRomFS: URL? = nil
        /// DLC: (Spiel-ID, DLC-ID) – Inhalt nach Games/<ID>/dlc/<DLC-ID>/romfs.
        var dlc: (game: String, ids: [String])? = nil
    }

    private var pending: [PendingExtraction] = []
    private var watchers: [DirectoryWatcher] = []
    private var refreshTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Updates, die in dieser Sitzung schon eingeplant sind ("<TID>-<Version>")
    private var updatesInFlight: Set<String> = []
    /// Updates, deren Basisspiel vielleicht noch entpackt wird: sobald die Warteschlange leer ist, erneut einspielen.
    private var deferredUpdates: Set<URL> = []

    private var lastProgress = Date.distantPast
    private var refreshing = false
    private var refreshAgain = false

    init() {
        documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        packagesDir = documents.appendingPathComponent("NSP", isDirectory: true)
        extractedDir = documents.appendingPathComponent("Entpackt", isDirectory: true)
        keyCount = KeyStore.load()?.count ?? 0
        UserDefaults.standard.register(defaults: [Self.decryptKey: true])
        refresh()
    }

    // MARK: - Laden

    private func ensureDirectories() {
        var created = false
        for dir in [packagesDir, extractedDir] where !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            created = true
        }
        if created || watchers.isEmpty { startWatching() }
    }

    /// Ordner beobachten → Löschen/Verschieben (auch in der Dateien-App) wird sofort überall sichtbar.
    private func startWatching() {
        watchers = [documents, packagesDir, extractedDir].compactMap { url in
            DirectoryWatcher(url: url) { [weak self] in self?.scheduleRefresh() }
        }
    }

    /// Fasst schnelle Änderungsfolgen zu einem Refresh zusammen.
    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    func refresh() {
        // Läuft schon eine Zählung (alle Dateien, bei Outlast Zehntausende), danach genau einmal neu statt mehrere nebeneinander
        if refreshing { refreshAgain = true; return }
        refreshing = true
        ensureDirectories()
        let packagesDir = packagesDir, extractedDir = extractedDir, documents = documents
        Task.detached(priority: .utility) {
            let packages = FS.list(packagesDir).filter { !$0.isDirectory }
            let extracted = FS.list(extractedDir).filter { $0.url.pathExtension != "part" }
            var used = FS.size(of: documents) + FS.size(of: FileManager.default.temporaryDirectory)
            if let caches = FS.cachesDirectory { used += FS.size(of: caches) }
            let free = FS.freeSpace()
            await self.apply(packages: packages, extracted: extracted, used: used, free: free)
        }
    }

    private func apply(packages: [FileItem], extracted: [FileItem], used: Int64, free: Int64) {
        refreshing = false
        defer {
            if refreshAgain { refreshAgain = false; refresh() }
        }
        if self.packages != packages || self.extracted != extracted {
            withAnimation(.smooth) {
                self.packages = packages
                self.extracted = extracted
            }
        }
        if usedBytes != used { usedBytes = used }
        if freeBytes != free { freeBytes = free }
        self.revision += 1
        // Offene Ansichten auf gelöschte Dateien schließen
        if let inspected, !FileManager.default.fileExists(atPath: inspected.url.path) {
            self.inspected = nil
        }
    }

    // MARK: - Import

    func requestImport(_ mode: ImportMode) {
        importMode = mode
        showImporter = true
    }

    func handleImporterResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            switch importMode {
            case .copy:
                importFiles(urls, extractAfterwards: false)
            case .copyAndExtract:
                importFiles(urls, extractAfterwards: true)
            case .extractDirect:
                extractDirect(urls)
            case .keys:
                if let url = urls.first { importKeys(url) }
            }
        case .failure(let error):
            alert = AlertMessage(title: L("Import failed", "Import fehlgeschlagen"), message: error.localizedDescription)
        }
    }

    /// Kopiert NSP/XCI-Dateien in den App-Ordner "NSP" (auf APFS als sofortiger Clone).
    func importFiles(_ urls: [URL], extractAfterwards: Bool) {
        guard !urls.isEmpty else { return }
        let dir = packagesDir
        let existing = packages.map(\.url)
        busy = L("Importing …", "Importiere …")

        Task.detached(priority: .userInitiated) {
            var imported: [URL] = []
            var errors: [String] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                let destination = FS.uniqueURL(in: dir, fileName: url.lastPathComponent, isDirectory: false)
                do {
                    try FS.coordinatedCopy(from: url, to: destination)
                    do {
                        if NUP.isNUP(destination) {
                            guard NUP.hasMagic(destination) else { throw PackageError.invalidMagic }
                        } else {
                            _ = try PackageReader.entries(of: destination)
                        }
                    } catch {
                        try? FileManager.default.removeItem(at: destination)
                        throw error
                    }
                    imported.append(destination)
                } catch {
                    errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
            let updates = Set(imported.filter { Self.isAddOnPackage($0) })
            var skip = updates
            var waiting: [String] = []
            if let keys = KeyStore.load() {
                var updatedTitles = Set<UInt64>()
                for url in imported + existing {
                    for meta in PackageReader.contents(of: url, keys: keys) where meta.isUpdate { updatedTitles.insert(meta.baseTitleID) }
                }
                for url in imported where !updates.contains(url)
                    && PackageReader.contents(of: url, keys: keys).contains(where: { meta in
                        // Basisspiel mit Update: nicht einzeln entpacken – außer das Profil braucht es zusätzlich (Wonder)
                        meta.type == 0x80 && updatedTitles.contains(meta.titleID)
                            && !Self.profileNeedsBaseToo(meta.titleID)
                    }) {
                    skip.insert(url)
                }
                // Basisspiel allein, Profil ist aber für ein Update gemacht: nicht bauen, sondern auf das Update warten
                // (Paket bleibt unter Pakete; kommt das Update, werden beide automatisch zusammengeführt und gebaut)
                for url in imported where !skip.contains(url) {
                    if let wait = Self.waitsForUpdate(url, keys: keys, updatedTitles: updatedTitles) {
                        skip.insert(url)
                        waiting.append(wait)
                    }
                }
            }
            await self.didImport(imported, errors: errors, extract: extractAfterwards, updates: skip, waiting: waiting)
        }
    }

    private func didImport(_ imported: [URL], errors: [String], extract: Bool, updates: Set<URL> = [], waiting: [String] = []) {
        busy = nil
        if !errors.isEmpty {
            alert = AlertMessage(title: L("Import failed", "Import fehlgeschlagen"), message: errors.joined(separator: "\n\n"))
        } else if !waiting.isEmpty {
            alert = AlertMessage(title: L("Waiting for the update", "Wartet auf das Update"), message: waiting.joined(separator: "\n\n"))
        } else if !imported.isEmpty {
            toast = L("\(imported.count) imported", "\(imported.count) importiert")
        }
        // Automatisch: Spiele entpacken (danach baut NSPiOS jedes, das nativ laufen kann). Updates allein zu entpacken
        // bringt nichts (nur Änderungen): die spielt autoInstallUpdates ein
        let auto = keyCount > 0 && UserDefaults.standard.bool(forKey: GameLibrary.autoBuildKey)
        if extract || auto {
            for url in imported where !updates.contains(url) { enqueueExtraction(of: url) }
        }
        refresh()
        autoInstallUpdates(touching: imported)
    }

    /// Basisspiel ohne Update im Paket, dessen Profil für ein Update gemacht ist (und das Update liegt noch nirgends):
    /// Hinweistext, sonst nil. Gilt nur fürs automatische Entpacken – „Entpacken“ von Hand geht weiterhin.
    nonisolated static func waitsForUpdate(_ url: URL, keys: KeySet, updatedTitles: Set<UInt64>) -> String? {
        let metas = PackageReader.contents(of: url, keys: keys)
        for meta in metas where meta.type == 0x80 && !updatedTitles.contains(meta.titleID)
            && !metas.contains(where: { $0.isUpdate && $0.baseTitleID == meta.titleID }) {
            let tidHex = String(format: "%016llX", meta.titleID)
            // Braucht das Profil auch das Basisspiel selbst (Wonder), wird es wie bisher gleich entpackt
            guard let profile = GameBuilder.profileIndex[tidHex], profile.version > 0,
                  !profileNeedsBaseToo(meta.titleID) else { continue }
            let wanted = profile.versionName.isEmpty ? "v\(profile.version)" : "\(profile.versionName) (v\(profile.version))"
            return L("\(profile.name): the profile is made for update \(wanted). Import that update – base game and update are then merged and built automatically.",
                     "\(profile.name): Das Profil ist für Update \(wanted) gemacht. Importiere dieses Update – Basisspiel und Update werden dann automatisch zusammengeführt und gebaut.")
        }
        return nil
    }

    /// „Direkt entpacken“: Updates, DLC und Basisspiele, die auf ihr Update warten, brauchen eine Kopie unter Pakete
    /// (zum Zusammenführen) – die laufen über den normalen Import. Alles andere wird direkt entpackt.
    func extractDirect(_ urls: [URL]) {
        guard keyCount > 0 else {
            for url in urls { enqueueExtraction(of: url, securityScoped: true) }
            return
        }
        let existing = packages.map(\.url)
        Task.detached(priority: .userInitiated) {
            guard let keys = KeyStore.load() else { return }
            var copy: [URL] = [], direct: [URL] = []
            var updatedTitles = Set<UInt64>()
            var metas: [URL: [ContentMeta.Info]] = [:]
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                metas[url] = PackageReader.contents(of: url, keys: keys)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            for url in existing { metas[url] = PackageReader.contents(of: url, keys: keys) }
            for list in metas.values { for m in list where m.isUpdate { updatedTitles.insert(m.baseTitleID) } }
            for url in urls {
                let list = metas[url] ?? []
                let needsPackage = list.contains { $0.isUpdate || $0.isDLC }
                    || list.contains { $0.type == 0x80 && updatedTitles.contains($0.titleID) }
                    || list.contains { meta in
                        meta.type == 0x80 && (GameBuilder.profileIndex[String(format: "%016llX", meta.titleID)]?.version ?? 0) > 0
                    }
                if needsPackage { copy.append(url) } else { direct.append(url) }
            }
            let toExtract = direct, toImport = copy
            await MainActor.run {
                for url in toExtract { self.enqueueExtraction(of: url, securityScoped: true) }
                if !toImport.isEmpty { self.importFiles(toImport, extractAfterwards: true) }
            }
        }
    }

    /// Braucht das Profil Basisspiel UND Update gleichzeitig (Shader-Tabellen aus beiden, z. B. Super Mario Bros. Wonder)?
    nonisolated static func profileNeedsBaseToo(_ titleID: UInt64) -> Bool {
        let versions = GameBuilder.profileIndex[String(format: "%016llX", titleID)]?.shaderVersions ?? []
        return versions.count > 1 && versions.contains(0)
    }

    /// Ist das Paket ein Update oder DLC (CNMT-Typ Patch / AddOnContent)? Liest nur die kleine CNMT-NCA.
    nonisolated static func isAddOnPackage(_ url: URL) -> Bool {
        guard let keys = KeyStore.load() else { return false }
        let contents = PackageReader.contents(of: url, keys: keys)
        return !contents.isEmpty && contents.allSatisfy { $0.isUpdate || $0.isDLC }
    }

    // MARK: - Updates automatisch einspielen

    /// Nach einem Import: Gibt es für ein Spiel ein neueres Update und das Basisspiel unter Pakete, werden beide
    /// zusammengeführt und das Spiel neu gebaut (Spielstände bleiben). Noch nicht im Games-Tab → wird hinzugefügt.
    /// `force`: auch zusammenführen, wenn das Spiel laut Bibliothek schon diesen Stand hat (Nutzer hat „Entpacken“ gewählt).
    func autoInstallUpdates(touching urls: [URL], force: Bool = false) {
        guard keyCount > 0, !urls.isEmpty else { return }
        let all = Array(Set(packages.map(\.url) + urls))
        Task.detached(priority: .userInitiated) {
            guard let keys = KeyStore.load() else { return }
            var metas: [URL: [ContentMeta.Info]] = [:]
            for url in all { metas[url] = PackageReader.contents(of: url, keys: keys) }
            await self.applyUpdates(touching: urls, metas: metas, force: force)
        }
    }

    /// Beim Öffnen der App: Liegt unter Pakete ein Update (auch im selben NSP/XCI wie das Spiel), das neuer ist als der
    /// Stand eines Spiels im Games-Tab, wird es eingespielt – auch ohne neuen Import.
    func checkUpdatesForInstalledGames() {
        guard keyCount > 0, !packages.isEmpty else { return }
        let games = Dictionary(GameLibrary.shared.games.map { ($0.titleID, $0.version ?? 0) }, uniquingKeysWith: max)
        guard !games.isEmpty else { return }
        let urls = packages.map(\.url)
        Task.detached(priority: .utility) {
            guard let keys = KeyStore.load() else { return }
            var metas: [URL: [ContentMeta.Info]] = [:]
            for url in urls { metas[url] = PackageReader.contents(of: url, keys: keys) }
            let touching = metas.filter { _, list in
                list.contains { meta in
                    guard meta.isUpdate, let have = games[String(format: "%016llX", meta.baseTitleID)] else { return false }
                    return meta.version > have
                }
            }.map(\.key)
            guard !touching.isEmpty else { return }
            await self.applyUpdates(touching: touching, metas: metas, onlyUpdates: true)
        }
    }

    private func applyUpdates(touching urls: [URL], metas: [URL: [ContentMeta.Info]], force: Bool = false,
                              onlyUpdates: Bool = false) {
        // DLC: Inhalt unter dem Spiel ablegen, Spiel neu bauen (oder beim Hinzufügen mitnehmen)
        for url in urls where !onlyUpdates {
            let dlcs = (metas[url] ?? []).filter(\.isDLC)
            for (base, group) in Dictionary(grouping: dlcs, by: \.baseTitleID) {
                let tidHex = String(format: "%016llX", base)
                let name = GameLibrary.shared.game(tidHex)?.name ?? GameBuilder.profileIndex[tidHex]?.name ?? tidHex
                toast = L("\(group.count) DLC for \(name) – installing", "\(group.count) DLC für \(name) – wird eingespielt")
                enqueueDLC(url, gameTitleID: tidHex, dlcTitleIDs: group.map { String(format: "%016llX", $0.titleID) })
            }
        }

        var touched = Set<UInt64>()
        for url in urls {
            for info in metas[url] ?? [] where info.type == 0x80 || info.isUpdate { touched.insert(info.baseTitleID) }
        }
        guard !touched.isEmpty else { return }
        // „Unterwegs“ gilt nur, solange wirklich etwas läuft: nach einem Fehler oder Abbruch darf es erneut versucht werden
        if job == nil, pending.isEmpty, !GameBuilder.shared.running { updatesInFlight.removeAll() }
        for tid in touched {
            var updates: [(URL, ContentMeta.Info)] = []
            for (url, list) in metas {
                for info in list where info.isUpdate && info.baseTitleID == tid { updates.append((url, info)) }
            }
            updates.sort { (a: (URL, ContentMeta.Info), b: (URL, ContentMeta.Info)) -> Bool in a.1.version > b.1.version }
            guard let newest = updates.first else { continue }
            let (updateURL, update) = newest
            let tidHex = String(format: "%016llX", tid)
            let library = GameLibrary.shared
            if !force, let game = library.game(tidHex), (game.version ?? 0) >= update.version { continue }
            // schon unterwegs (z. B. beim erneuten Öffnen der App)
            let key = "\(tidHex)-\(update.version)"
            guard !updatesInFlight.contains(key) || force else { continue }
            updatesInFlight.insert(key)
            let name = library.game(tidHex)?.name ?? GameBuilder.profileIndex[tidHex]?.name ?? tidHex
            let then: @MainActor @Sendable (URL) -> Void = { folder in
                self.finishUpdate(tidHex: tidHex, folder: folder)
            }
            guard let baseURL = metas.first(where: { $0.value.contains { $0.type == 0x80 && $0.titleID == tid } })?.key else {
                // Kein Basispaket mehr: ein vorhandenes RomFS des Basisspiels liefert die unveränderten Daten (geprüft per
                // Prüfsummen) – zuerst ein entpackter Basis-Ordner (v0), dann der Quellordner des Spiels, dann die installierte App
                if let romfs = baseRomFS(tidHex) {
                    toast = L("Update v\(update.version) for \(name) – installing on the existing game files",
                              "Update v\(update.version) für \(name) – wird auf die vorhandenen Spieldateien gespielt")
                    enqueueUpdateOnInstalled(update: updateURL, installedRomFS: romfs, then: then)
                    continue
                }
                updatesInFlight.remove(key)   // nichts gestartet: kommt das Basisspiel, geht es sofort weiter
                // Läuft gerade noch ein Entpacken (z. B. das Basisspiel als NUP oder direkt entpackt): danach erneut prüfen
                if job != nil || !pending.isEmpty {
                    deferredUpdates.insert(updateURL)
                    continue
                }
                alert = AlertMessage(
                    title: L("Update found", "Update erkannt"),
                    message: L("\(name) v\(update.version): the base game is missing. Import the base game's NSP/XCI as well – then NSPiOS continues on its own.",
                               "\(name) v\(update.version): Das Basisspiel fehlt. Importiere auch das NSP/XCI des Basisspiels – dann macht NSPiOS automatisch weiter."))
                continue
            }
            // Braucht das Profil Shader aus weiteren Updates, die hier liegen: die zuerst zusammenführen (nur bereitstellen)
            let needed = GameBuilder.profileIndex[tidHex]?.shaderVersions ?? []
            let have = Set(GameLibrary.availablePrograms(in: extractedDir, allVersions: true).filter { $0.titleID == tidHex }.map(\.version))
            for (otherURL, other) in updates where other.version != update.version && needed.contains(other.version) && !have.contains(other.version) {
                enqueueMerged(base: baseURL, update: otherURL)
            }
            toast = L("Update v\(update.version) for \(name) – installing", "Update v\(update.version) für \(name) – wird eingespielt")
            enqueueMerged(base: baseURL, update: updateURL, then: then)
        }
    }

    /// Unverändertes RomFS des Basisspiels, falls das Paket fehlt (bevorzugt Version 0).
    func baseRomFS(_ tidHex: String) -> URL? {
        let fm = FileManager.default
        func usable(_ url: URL) -> Bool {
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
                && !((try? fm.contentsOfDirectory(atPath: url.path))?.isEmpty ?? true)
        }
        let library = GameLibrary.shared
        let game = library.game(tidHex)
        var candidates = GameLibrary.availablePrograms(in: extractedDir, allVersions: true)
            .filter { $0.titleID == tidHex && $0.version == 0 }.map(\.romfs)
        if let game, (game.version ?? 0) == 0 {
            candidates.append(URL(fileURLWithPath: game.romfsPath))
        }
        if let game, let app = library.installedApp(game) {
            candidates.append(app.appendingPathComponent("romfs"))
        }
        return candidates.first(where: usable)
    }

    /// Nach dem Zusammenführen: Spiel neu bauen (Spielstände bleiben) bzw. hinzufügen, alten Ordner aufräumen.
    func finishUpdate(tidHex: String, folder: URL) {
        let library = GameLibrary.shared
        let extracted = extractedDir
        guard let program = GameBuilder.findPrograms(in: folder).first(where: { $0.titleID == tidHex }) else {
            library.errorMessage = L("The merged folder holds no program for this game.", "Im zusammengeführten Ordner ist kein Programm für dieses Spiel.")
            return
        }
        library.enqueueJob("update-\(tidHex)-\(folder.lastPathComponent)") {
            if let game = library.game(tidHex) {
                let oldFolder = URL(fileURLWithPath: game.exefsPath).deletingLastPathComponent().standardizedFileURL
                await library.update(game, with: program)
                // alten Ordner aufräumen, wenn das Spiel jetzt aus dem neuen gebaut ist
                if library.game(tidHex)?.state != .failed,
                   !program.extraVersions.contains(game.version ?? 0),   // das Profil braucht diese Version weiter
                   UserDefaults.standard.bool(forKey: GameLibrary.cleanAfterBuildKey),
                   oldFolder != folder.standardizedFileURL,
                   oldFolder.deletingLastPathComponent().standardizedFileURL == extracted.standardizedFileURL {
                    try? FileManager.default.removeItem(at: oldFolder)
                    self.refresh()
                }
            } else if program.isSupported {
                if program.isExperimental {
                    do { try await GameBuilder.shared.prepareProvisional(program) } catch {
                        library.message = "\(program.name): \(error.localizedDescription)"
                        return
                    }
                }
                await library.add(program)
            }
        }
    }

    /// Datei, die über „Öffnen in …“ / Teilen an die App übergeben wurde.
    func handleOpenedURL(_ url: URL) {
        guard url.isFileURL else { return }
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        if url.resolvingSymlinksInPath().path.hasPrefix(inbox.resolvingSymlinksInPath().path) {
            let destination = FS.uniqueURL(in: packagesDir, fileName: url.lastPathComponent, isDirectory: false)
            do {
                try FileManager.default.moveItem(at: url, to: destination)
                toast = L("Imported", "Importiert")
                autoInstallUpdates(touching: [destination])
            } catch {
                alert = AlertMessage(title: L("Import failed", "Import fehlgeschlagen"), message: error.localizedDescription)
            }
            refresh()
        } else {
            importFiles([url], extractAfterwards: false)
        }
    }

    // MARK: - Keys

    private func importKeys(_ url: URL) {
        busy = L("Loading keys …", "Lade Keys …")
        Task.detached(priority: .userInitiated) {
            let result = Result { try KeyStore.install(from: url) }
            await self.didImportKeys(result)
        }
    }

    private func didImportKeys(_ result: Result<KeySet, Error>) {
        busy = nil
        switch result {
        case .success(let set):
            keyCount = set.count
            toast = L("\(set.count) keys loaded", "\(set.count) Keys geladen")
        case .failure(let error):
            alert = AlertMessage(title: L("Invalid keys", "Keys ungültig"), message: error.localizedDescription)
        }
    }

    func removeKeys() {
        KeyStore.remove()
        keyCount = 0
        toast = L("Keys removed", "Keys entfernt")
    }

    // MARK: - Entpacken

    func enqueueExtraction(of url: URL, securityScoped: Bool = false) {
        if !securityScoped, keyCount > 0, packages.contains(where: { $0.url == url }) {
            if Self.isAddOnPackage(url) {
                autoInstallUpdates(touching: [url])
                return
            }
            // Spiel + Update im selben NSP/XCI: im Update-Stand entpacken (sonst käme nur das Basisspiel v0 heraus).
            // Braucht das Profil auch das Basisspiel, wird es zusätzlich einzeln entpackt
            if let keys = KeyStore.load() {
                let metas = PackageReader.contents(of: url, keys: keys)
                let combined = metas.filter { $0.type == 0x80 }.map(\.titleID).filter { tid in
                    metas.contains { $0.isUpdate && $0.baseTitleID == tid }
                }
                if !combined.isEmpty {
                    autoInstallUpdates(touching: [url], force: true)
                    if !combined.contains(where: { Self.profileNeedsBaseToo($0) }) { return }
                }
            }
        }
        let isOwnCopy = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            == packagesDir.resolvingSymlinksInPath().path
        // Basisspiel, dessen Profil ein Update braucht: Paket behalten (das Update wird später damit zusammengeführt)
        let keepForUpdate = keyCount > 0 && KeyStore.load().map { keys in
            PackageReader.contents(of: url, keys: keys).contains { meta in
                meta.type == 0x80 && (GameBuilder.profileIndex[String(format: "%016llX", meta.titleID)]?.version ?? 0) > 0
            }
        } == true
        let deleteSource = !securityScoped && isOwnCopy && !keepForUpdate
            && UserDefaults.standard.bool(forKey: Self.deleteAfterExtractKey)
        let defaults = UserDefaults.standard
        var options = PackageReader.ExtractOptions()
        options.partition = defaults.bool(forKey: Self.xciSecureOnlyKey) ? "secure" : nil
        options.decrypt = defaults.bool(forKey: Self.decryptKey) && keyCount > 0
        options.keepNCA = defaults.bool(forKey: Self.keepNCAKey)
        pending.append(PendingExtraction(source: url, securityScoped: securityScoped, deleteSource: deleteSource, options: options))
        queuedCount = pending.count
        startNextIfIdle()
    }

    /// RomFS/ExeFS nachträglich aus einer NCA-Datei oder einem entpackten Ordner erzeugen.
    func extractRomFS(from url: URL) {
        guard keyCount > 0 else {
            alert = AlertMessage(
                title: L("prod.keys missing", "prod.keys fehlt"),
                message: L("Load your prod.keys in Settings › RomFS first.", "Lade zuerst deine prod.keys unter Einstellungen › RomFS.")
            )
            return
        }
        pending.append(PendingExtraction(
            source: url, securityScoped: false, deleteSource: false,
            options: PackageReader.ExtractOptions(), romfsOnly: true
        ))
        queuedCount = pending.count
        startNextIfIdle()
    }

    /// Basisspiel + Update entpacken: RomFS mit eingespieltem Update, ExeFS aus dem Update.
    /// Update direkt auf das installierte Spiel (ohne Basispaket).
    func enqueueUpdateOnInstalled(update: URL, installedRomFS: URL, securityScoped: Bool = false,
                                  then: (@MainActor @Sendable (URL) -> Void)? = nil) {
        guard keyCount > 0 else {
            alert = AlertMessage(
                title: L("prod.keys missing", "prod.keys fehlt"),
                message: L("Load your prod.keys in Settings › RomFS first.", "Lade zuerst deine prod.keys unter Einstellungen › RomFS.")
            )
            return
        }
        pending.append(PendingExtraction(
            source: update, securityScoped: securityScoped, deleteSource: false,
            options: PackageReader.ExtractOptions(), update: update, then: then, installedRomFS: installedRomFS
        ))
        queuedCount = pending.count
        startNextIfIdle()
    }

    /// DLC-Paket entpacken und beim Spiel ablegen; danach wird das Spiel neu gebaut.
    func enqueueDLC(_ url: URL, gameTitleID: String, dlcTitleIDs: [String]) {
        guard keyCount > 0, !dlcTitleIDs.isEmpty else { return }
        var options = PackageReader.ExtractOptions()
        options.decrypt = true
        options.partition = "secure"
        options.onlyDLC = dlcTitleIDs
        pending.append(PendingExtraction(source: url, securityScoped: false, deleteSource: false, options: options,
                                         dlc: (gameTitleID, dlcTitleIDs)))
        queuedCount = pending.count
        startNextIfIdle()
    }

    func enqueueMerged(base: URL, update: URL, then: (@MainActor @Sendable (URL) -> Void)? = nil) {
        guard keyCount > 0 else {
            alert = AlertMessage(
                title: L("prod.keys missing", "prod.keys fehlt"),
                message: L("Load your prod.keys in Settings › RomFS first.", "Lade zuerst deine prod.keys unter Einstellungen › RomFS.")
            )
            return
        }
        pending.append(PendingExtraction(
            source: base, securityScoped: false, deleteSource: false,
            options: PackageReader.ExtractOptions(), update: update, then: then
        ))
        queuedCount = pending.count
        startNextIfIdle()
    }

    func cancelExtraction() {
        pending.removeAll()
        queuedCount = 0
        job?.cancel.cancel()
    }

    private func startNextIfIdle() {
        if job == nil, pending.isEmpty, !deferredUpdates.isEmpty {
            let urls = Array(deferredUpdates)
            deferredUpdates.removeAll()
            // kurz warten: das gerade entpackte Spiel wird erst noch hinzugefügt
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                self.autoInstallUpdates(touching: urls)
            }
        }
        guard job == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        queuedCount = pending.count

        let flag = CancelFlag()
        withAnimation(.smooth) {
            job = ExtractionJob(title: next.source.lastPathComponent, cancel: flag)
        }

        beginBackgroundWork()

        if next.romfsOnly {
            startRomFSJob(next, flag: flag)
            return
        }

        if let update = next.update {
            startMergedJob(next, update: update, flag: flag)
            return
        }
        if let dlc = next.dlc {
            startDLCJob(next, game: dlc.game, ids: dlc.ids, flag: flag)
            return
        }
        if NUP.isNUP(next.source) {
            startNUPJob(next, flag: flag)
            return
        }

        let baseName = next.source.deletingPathExtension().lastPathComponent
        let finalURL = FS.uniqueURL(in: extractedDir, fileName: baseName, isDirectory: true)
        let partURL = extractedDir.appendingPathComponent(finalURL.lastPathComponent + ".part", isDirectory: true)

        Task.detached(priority: .userInitiated) {
            let scoped = next.securityScoped && next.source.startAccessingSecurityScopedResource()
            defer { if scoped { next.source.stopAccessingSecurityScopedResource() } }

            let report: (UInt64, UInt64, String) -> Void = { done, total, file in
                Task { @MainActor in
                    self.updateProgress(flag: flag, done: done, total: total, file: file)
                }
            }

            var options = next.options
            if options.decrypt { options.keys = KeyStore.load() }

            let outcome: Result<PackageReader.ExtractResult, Error>
            do {
                try? FileManager.default.removeItem(at: partURL)
                let result: PackageReader.ExtractResult
                if next.securityScoped {
                    // Externe Dateien (iCloud, USB, SMB) koordiniert lesen → werden ggf. erst geladen.
                    result = try FS.coordinatedRead(next.source) { url in
                        try PackageReader.extract(url, to: partURL, options: options, cancel: flag, progress: report)
                    }
                } else {
                    result = try PackageReader.extract(next.source, to: partURL, options: options, cancel: flag, progress: report)
                }
                try FileManager.default.moveItem(at: partURL, to: finalURL)
                if next.deleteSource { try? FileManager.default.removeItem(at: next.source) }
                outcome = .success(result)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                outcome = .failure(error)
            }
            await self.finishJob(name: next.source.lastPathComponent, folder: finalURL.lastPathComponent, outcome: outcome)
            if case .success = outcome {
                await MainActor.run { GameLibrary.shared.autoAdd(folder: finalURL) }   // nativ möglich → automatisch bauen
            }
        }
    }

    /// NUP-Container (Basisspiel, Updates, DLC, unverschlüsselt): neueste Version lose entpacken, weitere Versionen, die das
    /// Profil für seine Shader braucht, daneben; DLC direkt unter das Spiel. Danach automatisch hinzufügen/bauen.
    private func startNUPJob(_ next: PendingExtraction, flag: CancelFlag) {
        let source = next.source
        let extracted = extractedDir
        Task { @MainActor in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("nup-\(UUID().uuidString)", isDirectory: true)
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: work) }
            let progressFile = work.appendingPathComponent("progress").path
            let cancelFile = work.appendingPathComponent("cancel").path
            // Fortschritt aus der Datei, die nup.py schreibt; Abbrechen über eine Datei, die nup.py prüft
            let watcher = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(400))
                    if flag.isCancelled { fm.createFile(atPath: cancelFile, contents: Data()) }
                    if let text = try? String(contentsOfFile: progressFile, encoding: .utf8) {
                        let parts = text.split(separator: "\t", maxSplits: 2).map(String.init)
                        if parts.count == 3, let done = UInt64(parts[0]), let total = UInt64(parts[1]) {
                            self.updateProgress(flag: flag, done: done, total: total, file: parts[2])
                        }
                    }
                }
            }
            defer { watcher.cancel() }

            var folders: [URL] = []
            let outcome: Result<PackageReader.ExtractResult, Error>
            do {
                let packer = try await GameBuilder.shared.ensurePacker()
                let info = try await PythonEngine.shared.call("nspios_engine.nup", "info",
                                                              args: ["nup": source.path, "packer": packer.path]) as? [String: Any] ?? [:]
                guard let tid = info["title_id"] as? String else { throw PackageError.invalidMagic }
                let versions = (info["versions"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.uint32Value }
                let hasBase = info["has_base"] as? Bool ?? false
                let dlc = info["dlc"] as? [String] ?? []
                let newest = versions.max() ?? 0
                // Weitere Versionen für die Shader-Tabellen des Profils (z. B. Basisspiel + Update)
                let wanted = Set(GameBuilder.profileIndex[tid]?.shaderVersions ?? [])
                var picks: [UInt32] = [newest]
                for v in wanted.sorted() where v != newest && (v == 0 ? hasBase : versions.contains(v)) { picks.append(v) }
                let baseName = source.deletingPathExtension().lastPathComponent
                var copied = 0
                for (n, version) in picks.enumerated() {
                    if flag.isCancelled { throw PackageError.cancelled }
                    let label = picks.count > 1 || version != 0 ? "\(baseName) [v\(version)]" : baseName
                    let final = FS.uniqueURL(in: extracted, fileName: label, isDirectory: true)
                    let part = extracted.appendingPathComponent(final.lastPathComponent + ".part", isDirectory: true)
                    try? fm.removeItem(at: part)
                    try? fm.removeItem(atPath: progressFile)
                    do {
                        _ = try await PythonEngine.shared.call("nspios_engine.nup", "extract", args: [
                            "nup": source.path, "packer": packer.path, "out": part.path, "version": NSNumber(value: version),
                            "dlc_root": GameBuilder.dlcRoot(tid).path, "with_dlc": n == 0 && !dlc.isEmpty,
                            "progress": progressFile, "cancel": cancelFile,
                        ])
                    } catch {
                        try? fm.removeItem(at: part)
                        throw flag.isCancelled ? PackageError.cancelled : error
                    }
                    try fm.moveItem(at: part, to: final)
                    folders.append(final)
                    copied += 1
                }
                if next.deleteSource { try? fm.removeItem(at: source) }
                outcome = .success(PackageReader.ExtractResult(fileCount: copied, decryptedCount: 1, ncaCount: 0, warnings: []))
            } catch {
                outcome = .failure(error)
            }
            self.finishJob(name: source.lastPathComponent, folder: folders.first?.lastPathComponent ?? "", outcome: outcome)
            if case .success = outcome, let first = folders.first {
                GameLibrary.shared.autoAdd(folder: first)   // nativ möglich → automatisch bauen
            }
        }
    }

    private func startDLCJob(_ next: PendingExtraction, game: String, ids: [String], flag: CancelFlag) {
        let source = next.source
        let partURL = extractedDir.appendingPathComponent(".dlc-\(UUID().uuidString).part", isDirectory: true)
        let baseOptions = next.options

        Task.detached(priority: .userInitiated) {
            var options = baseOptions
            let report: (UInt64, UInt64, String) -> Void = { done, total, file in
                Task { @MainActor in self.updateProgress(flag: flag, done: done, total: total, file: file) }
            }
            let fm = FileManager.default
            let outcome: Result<PackageReader.ExtractResult, Error>
            var placed = 0
            do {
                guard let keys = KeyStore.load() else { throw NCAError.missingKey("header_key") }
                options.keys = keys
                let result = try PackageReader.extract(source, to: partURL, options: options, cancel: flag, progress: report)
                // Je DLC: romfs_<DLC-ID> → Games/<ID>/dlc/<DLC-ID>/romfs
                let children = (try? fm.contentsOfDirectory(at: partURL, includingPropertiesForKeys: nil)) ?? []
                for id in ids {
                    guard let romfs = children.first(where: { $0.lastPathComponent.lowercased() == "romfs_\(id.lowercased())" }) else { continue }
                    let target = GameBuilder.dlcRoot(game).appendingPathComponent(id, isDirectory: true)
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    let destination = target.appendingPathComponent("romfs", isDirectory: true)
                    if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                    try fm.moveItem(at: romfs, to: destination)
                    placed += 1
                }
                try? fm.removeItem(at: partURL)
                guard placed > 0 else {
                    throw PackageError.corruptHeader(([L("No DLC content found.", "Kein DLC-Inhalt gefunden.")] + result.warnings).joined(separator: "\n\n"))
                }
                outcome = .success(result)
            } catch {
                try? fm.removeItem(at: partURL)
                outcome = .failure(error)
            }
            await self.finishJob(name: source.lastPathComponent, folder: "\(placed) DLC", outcome: outcome)
            if case .success = outcome {
                await MainActor.run { GameLibrary.shared.scheduleRebuild(game) }
            }
        }
    }

    private func startMergedJob(_ next: PendingExtraction, update: URL, flag: CancelFlag) {
        let installedRomFS = next.installedRomFS
        let baseName = installedRomFS != nil
            ? update.deletingPathExtension().lastPathComponent + " (Update)"
            : next.source.deletingPathExtension().lastPathComponent + " + Update"
        let finalURL = FS.uniqueURL(in: extractedDir, fileName: baseName, isDirectory: true)
        let partURL = extractedDir.appendingPathComponent(finalURL.lastPathComponent + ".part", isDirectory: true)
        let source = next.source
        let then = next.then
        let scopedSource = next.securityScoped

        Task.detached(priority: .userInitiated) {
            let scoped = scopedSource && update.startAccessingSecurityScopedResource()
            defer { if scoped { update.stopAccessingSecurityScopedResource() } }
            let report: (UInt64, UInt64, String) -> Void = { done, total, file in
                Task { @MainActor in
                    self.updateProgress(flag: flag, done: done, total: total, file: file)
                }
            }
            let outcome: Result<PackageReader.ExtractResult, Error>
            do {
                guard let keys = KeyStore.load() else { throw NCAError.missingKey("header_key") }
                try? FileManager.default.removeItem(at: partURL)
                let result = try installedRomFS.map {
                    try PackageReader.extractUpdate(update, onto: $0, to: partURL, keys: keys, cancel: flag, progress: report)
                } ?? PackageReader.extractMerged(base: source, update: update, to: partURL,
                                                 keys: keys, cancel: flag, progress: report)
                try FileManager.default.moveItem(at: partURL, to: finalURL)
                outcome = .success(result)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                outcome = .failure(error)
            }
            await self.finishJob(name: source.lastPathComponent, folder: finalURL.lastPathComponent, outcome: outcome)
            if case .success = outcome, let then {
                await then(finalURL)
            }
        }
    }

    private func startRomFSJob(_ next: PendingExtraction, flag: CancelFlag) {
        let source = next.source
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let targetDir = isDirectory ? source : source.deletingLastPathComponent()
        let partURL = extractedDir.appendingPathComponent(".romfs-\(UUID().uuidString).part", isDirectory: true)

        Task.detached(priority: .userInitiated) {
            let report: (UInt64, UInt64, String) -> Void = { done, total, file in
                Task { @MainActor in
                    self.updateProgress(flag: flag, done: done, total: total, file: file)
                }
            }

            let outcome: Result<PackageReader.ExtractResult, Error>
            do {
                guard let keys = KeyStore.load() else { throw NCAError.missingKey("header_key") }
                let (ncas, tickets) = FS.ncaFiles(in: source)
                let result = try PackageReader.extractRomFS(
                    ncaFiles: ncas, ticketFiles: tickets, to: partURL,
                    keys: keys, cancel: flag, progress: report
                )
                // Ergebnis (romfs/, exefs/, control/ …) in den Zielordner verschieben
                let fm = FileManager.default
                for child in try fm.contentsOfDirectory(at: partURL, includingPropertiesForKeys: nil) {
                    let destination = FS.uniqueURL(in: targetDir, fileName: child.lastPathComponent, isDirectory: true)
                    try fm.moveItem(at: child, to: destination)
                }
                try? fm.removeItem(at: partURL)
                outcome = .success(result)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                outcome = .failure(error)
            }
            await self.finishJob(name: source.lastPathComponent, folder: targetDir.lastPathComponent, outcome: outcome)
            if case .success = outcome {
                await MainActor.run { GameLibrary.shared.autoAdd(folder: targetDir) }
            }
        }
    }

    private func updateProgress(flag: CancelFlag, done: UInt64, total: UInt64, file: String) {
        guard var current = job, current.cancel === flag else { return }
        // Höchstens fünfmal pro Sekunde anzeigen: jede Änderung zeichnet alle Tabs neu
        let now = Date()
        guard done >= total || now.timeIntervalSince(lastProgress) > 0.2 else { return }
        lastProgress = now
        current.done = done
        current.total = total
        if !file.isEmpty { current.currentFile = file }
        job = current
    }

    private func finishJob(name: String, folder: String, outcome: Result<PackageReader.ExtractResult, Error>) {
        withAnimation(.smooth) { job = nil }
        switch outcome {
        case .success(let result):
            completedCount += 1
            toast = result.decryptedCount > 0
                ? L("RomFS ready · \(folder)", "RomFS fertig · \(folder)")
                : L("Extracted · \(folder)", "Entpackt · \(folder)")
            if result.decryptedCount == 0, result.ncaCount > 0, keyCount == 0 {
                alert = AlertMessage(
                    title: L("Only NCAs extracted", "Nur NCAs entpackt"),
                    message: L("Load your prod.keys in Settings › RomFS, then tap „Extract RomFS“ in the folder.", "Lade deine prod.keys unter Einstellungen › RomFS und tippe dann im Ordner auf „RomFS entpacken“.")
                )
            } else if !result.warnings.isEmpty {
                alert = AlertMessage(title: name, message: result.warnings.joined(separator: "\n\n"))
            }
        case .failure(let error):
            if case PackageError.cancelled = error {
                toast = L("Cancelled", "Abgebrochen")
            } else {
                alert = AlertMessage(title: L("Extraction failed", "Entpacken fehlgeschlagen"), message: "\(name)\n\n\(error.localizedDescription)")
            }
        }
        refresh()
        if pending.isEmpty {
            endBackgroundWork()
        } else {
            startNextIfIdle()
        }
    }

    private func beginBackgroundWork() {
        UIApplication.shared.isIdleTimerDisabled = true
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Paket entpacken") {
            Task { @MainActor in self.endBackgroundWork() }
        }
    }

    private func endBackgroundWork() {
        UIApplication.shared.isIdleTimerDisabled = false
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - Verwalten

    private var isExtracting: Bool {
        if job != nil {
            alert = AlertMessage(title: L("Please wait", "Bitte warten"), message: L("Extraction in progress.", "Es wird gerade entpackt."))
            return true
        }
        return false
    }

    /// Führt Dateiarbeit im Hintergrund aus und zeigt danach eine Meldung.
    private func perform(_ message: String, _ work: @escaping @Sendable () throws -> String?) {
        busy = message
        Task.detached(priority: .userInitiated) {
            let result = Result { try work() }
            await self.finishWork(result)
        }
    }

    private func finishWork(_ result: Result<String?, Error>) {
        busy = nil
        switch result {
        case .success(let message):
            if let message { toast = message }
        case .failure(let error):
            alert = AlertMessage(title: L("Error", "Fehler"), message: error.localizedDescription)
        }
        refresh()
    }

    func delete(_ urls: [URL]) {
        guard !isExtracting else { return }
        perform(L("Deleting …", "Lösche …")) {
            var freed: Int64 = 0
            for url in urls {
                let bytes = FS.size(of: url)
                try FileManager.default.removeItem(at: url)
                freed += bytes
            }
            return L("Deleted · \(formatBytes(freed)) freed", "Gelöscht · \(formatBytes(freed)) frei")
        }
    }

    func deleteAll(_ scope: DeleteScope) {
        guard !isExtracting else { return }
        let packagesDir = packagesDir, extractedDir = extractedDir, documents = documents
        perform(L("Deleting …", "Lösche …")) {
            let freed: Int64
            switch scope {
            case .packages:
                freed = FS.removeContents(of: packagesDir)
            case .extracted:
                freed = FS.removeContents(of: extractedDir)
            case .everything:
                freed = FS.removeContents(of: documents)
                    + FS.cleanTemporaryData(documents: documents, extractedDir: extractedDir)
            }
            return L("Deleted · \(formatBytes(freed)) freed", "Gelöscht · \(formatBytes(freed)) frei")
        }
    }

    func cleanUp() {
        guard !isExtracting else { return }
        let documents = documents, extractedDir = extractedDir, packagesDir = packagesDir
        let inUse = GameLibrary.shared.foldersInUse, building = GameLibrary.shared.isBuilding
        perform(L("Cleaning …", "Bereinige …")) {
            let freed = FS.cleanTemporaryData(documents: documents, extractedDir: extractedDir)
            // Doppelte Pakete und Ordner (Byte für Byte gleich): eins bleibt immer
            let packages = Duplicates.remove(in: packagesDir)
            let folders = building ? (count: 0, freed: Int64(0)) : Duplicates.remove(in: extractedDir, inUse: inUse)
            let count = packages.count + folders.count, all = formatBytes(freed + packages.freed + folders.freed)
            let doubles = count == 0 ? "" : count == 1 ? L(" · 1 duplicate", " · 1 Duplikat") : L(" · \(count) duplicates", " · \(count) Duplikate")
            return L("Cleaned · \(all) freed", "Bereinigt · \(all) frei") + doubles
        }
    }

    // MARK: - In „Dateien“ verschieben / kopieren

    func export(_ urls: [URL], asCopy: Bool) {
        guard !urls.isEmpty, !isExtracting else { return }
        exportRequest = ExportRequest(urls: urls, asCopy: asCopy)
    }

    func exportFinished(_ request: ExportRequest, success: Bool) {
        exportRequest = nil
        if success {
            toast = request.asCopy ? L("Copied to Files", "In Dateien kopiert") : L("Moved to Files", "In Dateien verschoben")
        }
        refresh()
    }
}
