import SwiftUI

/// Midnight Club: Los Angeles: the two parts it needs, what is already there, and choosing the files.
struct RecompSheet: View {
    @EnvironmentObject private var store: FileStore
    @ObservedObject private var library = GameLibrary.shared
    @Environment(\.dismiss) private var dismiss
    @State private var picking = false
    @State private var engine: String?
    @State private var data = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row(done: data, title: L("Your game", "Dein Spiel"),
                        detail: data ? L("Complete", "Vollständig")
                            : L("Midnight Club: Los Angeles – Complete Edition for Xbox 360 as ISO, ZIP, RAR, 7z or folder", "Midnight Club: Los Angeles – Complete Edition für Xbox 360 als ISO, ZIP, RAR, 7z oder Ordner"))
                    row(done: engine != nil, title: L("MCLA 4iOS app", "App MCLA 4iOS"),
                        detail: engine.map { "Version \($0)" }
                            ?? L("The game's program for the iPhone, an IPA of about 25 MB", "Das Programm des Spiels fürs iPhone, eine IPA mit etwa 25 MB"))
                    if engine == nil {
                        Link(destination: MCLA.downloadPage) {
                            Label(L("Open its download page", "Download-Seite öffnen"), systemImage: "safari")
                        }
                    }
                } footer: {
                    Text(L("Choose both at once or one after the other, in any order. NSPiOS recognises, checks and unpacks them by itself.",
                           "Wähle beide zusammen oder nacheinander, die Reihenfolge ist egal. NSPiOS erkennt, prüft und entpackt sie von selbst."))
                }
                .listRowBackground(Theme.rowBackground)

                Section {
                    Button { picking = true } label: {
                        Label(L("Choose files …", "Dateien wählen …"), systemImage: "folder")
                    }
                    .disabled(!LiveContainer.isAvailable)
                } footer: {
                    Text(LiveContainer.isAvailable
                         ? L("The game needs about as much free storage as its files are big; a compressed ISO in an archive needs twice that while unpacking. You can delete your file afterwards.",
                             "Das Spiel braucht etwa so viel freien Speicher, wie seine Dateien groß sind; eine komprimierte ISO in einem Archiv beim Entpacken das Doppelte. Deine Datei kannst du danach löschen.")
                         : L("Installing needs LiveContainer.", "Zum Installieren wird LiveContainer benötigt."))
                }
                .listRowBackground(Theme.rowBackground)

                Section {
                    Text(L("Resolution, 60 fps, touch controls and saves are set on the game's own start page.",
                           "Auflösung, 60 fps, Touch-Steuerung und Spielstände stellst du auf der eigenen Startseite des Spiels ein."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text(L("Program: MCLA 4iOS by KoreanSeats1 (GPL-3.0), based on LARecomp by mzzvxm and ReXGlue by Tom Clay. Not affiliated with Rockstar Games.",
                           "Programm: MCLA 4iOS von KoreanSeats1 (GPL-3.0), basiert auf LARecomp von mzzvxm und ReXGlue von Tom Clay. Keine Verbindung zu Rockstar Games."))
                }
                .listRowBackground(Theme.rowBackground)
            }
            .scrollContentBackground(.hidden)
            .background { AmbientBackground() }
            .navigationTitle(MCLA.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.data, .folder], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls):
                    dismiss()   // the progress is shown in the Games tab
                    if !store.takeRecomp(urls).isEmpty {
                        library.errorMessage = RecompError.notRecognised.localizedDescription
                    }
                case .failure(let error):
                    library.errorMessage = error.localizedDescription
                }
            }
            .task {
                let parts = library.recompParts()
                engine = parts.engine
                data = parts.data
            }
        }
    }

    private func row(done: Bool, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title2)
                .foregroundStyle(done ? .green : .secondary)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
