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

    /// Bytes per second since the start.
    var speed: Double {
        let elapsed = Date().timeIntervalSince(startedAt)
        return elapsed > 0.25 ? Double(done) / elapsed : 0
    }

    /// Estimated time left in seconds.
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

    /// Number of keys loaded from prod.keys (0 = none).
    @Published private(set) var keyCount = 0

    @Published private(set) var packages: [FileItem] = []
    @Published private(set) var extracted: [FileItem] = []
    @Published private(set) var usedBytes: Int64 = 0
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var queuedCount = 0
    /// Raised with every refresh so that folder views reload.
    @Published private(set) var revision = 0
    /// Counter for haptic feedback after successful unpacking.
    @Published private(set) var completedCount = 0

    @Published var job: ExtractionJob?
    @Published var busy: String?
    @Published var toast: String?
    @Published var alert: AlertMessage?
    @Published var exportRequest: ExportRequest?
    @Published var inspected: FileItem?
    /// Base game an update is being chosen for ("Unpack with update …").
    @Published var mergeBase: FileItem?

    // Import dialog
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
        /// `true` = create the RomFS afterwards from an NCA file/folder.
        var romfsOnly = false
        /// Update package: merge base game + update into one folder at the update's state.
        var update: URL? = nil
        /// After a successful merge: folder of the result (e.g. rebuild the game).
        var then: (@MainActor @Sendable (URL) -> Void)? = nil
        /// Without a base package: unchanged data from the RomFS folder of the installed game.
        var installedRomFS: URL? = nil
        /// DLC: (game ID, DLC ID), content goes to Games/<ID>/dlc/<DLC ID>/romfs.
        var dlc: (game: String, ids: [String])? = nil
        /// Xbox 360 game or its app (MCLA.swift)
        var recomp = false
    }

    private var pending: [PendingExtraction] = []
    private var watchers: [DirectoryWatcher] = []
    private var refreshTask: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Updates already scheduled in this session ("<TID>-<version>")
    private var updatesInFlight: Set<String> = []
    /// Updates whose base game may still be unpacking: try again as soon as the queue is empty.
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

    // MARK: - Loading

    private func ensureDirectories() {
        var created = false
        for dir in [packagesDir, extractedDir] where !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            created = true
        }
        if created || watchers.isEmpty { startWatching() }
    }

    /// Watch folders → deleting/moving (also in the Files app) shows up everywhere at once.
    private func startWatching() {
        watchers = [documents, packagesDir, extractedDir].compactMap { url in
            DirectoryWatcher(url: url) { [weak self] in self?.scheduleRefresh() }
        }
    }

    /// Combines quick series of changes into one refresh.
    func scheduleRefresh() {
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    func refresh() {
        // If a count is already running (all files, tens of thousands for Outlast), redo it exactly once afterwards instead of several at a time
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
        // Close open views of deleted files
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

    /// Copies NSP/XCI files into the app folder "NSP" (an instant clone on APFS).
    func importFiles(_ all: [URL], extractAfterwards: Bool) {
        let urls = takeRecomp(all)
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
                        // Base game with update: do not unpack it separately, unless the profile needs it as well (Wonder)
                        meta.type == 0x80 && updatedTitles.contains(meta.titleID)
                            && !Self.profileNeedsBaseToo(meta.titleID)
                    }) {
                    skip.insert(url)
                }
                // Base game alone, but the profile was made for an update: do not build, wait for the update
                // (the package stays under Packages; when the update arrives, both are merged and built automatically)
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
        // Automatic: unpack games (NSPiOS then builds each one that can run natively). Unpacking updates alone is
        // pointless (changes only): autoInstallUpdates applies those
        let auto = keyCount > 0 && UserDefaults.standard.bool(forKey: GameLibrary.autoBuildKey)
        if extract || auto {
            for url in imported where !updates.contains(url) { enqueueExtraction(of: url) }
        }
        refresh()
        autoInstallUpdates(touching: imported)
    }

    /// Base game without an update in the package whose profile was made for an update (and the update is nowhere yet):
    /// note text, otherwise nil. Only for automatic unpacking; "Unpack" by hand still works.
    nonisolated static func waitsForUpdate(_ url: URL, keys: KeySet, updatedTitles: Set<UInt64>) -> String? {
        let metas = PackageReader.contents(of: url, keys: keys)
        let incomplete = PackageReader.titlesNeedingUpdate(url, keys: keys)
        for meta in metas where meta.type == 0x80 && !updatedTitles.contains(meta.titleID)
            && !metas.contains(where: { $0.isUpdate && $0.baseTitleID == meta.titleID }) {
            let tidHex = String(format: "%016llX", meta.titleID)
            if incomplete.contains(meta.titleID) {
                return "\(GameBuilder.profileIndex[tidHex]?.name ?? url.deletingPathExtension().lastPathComponent): \(NCAError.baseNeedsUpdate.localizedDescription)"
            }
            // If the profile also needs the base game itself (Wonder), it is unpacked right away as before
            guard let profile = GameBuilder.profileIndex[tidHex], profile.version > 0,
                  !profileNeedsBaseToo(meta.titleID) else { continue }
            let wanted = profile.versionName.isEmpty ? "v\(profile.version)" : "\(profile.versionName) (v\(profile.version))"
            return L("\(profile.name): the profile is made for update \(wanted). Import that update – base game and update are then merged and built automatically.",
                     "\(profile.name): Das Profil ist für Update \(wanted) gemacht. Importiere dieses Update – Basisspiel und Update werden dann automatisch zusammengeführt und gebaut.")
        }
        return nil
    }

    /// "Unpack directly": updates, DLC and base games waiting for their update need a copy under Packages
    /// (for merging) and go through the normal import. Everything else is unpacked directly.
    func extractDirect(_ all: [URL]) {
        let urls = takeRecomp(all)
        guard !urls.isEmpty else { return }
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
            let incomplete = urls.reduce(into: [URL: Set<UInt64>]()) { found, url in
                let scoped = url.startAccessingSecurityScopedResource()
                found[url] = PackageReader.titlesNeedingUpdate(url, keys: keys)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            for list in metas.values { for m in list where m.isUpdate { updatedTitles.insert(m.baseTitleID) } }
            for url in urls {
                let list = metas[url] ?? []
                let needsPackage = list.contains { $0.isUpdate || $0.isDLC } || incomplete[url]?.isEmpty == false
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

    /// Does the profile need base game AND update at the same time (shader tables from both, e.g. Super Mario Bros. Wonder)?
    nonisolated static func profileNeedsBaseToo(_ titleID: UInt64) -> Bool {
        let versions = GameBuilder.profileIndex[String(format: "%016llX", titleID)]?.shaderVersions ?? []
        return versions.count > 1 && versions.contains(0)
    }

    /// Is the package an update or DLC (CNMT type Patch / AddOnContent)? Only reads the small CNMT NCA.
    nonisolated static func isAddOnPackage(_ url: URL) -> Bool {
        guard let keys = KeyStore.load() else { return false }
        let contents = PackageReader.contents(of: url, keys: keys)
        return !contents.isEmpty && contents.allSatisfy { $0.isUpdate || $0.isDLC }
    }

    // MARK: - Applying updates automatically

    /// After an import: if there is a newer update for a game and the base game is under Packages, both are
    /// merged and the game is rebuilt (saves stay). Not in the Games tab yet → it is added.
    /// `force`: merge even if the library says the game already has this state (the user chose "Unpack").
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

    /// When the app opens: if an update under Packages (also in the same NSP/XCI as the game) is newer than the state
    /// of a game in the Games tab, it is applied, even without a new import.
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
        // DLC: store the content under the game, rebuild the game (or take it along when adding)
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
        // "On its way" only counts while something is really running: after an error or cancellation it may be tried again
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
            // already on its way (e.g. when the app is opened again)
            let key = "\(tidHex)-\(update.version)"
            guard !updatesInFlight.contains(key) || force else { continue }
            updatesInFlight.insert(key)
            let name = library.game(tidHex)?.name ?? GameBuilder.profileIndex[tidHex]?.name ?? tidHex
            let then: @MainActor @Sendable (URL) -> Void = { folder in
                self.finishUpdate(tidHex: tidHex, folder: folder)
            }
            guard let baseURL = metas.first(where: { $0.value.contains { $0.type == 0x80 && $0.titleID == tid } })?.key else {
                // No base package any more: an existing RomFS of the base game provides the unchanged data (verified by
                // checksums): first an unpacked base folder (v0), then the game's source folder, then the installed app
                if let romfs = baseRomFS(tidHex) {
                    toast = L("Update v\(update.version) for \(name) – installing on the existing game files",
                              "Update v\(update.version) für \(name) – wird auf die vorhandenen Spieldateien gespielt")
                    enqueueUpdateOnInstalled(update: updateURL, installedRomFS: romfs, then: then)
                    continue
                }
                updatesInFlight.remove(key)   // nothing started: when the base game arrives, it continues at once
                // If something is still unpacking (e.g. the base game as NUP or directly): check again afterwards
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
            // If the profile needs shaders from further updates that are here: merge those first (only make them available)
            let needed = GameBuilder.profileIndex[tidHex]?.shaderVersions ?? []
            let have = Set(GameLibrary.availablePrograms(in: extractedDir, allVersions: true).filter { $0.titleID == tidHex }.map(\.version))
            for (otherURL, other) in updates where other.version != update.version && needed.contains(other.version) && !have.contains(other.version) {
                enqueueMerged(base: baseURL, update: otherURL)
            }
            toast = L("Update v\(update.version) for \(name) – installing", "Update v\(update.version) für \(name) – wird eingespielt")
            enqueueMerged(base: baseURL, update: updateURL, then: then)
        }
    }

    /// Unchanged RomFS of the base game if the package is missing (preferably version 0).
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

    /// After merging: rebuild the game (saves stay) or add it, clean up the old folder.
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
                // clean up the old folder once the game is built from the new one
                if library.game(tidHex)?.state != .failed,
                   !program.extraVersions.contains(game.version ?? 0),   // the profile still needs this version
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

    /// File handed to the app through "Open in …" / sharing.
    func handleOpenedURL(_ url: URL) {
        guard url.isFileURL else { return }
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        if MCLA.mayTake(url) {
            _ = takeRecomp([url])
        } else if url.resolvingSymlinksInPath().path.hasPrefix(inbox.resolvingSymlinksInPath().path) {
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

    // MARK: - Unpacking

    func enqueueExtraction(of url: URL, securityScoped: Bool = false) {
        if !securityScoped, keyCount > 0, packages.contains(where: { $0.url == url }) {
            if Self.isAddOnPackage(url) {
                autoInstallUpdates(touching: [url])
                return
            }
            // Game + update in the same NSP/XCI: unpack at the update's state (otherwise only base game v0 would come out).
            // If the profile also needs the base game, it is unpacked separately as well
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
        // Base game whose profile needs an update: keep the package (the update is merged with it later)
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

    /// Create RomFS/ExeFS afterwards from an NCA file or an unpacked folder.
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

    /// Unpack base game + update: RomFS with the update applied, ExeFS from the update.
    /// Apply an update directly to the installed game (without the base package).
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

    /// Unpack a DLC package and store it with the game; the game is rebuilt afterwards.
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

    /// A base game that is only complete with its update was to be unpacked alone: if the update is under Packages, both are merged.
    private func mergeWithUpdate(_ source: URL) async -> Bool {
        let others = packages.map(\.url).filter { $0 != source }
        let found = await Task.detached(priority: .userInitiated) { () -> Bool in
            guard let keys = KeyStore.load() else { return false }
            let titles = PackageReader.titlesNeedingUpdate(source, keys: keys)
            return others.contains { PackageReader.contents(of: $0, keys: keys).contains { $0.isUpdate && titles.contains($0.baseTitleID) } }
        }.value
        guard found else { return false }
        withAnimation(.smooth) { job = nil }
        refresh()
        if pending.isEmpty { endBackgroundWork() } else { startNextIfIdle() }
        autoInstallUpdates(touching: [source], force: true)
        return true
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

    /// ISO, ZIP, IPA, RAR, 7z and folders are no Switch packages: they are recognised by their content and installed
    /// directly, without a copy under Packages. Returns the rest.
    func takeRecomp(_ urls: [URL]) -> [URL] {
        let mine = urls.filter { MCLA.mayTake($0) }
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true).resolvingSymlinksInPath().path + "/"
        for url in mine {
            // "Open in …" leaves a copy in the inbox
            pending.append(PendingExtraction(source: url, securityScoped: true, deleteSource: url.resolvingSymlinksInPath().path.hasPrefix(inbox),
                                             options: PackageReader.ExtractOptions(), recomp: true))
        }
        if !mine.isEmpty {
            queuedCount = pending.count
            startNextIfIdle()
        }
        return urls.filter { !mine.contains($0) }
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
            // wait a moment: the game just unpacked is still being added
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

        if next.recomp {
            startRecompJob(next, flag: flag)
            return
        }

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
                    // Read external files (iCloud, USB, SMB) in a coordinated way → they may have to be downloaded first.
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
            if case .failure(NCAError.baseNeedsUpdate) = outcome, !next.securityScoped, await self.mergeWithUpdate(next.source) { return }
            await self.finishJob(name: next.source.lastPathComponent, folder: finalURL.lastPathComponent, outcome: outcome)
            if case .success = outcome {
                await MainActor.run { GameLibrary.shared.autoAdd(folder: finalURL) }   // can run natively → build automatically
            }
        }
    }

    /// NUP container (base game, updates, DLC, unencrypted): unpack the newest version as loose files, further versions the
    /// profile needs for its shaders next to it, DLC directly under the game. Then add/build automatically.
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
            // Progress comes from the file nup.py writes; cancelling works through a file nup.py checks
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
                // Further versions for the profile's shader tables (e.g. base game + update)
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
                GameLibrary.shared.autoAdd(folder: first)   // can run natively → build automatically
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
                // Per DLC: romfs_<DLC ID> → Games/<ID>/dlc/<DLC ID>/romfs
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

    private func startRecompJob(_ next: PendingExtraction, flag: CancelFlag) {
        let source = next.source, library = GameLibrary.shared
        guard let folders = library.recompFolders() else {
            finishRecompJob(source, .failure(RecompError.needsLiveContainer))
            return
        }
        library.recompBusy = true
        Task.detached(priority: .userInitiated) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let report: (UInt64, UInt64, String) -> Void = { done, total, file in
                Task { @MainActor in self.updateProgress(flag: flag, done: done, total: total, file: file) }
            }
            MCLA.clearWork(folders.work, data: folders.data)
            // Coordinated: a file that is still in iCloud is loaded first
            var outcome: Result<MCLA.Outcome, Error> = .failure(RecompError.unreadable(source.lastPathComponent))
            var problem: NSError?
            NSFileCoordinator().coordinate(readingItemAt: source, options: [.withoutChanges], error: &problem) { url in
                outcome = Result {
                    try MCLA.unpack(url, to: folders.data, work: folders.work, free: FS.freeSpace(),
                                    cancelled: { flag.isCancelled }, progress: report)
                }
            }
            if let problem { outcome = .failure(problem) }
            if case .success(.engine(let app)) = outcome {
                do { try await library.installRecompEngine(app) } catch { outcome = .failure(error) }
            }
            MCLA.clearWork(folders.work, data: folders.data)
            if next.deleteSource, case .success = outcome { try? FileManager.default.removeItem(at: source) }
            let result = outcome
            await MainActor.run { self.finishRecompJob(source, result) }
        }
    }

    private func finishRecompJob(_ source: URL, _ outcome: Result<MCLA.Outcome, Error>) {
        let library = GameLibrary.shared
        library.recompBusy = false
        withAnimation(.smooth) { job = nil }
        switch outcome {
        case .success:
            completedCount += 1
            library.updateRecomp()
            toast = library.game(MCLA.titleID)?.lastError ?? L("\(MCLA.name) is ready", "\(MCLA.name) ist bereit")
        case .failure(PackageError.cancelled):
            toast = L("Cancelled", "Abgebrochen")
        case .failure(let error):
            alert = AlertMessage(title: L("Import failed", "Import fehlgeschlagen"), message: "\(source.lastPathComponent)\n\n\(error.localizedDescription)")
        }
        refresh()
        if pending.isEmpty { endBackgroundWork() } else { startNextIfIdle() }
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
                // Move the result (romfs/, exefs/, control/ …) to the target folder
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
        // Show at most five times per second: every change redraws all tabs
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
                var title = L("Extraction failed", "Entpacken fehlgeschlagen")
                if case NCAError.baseNeedsUpdate = error { title = L("Update needed", "Update nötig") }
                alert = AlertMessage(title: title, message: "\(name)\n\n\(error.localizedDescription)")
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

    // MARK: - Managing

    private var isExtracting: Bool {
        if job != nil {
            alert = AlertMessage(title: L("Please wait", "Bitte warten"), message: L("Extraction in progress.", "Es wird gerade entpackt."))
            return true
        }
        return false
    }

    /// Does file work in the background and shows a message afterwards.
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
            // Duplicate packages and folders (identical byte for byte): one always stays
            let packages = Duplicates.remove(in: packagesDir)
            let folders = building ? (count: 0, freed: Int64(0)) : Duplicates.remove(in: extractedDir, inUse: inUse)
            let count = packages.count + folders.count, all = formatBytes(freed + packages.freed + folders.freed)
            let doubles = count == 0 ? "" : count == 1 ? L(" · 1 duplicate", " · 1 Duplikat") : L(" · \(count) duplicates", " · \(count) Duplikate")
            return L("Cleaned · \(all) freed", "Bereinigt · \(all) frei") + doubles
        }
    }

    // MARK: - Move / copy to "Files"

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
