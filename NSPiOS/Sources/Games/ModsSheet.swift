import SwiftUI
import UniformTypeIdentifiers

/// Mods eines Spiels: importieren (ZIP, Ordner, .pchtxt/.ips, Cheat-.txt), an/aus, löschen.
/// nxnative: romfs-Mods und Cheats gelten beim nächsten Start (romfs über DM_ROMFS_OVERLAY), nur Code-Patches
/// brauchen einen Neubau (Code ist signiert).
struct ModsSheet: View {
    let game: GameEntry
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = GameLibrary.shared
    @ObservedObject private var builder = GameBuilder.shared
    @State private var mods: [GameMod] = []
    @State private var importing = false
    @State private var error: String?
    @State private var dirty = false

    private var needsRebuild: Bool { dirty }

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
                            set: { ModStore.setEnabled(game.titleID, mod.name, $0); changed(mod.name) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(mod.name).font(.body.weight(.medium)).lineLimit(2)
                                Text(mod.summary).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .tint(Theme.accent)
                        .swipeActions {
                            Button(role: .destructive) {
                                let code = ModStore.hasCodePatches(game.titleID, mod.name)
                                ModStore.delete(game.titleID, mod.name); changed(nil, code: code)
                            } label: { Label(L("Delete", "Löschen"), systemImage: "trash") }
                        }
                    }
                } footer: {
                    Text(L("romfs mods (files, textures, add-ons) and cheats apply at the next start of the game – no rebuild. Only code patches (.pchtxt/.ips) are built into the game (the code is signed on iPhone).",
                           "romfs-Mods (Dateien, Texturen, Add-ons) und Cheats gelten beim nächsten Spielstart – ohne Neubau. Nur Code-Patches (.pchtxt/.ips) werden ins Spiel eingebaut (der Code ist auf dem iPhone signiert)."))
                }
                .listRowBackground(Theme.rowBackground)

                CommunitySection(game: game, cheatsChanged: { changed(nil) }, modsChanged: { changed(nil, code: ModStore.list(game.titleID).contains { ModStore.hasCodePatches(game.titleID, $0.name) }) })

                if needsRebuild {
                    Section {
                        Button {
                            Task { await library.rebuild(library.game(game.titleID) ?? game, recapture: false) }
                            dismiss()
                        } label: {
                            Label(L("Rebuild with these code patches", "Mit diesen Code-Patches neu bauen"), systemImage: "arrow.triangle.2.circlepath")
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
                let before = Set(mods.map(\.name))
                reload()
                changed(nil, code: mods.contains { !before.contains($0.name) && ModStore.hasCodePatches(game.titleID, $0.name) })
            }
            .alert(L("Import failed", "Import fehlgeschlagen"), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(error ?? "") }
            .onAppear(perform: reload)
        }
    }

    private func reload() { mods = ModStore.list(game.titleID) }

    /// Nach jeder Änderung: env.txt (romfs-Overlay) und Cheats sofort schreiben; Neubau nur bei Code-Patches.
    private func changed(_ name: String?, code: Bool = false) {
        reload()
        library.applyModsWithoutRebuild(library.game(game.titleID) ?? game)
        if code || name.map({ ModStore.hasCodePatches(game.titleID, $0) }) == true { dirty = true }
    }
}
