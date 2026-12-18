import SwiftUI
import UniformTypeIdentifiers

/// Mods eines Spiels: importieren (ZIP, Ordner, .pchtxt/.ips, Cheat-.txt), an/aus, löschen.
/// nxnative: romfs/Code-Patches brauchen einen Neubau (Code ist signiert), Cheats gelten beim nächsten Start.
/// MeloNX: wird beim Start in MeloNX' Mod-Ordner übernommen.
struct ModsSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var builder = GameBuilder.shared
    @State private var mods: [GameMod] = []
    @State private var importing = false
    @State private var error: String?
    @State private var dirty = false

    private var needsRebuild: Bool { dirty && !game.isMeloNX }

    var body: some View {
        NavigationStack {
            List {
                if mods.isEmpty {
                    Text(L("No mods yet. Import a mod (ZIP or folder with romfs/ or exefs/), a .pchtxt/.ips patch (e.g. 60 fps) or an Atmosphère cheat file.",
                           "Noch keine Mods. Importiere einen Mod (ZIP oder Ordner mit romfs/ oder exefs/), einen .pchtxt/.ips-Patch (z. B. 60 fps) oder eine Atmosphère-Cheat-Datei."))
                        .foregroundStyle(.secondary)
                        .listRowBackground(Theme.rowBackground)
                }
                Section {
                    ForEach(mods) { mod in
                        Toggle(isOn: Binding(
                            get: { mod.enabled },
                            set: { ModStore.setEnabled(game.titleID, mod.name, $0); reload(); dirty = true }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mod.name).font(.body.weight(.medium)).lineLimit(2)
                                Text(mod.summary).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tint(Theme.accent)
                        .swipeActions {
                            Button(role: .destructive) {
                                ModStore.delete(game.titleID, mod.name); reload(); dirty = true
                            } label: { Label(L("Delete", "Löschen"), systemImage: "trash") }
                        }
                    }
                } footer: {
                    Text(game.isMeloNX
                         ? L("MeloNX loads romfs, exefs patches and cheats itself (Ryujinx format). Changes apply at the next start.",
                             "MeloNX lädt romfs, exefs-Patches und Cheats selbst (Ryujinx-Format). Änderungen gelten beim nächsten Start.")
                         : L("Code patches and romfs mods are built into the game (the code is signed on iPhone) – rebuild after changes. Cheats may only change data, not code; they apply at the next start.",
                             "Code-Patches und romfs-Mods werden ins Spiel eingebaut (der Code ist auf dem iPhone signiert) – nach Änderungen neu bauen. Cheats dürfen nur Daten ändern, keinen Code; sie gelten beim nächsten Start."))
                }
                .listRowBackground(Theme.rowBackground)

                if needsRebuild {
                    Section {
                        Button {
                            Task { await library.rebuild(library.game(game.titleID) ?? game, recapture: false) }
                            dismiss()
                        } label: {
                            Label(L("Rebuild with these mods", "Mit diesen Mods neu bauen"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(builder.running)
                    }
                    .listRowBackground(Theme.rowBackground)
                }
            }
            .scrollContentBackground(.hidden)
            .background { AmbientBackground() }
            .navigationTitle("Mods · \(game.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Close", "Schließen")) { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { importing = true } label: { Image(systemName: "plus") }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.zip, .folder, .data], allowsMultipleSelection: true) { result in
                guard case .success(let urls) = result else { return }
                var failures: [String] = []
                for url in urls {
                    do { try ModStore.importMod(game.titleID, from: url) } catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                }
                if !failures.isEmpty { error = failures.joined(separator: "\n\n") }
                reload(); dirty = true
            }
            .alert(L("Import failed", "Import fehlgeschlagen"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
            .onAppear(perform: reload)
            .onDisappear {
                if game.isMeloNX { ModStore.syncMeloNX(game) }
            }
        }
    }

    private func reload() { mods = ModStore.list(game.titleID) }
}

/// Spiele für MeloNX: jedes Basisspiel unter Pakete (NSP/XCI), auch ohne nxnative-Profil.
struct AddMeloNXSheet: View {
    @EnvironmentObject private var store: FileStore
    @ObservedObject private var melonx = MeloNX.shared
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.dismiss) private var dismiss

    private struct Found: Identifiable {
        let item: FileItem
        let titleID: String
        var id: URL { item.url }
    }

    @State private var scanning = true
    @State private var found: [Found] = []

    var body: some View {
        NavigationStack {
            List {
                if !melonx.isInstalled {
                    Section {
                        Label(L("MeloNX is not installed yet.", "MeloNX ist noch nicht installiert."), systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button {
                            Task { await melonx.install() }
                        } label: {
                            Label(melonx.busy ?? L("Install MeloNX \(MeloNX.version)", "MeloNX \(MeloNX.version) installieren"), systemImage: "arrow.down.circle")
                        }
                        .disabled(melonx.busy != nil)
                    }
                    .listRowBackground(Theme.rowBackground)
                }
                Section {
                    if scanning {
                        HStack(spacing: 12) { ProgressView(); Text(L("Looking through your packages …", "Durchsuche deine Pakete …")).foregroundStyle(.secondary) }
                    } else if found.isEmpty {
                        Text(L("No base game under Packages. Import an NSP/XCI first.", "Kein Basisspiel unter Pakete. Importiere zuerst ein NSP/XCI."))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(found) { game in
                        Button {
                            Task { await library.addToMeloNX(package: game.item.url, titleID: game.titleID) }
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(GameBuilder.profileIndex[game.titleID]?.name ?? game.item.name).font(.body.weight(.medium)).lineLimit(2)
                                Text("\(game.titleID) · \(game.item.url.pathExtension.uppercased())")
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        .tint(.primary)
                        .disabled(!melonx.isInstalled || library.game(game.titleID) != nil)
                    }
                } footer: {
                    Text(L("MeloNX emulates the Switch (needs JIT in LiveContainer and the Switch firmware, installed once in MeloNX). Updates and DLC you import later are added automatically.",
                           "MeloNX emuliert die Switch (braucht JIT in LiveContainer und die Switch-Firmware, einmal in MeloNX installiert). Updates und DLC, die du später importierst, kommen automatisch dazu."))
                }
                .listRowBackground(Theme.rowBackground)
            }
            .scrollContentBackground(.hidden)
            .background { AmbientBackground() }
            .navigationTitle(L("Play with MeloNX", "Mit MeloNX spielen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("Close", "Schließen")) { dismiss() } }
            }
            .task { await scan() }
        }
    }

    private func scan() async {
        let packages = store.packages
        let result = await Task.detached(priority: .userInitiated) { () -> [Found] in
            guard let keys = KeyStore.load() else { return [] }
            var list: [Found] = []
            for item in packages {
                if let base = PackageReader.contents(of: item.url, keys: keys).first(where: { $0.type == 0x80 }) {
                    list.append(Found(item: item, titleID: String(format: "%016llX", base.titleID)))
                }
            }
            return list
        }.value
        found = result
        scanning = false
    }
}
