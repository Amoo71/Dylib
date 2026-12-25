import SwiftUI

/// Kleine Fenster der Einstellungen. Sie hängen an RootView: ein Themewechsel baut die Tabs neu auf, das Fenster bleibt offen.
enum SettingsPanel: String, Identifiable, CaseIterable {
    case appearance, storage, keys, extraction, games, updates, system, engine
    var id: String { rawValue }

    var title: String {
        switch self {
        case .appearance: return L("Appearance", "Darstellung")
        case .storage: return L("Storage", "Speicher")
        case .keys: return "Keys & RomFS"
        case .extraction: return L("Extraction", "Entpacken")
        case .games: return "Games"
        case .updates: return "Updates"
        case .system: return "System"
        case .engine: return "Engine"
        }
    }

    var icon: String {
        switch self {
        case .appearance: return "paintpalette.fill"
        case .storage: return "internaldrive.fill"
        case .keys: return "key.fill"
        case .extraction: return "archivebox.fill"
        case .games: return "gamecontroller.fill"
        case .updates: return "arrow.down.app.fill"
        case .system: return "memorychip.fill"
        case .engine: return "cpu.fill"
        }
    }

    var color: Color {
        switch self {
        case .appearance: return .pink
        case .storage: return .teal
        case .keys: return .green
        case .extraction: return .orange
        case .games: return .blue
        case .updates: return .indigo
        case .system: return .purple
        case .engine: return .gray
        }
    }
}

@MainActor
final class SettingsRouter: ObservableObject {
    static let shared = SettingsRouter()
    @Published var panel: SettingsPanel?

    /// Dateiauswahl, Update-Blatt und Meldungen gehören RootView und gehen nicht auf, solange ein Fenster offen ist:
    /// erst schließen, dann ausführen.
    func afterClosing(_ action: @escaping @MainActor () -> Void) {
        guard panel != nil else { action(); return }
        panel = nil
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            action()
        }
    }
}

/// Tab „Settings“: Übersicht mit Kacheln, Details in kleinen Fenstern.
struct SettingsView: View {
    @EnvironmentObject private var store: FileStore
    @EnvironmentObject private var updater: UpdateManager
    @AppStorage(FileStore.decryptKey) private var decrypt = true
    @AppStorage(FileStore.deleteAfterExtractKey) private var deleteAfterExtract = false
    @AppStorage(GameLibrary.autoBuildKey) private var autoBuild = true

    private static let profileCount = GameBuilder.profileIndex.values.filter { $0.status == "ok" }.count

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Button { open(.storage) } label: { StorageCard() }
                        .buttonStyle(TilePress())
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 14) {
                        ForEach(SettingsPanel.allCases.filter { $0 != .storage && ($0 != .updates || updater.isEnabled) }) { panel in
                            Button { open(panel) } label: {
                                SettingsTile(title: panel.title, value: value(panel), icon: panel.icon, color: panel.color,
                                             badge: panel == .updates && updater.phase == .available)
                            }
                            .buttonStyle(TilePress())
                        }
                        NavigationLink {
                            SupportedGamesView()
                        } label: {
                            SettingsTile(title: L("Game profiles", "Spielprofile"), value: L("\(Self.profileCount) native", "\(Self.profileCount) nativ"),
                                         icon: "list.bullet.rectangle.fill", color: .cyan)
                        }
                        .buttonStyle(TilePress())
                    }
                    Text("NSPiOS \(updater.currentVersion) · Build \(updater.currentBuild)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.top, 6)
                }
                .padding(16)
            }
            .background { AmbientBackground() }
            .navigationTitle(L("Settings", "Einstellungen"))
            .refreshable { store.refresh() }
            .jobInset()
        }
    }

    private func open(_ panel: SettingsPanel) { SettingsRouter.shared.panel = panel }

    private func value(_ panel: SettingsPanel) -> String {
        switch panel {
        case .appearance: return "\(AppTheme.current.title) · \(AppLanguage.current.title)"
        case .storage: return ""
        case .keys: return store.keyCount > 0 ? L("\(store.keyCount) keys", "\(store.keyCount) Keys") + (decrypt ? " · RomFS" : "") : L("prod.keys missing", "prod.keys fehlt")
        case .extraction: return deleteAfterExtract ? L("Deletes package after", "Löscht Paket danach") : L("Keeps package", "Behält Paket")
        case .games: return autoBuild ? L("Builds automatically", "Baut automatisch") : L("Builds manually", "Baut von Hand")
        case .updates:
            switch updater.phase {
            case .available: return L("\(updater.latest?.version ?? "") available", "\(updater.latest?.version ?? "") verfügbar")
            case .installed: return L("Restart to update", "Neu starten")
            case .checking: return L("Checking …", "Suche …")
            case .installing: return L("Installing …", "Installiere …")
            case .failed: return L("Check failed", "Suche fehlgeschlagen")
            default: return updater.currentVersion
            }
        case .system: return L("Memory for games", "Speicher für Spiele")
        case .engine: return L("Self-test", "Selbsttest")
        }
    }
}

// MARK: - Übersicht

private struct StorageCard: View {
    @EnvironmentObject private var store: FileStore

    private var usedFraction: Double {
        let total = Double(store.usedBytes + store.freeBytes)
        return total > 0 ? Double(store.usedBytes) / total : 0
    }

    var body: some View {
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.1), lineWidth: 9)
                Circle()
                    .trim(from: 0, to: max(usedFraction, 0.004))
                    .stroke(
                        AngularGradient(colors: [Theme.violet, Theme.accent, Theme.violet], center: .center),
                        style: StrokeStyle(lineWidth: 9, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth(duration: 0.6), value: usedFraction)
                Image(systemName: "internaldrive.fill").foregroundStyle(.secondary)
            }
            .frame(width: 68, height: 68)

            VStack(alignment: .leading, spacing: 4) {
                Text(formatBytes(store.usedBytes))
                    .font(.title2.weight(.bold).monospacedDigit())
                Text(L("\(formatBytes(store.freeBytes)) free", "\(formatBytes(store.freeBytes)) frei"))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Label("\(store.packages.count)", systemImage: "shippingbox.fill").foregroundStyle(Theme.violet)
                    Label("\(store.extracted.count)", systemImage: "folder.fill").foregroundStyle(Theme.accent)
                }
                .font(.subheadline.monospacedDigit())
                .labelStyle(CompactLabelStyle())
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(18)
        .glassCard(radius: 28)
        .contentShape(.rect)
    }
}

private struct SettingsTile: View {
    let title: String
    let value: String
    let icon: String
    let color: Color
    var badge = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(color.gradient, in: .circle)
                Spacer(minLength: 0)
                if badge { Circle().fill(Theme.accent).frame(width: 10, height: 10) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
                Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .glassCard(radius: 26)
        .contentShape(.rect)
    }
}

/// Kachel gibt beim Antippen nach.
private struct TilePress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(duration: 0.25, bounce: 0.3), value: configuration.isPressed)
    }
}

// MARK: - Bausteine

/// Farbiges Symbol wie in den iOS-Einstellungen.
struct SettingIcon: View {
    let icon: String
    let color: Color

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .background(color.gradient, in: .rect(cornerRadius: 8))
    }
}

struct SettingLabel: View {
    let title: String
    let icon: String
    let color: Color

    init(_ title: String, icon: String, color: Color) {
        self.title = title
        self.icon = icon
        self.color = color
    }

    var body: some View {
        HStack(spacing: 12) {
            SettingIcon(icon: icon, color: color)
            Text(title)
        }
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.caption)
            configuration.title
        }
    }
}

/// Vorschau-Kreis für ein Theme.
struct ThemeSwatch: View {
    let theme: AppTheme
    let customHex: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(fill)
                    if theme == .rain {
                        Image(systemName: "cloud.rain.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .frame(width: 44, height: 44)
                .overlay {
                    Circle().strokeBorder(selected ? Theme.accent : Color.primary.opacity(0.15), lineWidth: selected ? 3 : 1)
                }
                .scaleEffect(selected ? 1.06 : 1)

                Text(theme.title)
                    .font(.caption2.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
            }
        }
        .buttonStyle(.plain)
    }

    private var fill: AnyShapeStyle {
        switch theme {
        case .dark:
            return AnyShapeStyle(LinearGradient(colors: [Color(red: 0.16, green: 0.07, blue: 0.30), Color(red: 0.02, green: 0.03, blue: 0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
        case .light:
            return AnyShapeStyle(LinearGradient(colors: [.white, Color(red: 0.88, green: 0.92, blue: 1.0)], startPoint: .topLeading, endPoint: .bottomTrailing))
        case .custom:
            let c = Color(hex: customHex) ?? .orange
            return AnyShapeStyle(LinearGradient(colors: [c, c.mix(with: .black, by: 0.55)], startPoint: .topLeading, endPoint: .bottomTrailing))
        case .rain:
            return AnyShapeStyle(LinearGradient(colors: [Color(red: 0.2, green: 0.28, blue: 0.4), Color(red: 0.05, green: 0.07, blue: 0.11)], startPoint: .top, endPoint: .bottom))
        default:
            return AnyShapeStyle(LinearGradient(colors: theme.palette?.swatch ?? [.gray, .black], startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }
}
