# NSPiOS

**Unpack your own NSP, NSZ, XCI and XCZ files on the iPhone and turn them into playable apps, right on the device.**

> **Based on [nxnative](https://github.com/seedds/nxnative) by seedds and the work of its community.** Running the games is
> their achievement: the rewriter, the Horizon host, the graphics layer and the game profiles all come from there. NSPiOS adds
> an iOS app around it that unpacks, builds and manages games without a computer. NSPiOS is an independent project and not an
> official nxnative release. Please report NSPiOS problems here, not to nxnative.

[Deutsch weiter unten](#deutsch)

## English

### Features

- **Library** as 3D cases, cartridges with shiny foil or a list, with 19 themes, in English and German
- **Unpacks** NSP, NSZ, XCI and XCZ, including RomFS and ExeFS with your own `prod.keys`
- **Builds game apps on the device**, installs them into LiveContainer and starts them from there
- **Games without a profile** use a separate game shell with extra fixes (experimental)
- **Per game:** graphics options, cheats and mods, touch layout, TV and second controller, shader refresh, logs to copy

### You need

- iOS 26 or later
- [LiveContainer](https://github.com/LiveContainer/LiveContainer) to play
- Your own game files and the `prod.keys` of your own console

**No games, keys or game code are included.** Your keys stay inside the app on your device.

### Install

The IPA is unsigned. Install it in LiveContainer, or with SideStore, AltStore, Sideloadly or TrollStore.

### Good to know

This is a beta. Not every game runs, and some have graphics errors or crash. The first start of a game prepares its shaders
and can take a while. Keep backups of your saves.

### Build it yourself

The app is built by GitHub Actions ([nspios.yml](.github/workflows/nspios.yml)); no Mac is needed. Push the source to your own
repository and run *Actions → Build NSPiOS IPA*. The run produces:

- **NSPiOS-ipa:** the app with in-app updates from the releases of your repository. This needs a public repository.
- **NSPiOS-public:** the app to pass on and the source ZIP. It has no in-app updates and carries no link to your repository.

## Deutsch

> **Basiert auf [nxnative](https://github.com/seedds/nxnative) von seedds und der Arbeit seiner Community.** Dass die Spiele
> laufen, ist deren Verdienst: Rewriter, Horizon-Host, Grafikschicht und Spielprofile kommen von dort. NSPiOS ist die iOS-App
> drumherum, die Spiele ohne Computer entpackt, baut und verwaltet. NSPiOS ist ein eigenständiges Projekt und keine offizielle
> Ausgabe von nxnative. Probleme mit NSPiOS bitte hier melden, nicht bei nxnative.

### Funktionen

- **Bibliothek** als 3D-Hüllen, Spielkarten mit Glitzerfolie oder Liste, dazu 19 Themes, auf Deutsch und Englisch
- **Entpackt** NSP, NSZ, XCI und XCZ, mit deiner eigenen `prod.keys` auch RomFS und ExeFS
- **Baut Spiel-Apps auf dem Gerät**, legt sie in LiveContainer ab und startet sie von dort
- **Spiele ohne Profil** nehmen eine eigene Spiel-Shell mit zusätzlichen Korrekturen (experimentell)
- **Pro Spiel:** Grafikoptionen, Cheats und Mods, Touch-Layout, TV und zweiter Controller, Shader aktualisieren, Logs zum Kopieren

### Du brauchst

- iOS 26 oder neuer
- [LiveContainer](https://github.com/LiveContainer/LiveContainer) zum Spielen
- deine eigenen Spieldateien und die `prod.keys` deiner eigenen Konsole

**Spiele, Keys und Spiel-Code sind nicht enthalten.** Deine Keys bleiben in der App auf deinem Gerät.

### Installieren

Die IPA ist unsigniert. Installiere sie in LiveContainer oder mit SideStore, AltStore, Sideloadly oder TrollStore.

### Gut zu wissen

Das ist eine Beta. Nicht jedes Spiel läuft, manche haben Grafikfehler oder stürzen ab. Beim ersten Start eines Spiels werden die
Shader vorbereitet, das kann dauern. Sichere deine Spielstände.

### Selbst bauen

Die App baut GitHub Actions ([nspios.yml](.github/workflows/nspios.yml)), ein Mac ist nicht nötig. Leg den Quellcode in dein
eigenes Repo und starte *Actions → Build NSPiOS IPA*. Heraus kommen:

- **NSPiOS-ipa:** die App mit In-App-Updates aus den Releases deines Repos. Dafür muss das Repo öffentlich sein.
- **NSPiOS-public:** die App zum Weitergeben und das Quellcode-ZIP, ohne In-App-Updates und ohne Hinweis auf dein Repo.

## Credits

| Project | Used for |
|---|---|
| [nxnative](https://github.com/seedds/nxnative) by **seedds** (MIT) and its community | The foundation: running the games, graphics layer, packer and game profiles |
| [ns2ios-shell](https://github.com/xinerqu/ns2ios-shell) by **xinerqu** (MIT) | The nxnative fork whose shell, packer and profiles NSPiOS uses |
| [d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile) by **jhaizhou-ops** (MIT) | The native execution approach that nxnative started from |
| **Ryujinx** shader library (MIT) | Shader translation |
| [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross), [capstone](https://github.com/capstone-engine/capstone), [lz4](https://github.com/lz4/lz4), [zstd](https://github.com/facebook/zstd) | Shaders, code analysis, compression |
| [Python-Apple-support](https://github.com/beeware/Python-Apple-support) by **BeeWare** | Python on iOS |
| [switch-cheats-db](https://github.com/HamletDuFromage/switch-cheats-db), [GameBanana](https://gamebanana.com) | Cheat and mod lists, loaded in the app |

Thank you to everyone who writes, tests and shares profiles for nxnative.

## License

NSPiOS is released under the [MIT License](LICENSE). The projects above keep their own licenses. Their texts are in the
`licenses` folder of the source ZIP and of the app. If you pass NSPiOS on, keep those notices with it.

The license covers the code only, not games, keys or game apps you build. NSPiOS is not affiliated with Nintendo.
