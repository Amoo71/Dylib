import SwiftUI

/// Ein kleines Fenster der Einstellungen: so hoch wie sein Inhalt, sonst scrollbar.
struct SettingsPanelSheet: View {
    let panel: SettingsPanel
    @AppStorage(Prefs.theme) private var themeRaw = AppTheme.dark.rawValue
    @AppStorage(Prefs.language) private var language = AppLanguage.en.rawValue
    @AppStorage(Prefs.customColor) private var customHex = Theme.defaultCustomHex
    @State private var height: CGFloat = 300

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(panel.title).font(.title3.weight(.bold))
                Spacer()
                Button { SettingsRouter.shared.panel = nil } label: {
                    Image(systemName: "xmark").font(.subheadline.weight(.bold)).frame(width: 20, height: 20)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel(L("Close", "Schließen"))
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 10)
            ScrollView {
                content
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .presentationDetents([.height(min(max(height, 80) + 74, 620)), .large])
        .presentationDragIndicator(.hidden)
        .tint(Theme.accent)
        .preferredColorScheme(Theme.colorScheme)
    }

    @ViewBuilder
    private var content: some View {
        switch panel {
        case .appearance: AppearancePanel(themeRaw: $themeRaw, language: $language, customHex: $customHex)
        case .storage: StoragePanel()
        case .keys: KeysPanel()
        case .extraction: ExtractionPanel()
        case .games: GamesPanel()
        case .updates: UpdatesPanel()
        case .system: SystemPanel()
        case .engine: EnginePanel()
        }
    }
}

/// Gruppe mit Trennlinien zwischen den Zeilen.
struct PanelGroup<Content: View>: View {
    var title: String?
    var footer: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row
                            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                            .padding(.vertical, 8)
                        if row.id != rows.last?.id { Divider().opacity(0.6) }
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(Theme.rowBackground, in: .rect(cornerRadius: 22))
            if let footer {
                Text(footer).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
        }
        .padding(.bottom, 8)
    }
}

/// Zeile zum Antippen
private struct PanelButton<Trailing: View>: View {
    let label: SettingLabel
    let action: () -> Void
    @ViewBuilder let trailing: Trailing

    var body: some View {
        Button(action: action) {
            HStack {
                label
                Spacer(minLength: 8)
                trailing
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

extension PanelButton where Trailing == EmptyView {
    init(label: SettingLabel, action: @escaping () -> Void) {
        self.init(label: label, action: action) { EmptyView() }
    }
}

private struct PanelPicker<Value: Hashable, Options: View>: View {
    let label: SettingLabel
    @Binding var selection: Value
    @ViewBuilder let options: Options

    var body: some View {
        HStack {
            label
            Spacer(minLength: 8)
            Picker("", selection: $selection) { options }
                .labelsHidden()
                .pickerStyle(.menu)
        }
    }
}

// MARK: - Darstellung

private struct AppearancePanel: View {
    @Binding var themeRaw: String
    @Binding var language: String
    @Binding var customHex: String
    @AppStorage(Prefs.wind) private var wind = 0.5
    @AppStorage(GamesLayout.key) private var layout = GamesLayout.cases.rawValue

    private var theme: AppTheme { AppTheme(rawValue: themeRaw) ?? .dark }

    var body: some View {
        VStack(spacing: 6) {
            PanelGroup {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 5), spacing: 14) {
                    ForEach(AppTheme.allCases) { option in
                        ThemeSwatch(theme: option, customHex: customHex, selected: option == theme) {
                            withAnimation(.smooth) { themeRaw = option.rawValue }
                        }
                    }
                }
                .padding(.vertical, 6)
                if theme == .custom {
                    ColorPicker(selection: Binding(
                        get: { Color(hex: customHex) ?? Theme.customColor },
                        set: { customHex = $0.hexString }
                    ), supportsOpacity: false) {
                        SettingLabel(L("Color", "Farbe"), icon: "paintpalette.fill", color: Color(hex: customHex) ?? .orange)
                    }
                }
                if theme == .rain {
                    HStack(spacing: 12) {
                        SettingIcon(icon: "wind", color: .cyan)
                        Slider(value: $wind, in: 0...1)
                    }
                }
            }
            PanelGroup {
                PanelPicker(label: SettingLabel(L("Games view", "Spiele-Ansicht"), icon: "square.stack.3d.down.right.fill", color: .blue), selection: $layout) {
                    ForEach(GamesLayout.allCases) { Text($0.title).tag($0.rawValue) }
                }
                PanelPicker(label: SettingLabel(L("Language", "Sprache"), icon: "globe", color: .indigo), selection: $language) {
                    ForEach(AppLanguage.allCases) { Text($0.title).tag($0.rawValue) }
                }
            }
        }
    }
}

// MARK: - Speicher

private struct StoragePanel: View {
    @EnvironmentObject private var store: FileStore
    @State private var confirmScope: DeleteScope?
    @State private var confirmCaches = false

    private static func cleanGames(_ store: FileStore, caches: Bool = false) {
        Task {
            let freed = await GameLibrary.shared.cleanUpAll(caches: caches)
            if freed > 1_000_000 { store.toast = L("Games: \(formatBytes(freed)) freed", "Spiele: \(formatBytes(freed)) frei") }
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            PanelGroup {
                PanelButton(label: SettingLabel(L("Clean up", "Bereinigen"), icon: "sparkles", color: .teal)) {
                    SettingsRouter.shared.afterClosing {
                        store.cleanUp()
                        Self.cleanGames(store)
                    }
                }
                PanelButton(label: SettingLabel(L("Move all to Files", "Alles in Dateien"), icon: "folder.badge.plus", color: .blue)) {
                    SettingsRouter.shared.afterClosing { store.export(store.extracted.map(\.url), asCopy: false) }
                }
                .disabled(store.extracted.isEmpty)
                .opacity(store.extracted.isEmpty ? 0.45 : 1)
            }
            PanelGroup(title: L("Delete", "Löschen")) {
                delete(L("Packages", "Pakete"), icon: "shippingbox.fill", scope: .packages)
                delete(L("Extracted folders", "Entpackte Ordner"), icon: "folder.fill", scope: .extracted)
                PanelButton(label: SettingLabel(L("Build cache", "Bau-Cache"), icon: "hammer.fill", color: Theme.danger)) { confirmCaches = true }
                delete(L("Everything", "Alles"), icon: "trash.fill", scope: .everything)
            }
        }
        .confirmationDialog(L("Delete build cache?", "Bau-Cache löschen?"), isPresented: $confirmCaches, titleVisibility: .visible) {
            Button(L("Delete", "Löschen"), role: .destructive) {
                SettingsRouter.shared.afterClosing { Self.cleanGames(store, caches: true) }
            }
        } message: {
            Text(L("Games stay installed. The next build translates all shaders again and takes longer.",
                   "Die Spiele bleiben installiert. Der nächste Bau übersetzt alle Shader neu und dauert länger."))
        }
        .confirmationDialog(
            L("Delete?", "Löschen?"),
            isPresented: Binding(get: { confirmScope != nil }, set: { if !$0 { confirmScope = nil } }),
            titleVisibility: .visible,
            presenting: confirmScope
        ) { scope in
            Button(L("Delete", "Löschen"), role: .destructive) {
                SettingsRouter.shared.afterClosing { store.deleteAll(scope) }
            }
        }
    }

    private func delete(_ title: String, icon: String, scope: DeleteScope) -> some View {
        PanelButton(label: SettingLabel(title, icon: icon, color: Theme.danger)) { confirmScope = scope }
    }
}

// MARK: - Keys & RomFS

private struct KeysPanel: View {
    @EnvironmentObject private var store: FileStore
    @AppStorage(FileStore.decryptKey) private var decrypt = true
    @AppStorage(FileStore.keepNCAKey) private var keepNCA = false
    @State private var confirmRemoveKeys = false

    private var hasKeys: Bool { store.keyCount > 0 }

    var body: some View {
        PanelGroup {
            PanelButton(label: SettingLabel("prod.keys", icon: hasKeys ? "key.fill" : "key", color: hasKeys ? .green : .gray)) {
                SettingsRouter.shared.afterClosing { store.requestImport(.keys) }
            } trailing: {
                Text(hasKeys ? "\(store.keyCount)" : L("Load", "Laden"))
                    .foregroundStyle(hasKeys ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.accent))
                    .monospacedDigit()
            }
            if hasKeys {
                PanelButton(label: SettingLabel(L("Remove keys", "Keys entfernen"), icon: "trash.fill", color: Theme.danger)) { confirmRemoveKeys = true }
            }
            Toggle(isOn: $decrypt) {
                SettingLabel("RomFS & ExeFS", icon: "cube.transparent", color: .mint)
            }
            .disabled(!hasKeys)
            Toggle(isOn: $keepNCA) {
                SettingLabel(L("Keep NCAs", "NCAs behalten"), icon: "cube.fill", color: .gray)
            }
            .disabled(!hasKeys || !decrypt)
        }
        .confirmationDialog(L("Remove keys?", "Keys entfernen?"), isPresented: $confirmRemoveKeys, titleVisibility: .visible) {
            Button(L("Remove", "Entfernen"), role: .destructive) { store.removeKeys() }
        }
    }
}

// MARK: - Entpacken

private struct ExtractionPanel: View {
    @AppStorage(FileStore.deleteAfterExtractKey) private var deleteAfterExtract = false
    @AppStorage(FileStore.xciSecureOnlyKey) private var xciSecureOnly = false

    var body: some View {
        PanelGroup {
            Toggle(isOn: $deleteAfterExtract) {
                SettingLabel(L("Delete package after", "Paket danach löschen"), icon: "trash", color: .orange)
            }
            Toggle(isOn: $xciSecureOnly) {
                SettingLabel(L("XCI: game data only", "XCI: nur Spieldaten"), icon: "sdcard.fill", color: .purple)
            }
        }
    }
}

// MARK: - Games

private struct GamesPanel: View {
    @AppStorage(GameLibrary.cleanAfterBuildKey) private var cleanAfterBuild = true
    @AppStorage(GameLibrary.autoBuildKey) private var autoBuild = true
    @AppStorage(GameLibrary.deleteSourceNCAKey) private var deleteSourceNCAs = false

    var body: some View {
        PanelGroup {
            Toggle(isOn: $autoBuild) {
                SettingLabel(L("Build native games automatically", "Native Spiele automatisch bauen"), icon: "wand.and.stars", color: .green)
            }
            Toggle(isOn: $cleanAfterBuild) {
                SettingLabel(L("Clean up after building", "Nach dem Bauen aufräumen"), icon: "sparkles", color: .teal)
            }
            Toggle(isOn: $deleteSourceNCAs) {
                SettingLabel(L("Then delete NCA files", "Danach NCA-Dateien löschen"), icon: "cube.fill", color: .gray)
            }
            .disabled(!cleanAfterBuild)
        }
    }
}

// MARK: - Updates

private struct UpdatesPanel: View {
    @EnvironmentObject private var updater: UpdateManager
    @AppStorage(UpdateManager.autoCheckKey) private var autoCheck = true
    @AppStorage(UpdateManager.autoInstallKey) private var autoInstall = false
    @AppStorage(UpdateManager.methodKey) private var method = ""

    var body: some View {
        PanelGroup {
            PanelButton(label: SettingLabel(title, icon: "arrow.down.app.fill", color: Theme.accent)) {
                switch updater.phase {
                case .installed: updater.restart()
                case .available: updater.showSheet = true   // RootView schließt dieses Fenster zuerst
                default: Task { await updater.check(userInitiated: true) }
                }
            } trailing: {
                status
            }
            .disabled(updater.phase == .checking || updater.phase == .installing)
            Toggle(isOn: $autoCheck) {
                SettingLabel(L("Auto check", "Automatisch suchen"), icon: "clock.arrow.circlepath", color: .blue)
            }
            Toggle(isOn: $autoInstall) {
                SettingLabel(L("Auto install", "Automatisch installieren"), icon: "bolt.fill", color: .yellow)
            }
            .disabled(!autoCheck)
            PanelPicker(label: SettingLabel(L("Install via", "Installieren mit"), icon: "square.and.arrow.down", color: .gray), selection: $method) {
                Text(L("Auto", "Automatisch")).tag("")
                ForEach(updater.availableMethods) { m in
                    Text(m.title).tag(m.rawValue)
                }
            }
        }
    }

    private var title: String {
        switch updater.phase {
        case .installed: return L("Restart to update", "Neu starten")
        case .available: return L("Update to \(updater.latest?.version ?? "")", "Update auf \(updater.latest?.version ?? "")")
        default: return L("Check for updates", "Nach Updates suchen")
        }
    }

    @ViewBuilder
    private var status: some View {
        switch updater.phase {
        case .checking, .installing:
            ProgressView().controlSize(.small)
        case .upToDate:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .available:
            Circle().fill(Theme.accent).frame(width: 9, height: 9)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
        default:
            Text(updater.currentVersion)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Engine

private struct EnginePanel: View {
    @State private var engineStatus: String?
    @State private var engineRunning = false

    var body: some View {
        PanelGroup {
            PanelButton(label: SettingLabel(L("Self-test", "Selbsttest"), icon: "cpu", color: .pink)) {
                engineRunning = true
                engineStatus = nil
                Task {
                    do {
                        let result = try await PythonEngine.shared.selfTest()
                        engineStatus = "Python \(result["python"] ?? "?") · capstone \(result["capstone"] ?? "?") · SPIRV-Cross ✓"
                    } catch {
                        engineStatus = error.localizedDescription
                    }
                    engineRunning = false
                }
            } trailing: {
                if engineRunning { ProgressView().controlSize(.small) }
            }
            .disabled(engineRunning)
            if let engineStatus {
                Text(engineStatus)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(6)
            }
        }
    }
}
