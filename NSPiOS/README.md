# NSPiOS

**Unpack your own NSP, NSZ, XCI and XCZ files on the iPhone and turn them into playable apps, right on the device.**

> **Based on [nxnative](https://github.com/seedds/nxnative) by seedds and the work of its community.** Running the games is
> their achievement: the rewriter, the Horizon host, the graphics layer and the game profiles all come from there. NSPiOS adds
> an iOS app around it that unpacks, builds and manages games without a computer. NSPiOS is an independent project and not an
> official nxnative release. Please report NSPiOS problems here, not to nxnative.

## Features

- **Library** as 3D cases, cartridges with shiny foil or a list, with 19 themes, in English and German
- **Unpacks** NSP, NSZ, XCI and XCZ, including RomFS and ExeFS with your own `prod.keys`
- **Builds game apps on the device**, installs them into LiveContainer and starts them from there
- **Own game shell** with extra fixes and speed-ups for every game; games without a profile are experimental
- **Midnight Club: Los Angeles – Complete Edition (Xbox 360):** recognises your disc as ISO, ZIP, RAR, 7z or folder, checks and
  unpacks it, and installs it together with the MCLA 4iOS app that you download yourself
- **Per game:** graphics options, cheats and mods, touch layout, TV and second controller, shader refresh, logs to copy

## You need

- iOS 26 or later
- [LiveContainer](https://github.com/LiveContainer/LiveContainer) to play
- Your own game files and the `prod.keys` of your own console

**No games, keys or game code are included.** Your keys stay inside the app on your device.

## Install

The IPA is unsigned. Install it in LiveContainer, or with SideStore, AltStore, Sideloadly or TrollStore.

## Updates

The app looks for a new version every few hours and asks before it installs one. Both can be changed in
*Settings → Updates*. An app you build yourself only finds the updates of your own repository.

## Good to know

This is a beta. Not every game runs, and some have graphics errors or crash. The first start of a game prepares its shaders
and can take a while. Keep backups of your saves.

Midnight Club: Los Angeles needs the unchanged Complete Edition for Xbox 360 (USA/Europe). It has been tested with made-up discs
only, not with the real game yet.

## Build it yourself

The app is built by GitHub Actions ([nspios.yml](.github/workflows/nspios.yml)); no Mac is needed. Push the source to your own
repository and run *Actions → Build NSPiOS IPA*. The run produces:

- **NSPiOS-ipa:** the app. It gets its in-app updates from the releases of your repository, which has to be public for that.
- **NSPiOS-public:** the same app and the source ZIP.

## Credits

| Project | Used for |
|---|---|
| [nxnative](https://github.com/seedds/nxnative) by **seedds** (MIT) and its community | The foundation: running the games, graphics layer, packer and game profiles |
| [ns2ios-shell](https://github.com/xinerqu/ns2ios-shell) by **xinerqu** (MIT) | The nxnative fork whose shell, packer and profiles NSPiOS uses |
| [d2r-mobile](https://github.com/jhaizhou-ops/d2r-mobile) by **jhaizhou-ops** (MIT) | The native execution approach that nxnative started from |
| **Ryujinx** shader library (MIT) | Shader translation |
| [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross), [capstone](https://github.com/capstone-engine/capstone), [lz4](https://github.com/lz4/lz4), [zstd](https://github.com/facebook/zstd) | Shaders, code analysis, compression |
| [MCLA 4iOS](https://github.com/KoreanSeats1/MCLA-4iOS) by **KoreanSeats1** (GPL-3.0), based on [LARecomp](https://github.com/mzzvxm/LARecomp) and [ReXGlue](https://github.com/rexglue/rexglue-sdk) | The program of Midnight Club: Los Angeles; not included, you download it yourself |
| [Python-Apple-support](https://github.com/beeware/Python-Apple-support) by **BeeWare** | Python on iOS |
| [switch-cheats-db](https://github.com/HamletDuFromage/switch-cheats-db), [GameBanana](https://gamebanana.com) | Cheat and mod lists, loaded in the app |
| [FPSLocker-Warehouse](https://github.com/masagrator/FPSLocker-Warehouse) by **masagrator** and contributors | 60 fps configs, loaded in the app |

Thank you to everyone who writes, tests and shares profiles for nxnative.

## License

NSPiOS is released under the [MIT License](LICENSE). The projects above keep their own licenses. Their texts are in the
`licenses` folder of the source ZIP and of the app. If you pass NSPiOS on, keep those notices with it.

The license covers the code only, not games, keys or game apps you build. NSPiOS is not affiliated with Nintendo.
