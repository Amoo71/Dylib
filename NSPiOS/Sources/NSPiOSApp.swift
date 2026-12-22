import SwiftUI
import Foundation

@main
struct NSPiOSApp: App {
    @StateObject private var store = FileStore()
    @StateObject private var updater = UpdateManager()

    var body: some Scene {
        WindowGroup {
            RootView()
                #if targetEnvironment(simulator)
                .task {   // scripts/ui_shots.sh: -demoPanel appearance
                    guard let name = UserDefaults.standard.string(forKey: "demoPanel") else { return }
                    try? await Task.sleep(for: .seconds(2))
                    SettingsRouter.shared.panel = SettingsPanel(rawValue: name)
                }
                #endif
                .task { await EngineSelfTest.runFromLaunchArgumentIfRequested() }
                .environmentObject(store)
                .environmentObject(updater)
                .onOpenURL { store.handleOpenedURL($0) }
        }
    }
}

private enum AppTab: Hashable {
    case library, extracted, games, storage
}

struct RootView: View {
    @EnvironmentObject private var store: FileStore
    @EnvironmentObject private var updater: UpdateManager
    @ObservedObject private var gameLibrary = GameLibrary.shared
    @ObservedObject private var router = SettingsRouter.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var tab: AppTab = Self.startTab

    // Theme/Sprache: Änderungen bauen die Oberfläche einmal neu auf
    @AppStorage(Prefs.theme) private var themeRaw = AppTheme.dark.rawValue
    @AppStorage(Prefs.language) private var language = AppLanguage.en.rawValue
    @AppStorage(Prefs.customColor) private var customHex = Theme.defaultCustomHex
    /// Eigene Farbe, mit der die Tabs aufgebaut sind: folgt dem Farbwähler erst, wenn er kurz stillsteht
    @State private var builtHex = Theme.customColor.hexString

    /// Wer schon Spiele hat, will meistens spielen: dann startet die App im Spiele-Tab.
    private static var startTab: AppTab {
        let usual: AppTab = GameLibrary.shared.games.isEmpty ? .library : .games
        #if targetEnvironment(simulator)
        switch UserDefaults.standard.string(forKey: "demoTab") {   // scripts/ui_shots.sh
        case "games": return .games
        case "settings": return .storage
        case "extracted": return .extracted
        case "library": return .library
        default: return usual
        }
        #else
        return usual
        #endif
    }

    var body: some View {
        TabView(selection: $tab) {
            Tab(L("Packages", "Pakete"), systemImage: "shippingbox.fill", value: AppTab.library) {
                LibraryView()
            }
            .badge(store.packages.count)

            Tab(L("Extracted", "Entpackt"), systemImage: "folder.fill", value: AppTab.extracted) {
                ExtractedView()
            }

            Tab("Games", systemImage: "gamecontroller.fill", value: AppTab.games) {
                GamesView()
            }
            .badge(gameLibrary.games.filter { $0.state == .needsCapture }.count)

            Tab(L("Settings", "Einstellungen"), systemImage: "gearshape.fill", value: AppTab.storage) {
                SettingsView()
            }
            .badge(updater.phase == .available ? 1 : 0)
        }
        .id("\(themeRaw)-\(language)-\(builtHex)")
        .task(id: customHex) {
            guard customHex != builtHex else { return }
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { builtHex = customHex }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tint(Theme.accent)
        .preferredColorScheme(Theme.colorScheme)
        .animation(.smooth, value: themeRaw)
        .fileImporter(
            isPresented: $store.showImporter,
            allowedContentTypes: FileTypes.importable,
            allowsMultipleSelection: true
        ) { result in
            store.handleImporterResult(result)
        }
        .sheet(item: $store.exportRequest) { request in
            ExportPicker(urls: request.urls, asCopy: request.asCopy) { success in
                store.exportFinished(request, success: success)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $updater.showSheet) {
            UpdateSheet()
        }
        .sheet(item: $router.panel) { panel in
            SettingsPanelSheet(panel: panel)
        }
        // Zwei Blätter gleichzeitig gehen nicht: offenes Einstellungsfenster zuerst schließen
        .onChange(of: updater.showSheet) { _, show in
            guard show, router.panel != nil else { return }
            updater.showSheet = false
            router.afterClosing { updater.showSheet = true }
        }
        .onChange(of: store.alert?.id) { _, id in
            guard id != nil, router.panel != nil, let alert = store.alert else { return }
            store.alert = nil
            router.afterClosing { store.alert = alert }
        }
        .sheet(item: $store.inspected) { item in
            PackageContentsView(url: item.url)
                .presentationDetents([.medium, .large])
        }
        .alert(
            store.alert?.title ?? "",
            isPresented: Binding(
                get: { store.alert != nil },
                set: { if !$0 { store.alert = nil } }
            ),
            presenting: store.alert
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message.message)
        }
        .overlay(alignment: .top) {
            StatusPill()
        }
        .sensoryFeedback(.success, trigger: store.completedCount)
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active {
                JIT.resume()             // JIT bei StikDebug angefordert? → wartendes Spiel neu bauen
                Task { await GameLibrary.shared.refresh() }   // Shader-Aufnahme fertig? → automatisch fertig bauen
                store.refresh()          // Änderungen aus der Dateien-App übernehmen
                store.checkUpdatesForInstalledGames()   // Update liegt schon da (auch im NSP/XCI des Spiels)? → einspielen
                updater.checkIfDue()
            }
        }
    }
}

/// `-nspios-selftest`: Engine-Selbsttest ausgeben und beenden (für CI im Simulator).
enum EngineSelfTest {
    /// Mods aus RAR/7z: libarchive des Systems laden und ein kleines tar damit entpacken.
    static func archiveSelfTest() throws -> String {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("archive-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let payload = Data("NSPiOS mod\n".utf8)
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) { for (i, b) in text.utf8.enumerated() { header[offset + i] = b } }
        put("mod/romfs/a.txt", at: 0)
        put("0000644", at: 100); put("0000000", at: 108); put("0000000", at: 116)
        put(String(format: "%011o", payload.count), at: 124)
        put("00000000000", at: 136)
        put("        ", at: 148)
        put("0", at: 156)
        put("ustar", at: 257); put("00", at: 263)
        let sum = header.reduce(0) { $0 + Int($1) }
        put(String(format: "%06o", sum), at: 148); header[154] = 0; header[155] = 0x20
        var tar = Data(header) + payload
        tar += Data(count: (512 - payload.count % 512) % 512 + 1024)
        let file = dir.appendingPathComponent("test.tar")
        try tar.write(to: file)
        try Archive.extract(file, to: dir.appendingPathComponent("out"))
        let back = try Data(contentsOf: dir.appendingPathComponent("out/mod/romfs/a.txt"))
        guard back == payload else { throw Archive.Failure.failed("selftest content differs") }
        return "libarchive ok"
    }

    static func runFromLaunchArgumentIfRequested() async {
        if ProcessInfo.processInfo.arguments.contains("-nspios-packtest") {
            let output = await GameBuilder.smokeTest()
            FileHandle.standardOutput.write(Data((output + "\n").utf8))
            fflush(stdout)
            exit(0)
        }
        guard ProcessInfo.processInfo.arguments.contains("-nspios-selftest") else { return }
        let line: String
        FileHandle.standardOutput.write(Data("[selftest] start (native: \(PythonEngine.nativeLibraryPath ?? "missing"))\n".utf8))
        do {
            var result = try await PythonEngine.shared.selfTest()
            result["archive"] = try archiveSelfTest()
            let json = (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            line = "NSPIOS_SELFTEST_OK \(json)"
        } catch {
            line = "NSPIOS_SELFTEST_FAIL \(error.localizedDescription)"
        }
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
        fflush(stdout)
        exit(0)
    }
}
