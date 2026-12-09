<p align="center">
  <img src="docs/logo.svg" alt="Tartarus Mod Manager logo" width="96" height="96" />
</p>

<h1 align="center">Tartarus Mod Manager</h1>

<p align="center">
  Native macOS mod manager for <strong>Hades II</strong>
</p>

## Screenshots

<table>
  <tr>
    <td align="center">
      <img src="docs/screenshots/installed-mods.png" alt="Tartarus Mod Manager — Installed mods and floating launch dock" />
      <br />
      <sub><strong>Installed mods</strong> — profile management, per-mod toggles, and floating launch dock</sub>
    </td>
    <td align="center">
      <img src="docs/screenshots/thunderstore.png" alt="Tartarus Mod Manager — Thunderstore browser with macOS compatibility badge" />
      <br />
      <sub><strong>Thunderstore</strong> — live macOS compatibility checks, dependencies, and collapsed launch control</sub>
    </td>
  </tr>
</table>

## Features

- **Native Apple Silicon loader (`libHell2Modding.dylib`):** Hooks Lua (`Dobby` + `lovely-lib` + `LPeg`), SJSON data tables, mod asset packages (`.pkg`), and an in-game `Dear ImGui` Metal overlay without Wine or CrossOver.
- **Thunderstore integration:** Browse mods, inspect READMEs, check macOS vs Windows-DLL compatibility before downloading, resolve recursive dependencies, and update manually or automatically.
- **Isolated profiles & local `.zip` import:** Switch profiles cleanly, enable/disable mods without deleting configs, and import local `.zip` archives with strict zip-slip, symlink, and size checks.
- **Direct & Steam launch modes:** Launch vanilla (`Launch vanilla`) or modded (`Launch modded`) right from the dock, or configure Steam once so modded launches go through Steam while clicking Play inside Steam stays vanilla.
- **Live Console:** Tails loader output, game logs, and surfaced Lua/plugin errors in real time.

## Architecture

```mermaid
flowchart LR
    subgraph UI["SwiftUI Manager (TartarusManager.app)"]
        Views["Views: Installed Mods / Thunderstore / Console / Settings"]
        Store["AppStore (@Observable)"]
        Views --> Store
    end

    subgraph Backend["Manager Backend (Core/)"]
        TS["ThunderstoreAPI & ImageCache"]
        Compat["ModCompatibility & ProfileManager"]
        Patch["BinaryPatcher (ad-hoc codesign + SHA-256 backup)"]
        Launch["GameLauncher (Direct Process or steam-launch.sh)"]
        Store --> TS
        Store --> Compat
        Store --> Patch
        Store --> Launch
    end

    Disk[("Profiles/<Profile>/\nplugins, config, plugins_data")]
    TS --> Compat
    Compat --> Disk

    subgraph Game["Hades II (arm64) + libHell2Modding.dylib"]
        Entry["DYLD_INSERT_LIBRARIES -> main.mm"]
        MachO["macho_scanner + Dobby Hooks\n(luaL_loadbufferx, FileStreamOpen)"]
        Lua["lovely-lib (Rust) + rom_env (ENVY, SJSON, LPeg, .pkg)"]
        Metal["metal_hooks (CAMetalLayer / presentDrawable) + Dear ImGui"]
        Entry --> MachO --> Lua --> Metal
    end

    Launch -- "DYLD_INSERT_LIBRARIES + HELL2MODDING_PROFILE_DIR" --> Entry
    Disk -- "Mods, lovely.toml, configs" --> Lua
    Game -- "stdout/stderr + loader.log" --> Views
```

- **UI & State (`Manager/TartarusManager/Views`, `Core/AppStore.swift`):** SwiftUI `NavigationSplitView` app backed by a single `@Observable` `AppStore` driving **Installed mods**, **Thunderstore**, **Console**, and **Settings**, plus the floating launch dock.
- **Thunderstore & Profiles (`Core/ThunderstoreAPI.swift`, `ModCompatibility.swift`, `ProfileManager.swift`):** Fetches Thunderstore package feeds and READMEs, checks `.zip` entries for Windows binaries (`.dll`/`.exe`) and zip-slip/symlink issues before extraction, and installs mods into isolated `Profiles/<Profile>/` directories.
- **Binary Patch & Launch (`Core/BinaryPatcher.swift`, `GameLauncher.swift`):** Stores a SHA-256 verified vanilla backup of `Hades II`, ad-hoc signs the binary so `DYLD_INSERT_LIBRARIES` is permitted, and launches either directly or via `steam-launch.sh` (keeping direct Steam launches vanilla) while tailing `Logs/loader.log`.
- **Native Loader (`Loader/src/`):** `macho_scanner` locates Lua 5.2 and engine symbols in memory; `Dobby` hooks `luaL_loadbufferx` and `FileStreamOpen` to apply `lovely-lib` patches, load plugins into isolated `_ENV` / `_PLUGIN` tables, and redirect `.sjson`/`.pkg` reads; `metal_hooks` swizzles Metal presentation to render the `Dear ImGui` overlay (`Mods`, `Windows`, `Theme`) on top of the game frame.

## Mod Compatibility

> [!WARNING]
> **Mods built specifically for Windows do not work on native macOS Hades II.** Any mod shipping Windows native binaries (`.dll`, `.exe`, `.bat`, `.cmd`, `.ps1`, `.msi`, `.sys`) cannot execute inside the macOS Apple Silicon binary. Pure Lua mods, `lovely.toml` patches, SJSON data mods, and `.pkg` asset mods run natively.

Tartarus Mod Manager automatically inspects Thunderstore archives (and local `.zip` imports) and tells you which mods are compatible with macOS right in the app:

- **`macOS compatible`:** No Windows binaries were detected in the archive.
- **`Windows binaries`:** Lists the exact incompatible Windows files before you install (and flags installed mods with a warning icon).
- **`Provided by native loader` / `Not needed with Tartarus`:** Windows loader and manager packages (`Hell2Modding`, `ReturnOfModding`, `r2modman`) are already handled natively by Tartarus.
- **`Compatible (native shim)`:** Mods whose Windows-only helpers are handled natively by Tartarus on macOS (such as `MelSkin` / `MelSkinHelper`).

## System Requirements

- **Mac:** Apple Silicon (`arm64`)
- **macOS:** **macOS 14 Sonoma**, **macOS 15 Sequoia**, **macOS 26 Tahoe**, or **macOS 27+** (Liquid Glass surfaces automatically enable on macOS 26+, with native translucency fallback on macOS 14–15)
- **Game:** macOS native Steam copy of **Hades II**

## Installation (v0.1.3)

1. Download **`TartarusManager-0.1.3-arm64.dmg`** (or `.zip`) from [Releases](../../releases).
2. Open the `.dmg` and drag **Tartarus Manager.app** into **Applications**.
3. Approve the app in macOS Gatekeeper on first open (it is ad-hoc signed without a paid Apple Developer ID):

### Option 1 — System Settings (recommended)
1. Open **Tartarus Manager** from **Applications**. macOS shows an unverified developer warning; click **Done** (or **OK**).
2. Open **System Settings → Privacy & Security**, scroll to **Security**, and click **Open Anyway** next to **Tartarus Manager**.
3. Confirm with your password or Touch ID. You only need to do this once.

### Option 2 — Terminal
```sh
xattr -cr /Applications/TartarusManager.app
```

## First-Launch Setup

On first launch, Tartarus Manager automatically creates your `Default` profile and Steam wrapper script (`~/Library/Application Support/TartarusManager/steam-launch.sh`), then opens a **First-time setup** prompt showing what will be configured:

1. **Patch Hades II binary (pre-selected):** Saves a SHA-256 verified vanilla backup (`Backups/Hades II.vanilla`) and ad-hoc signs `Hades II` so macOS allows `DYLD_INSERT_LIBRARIES` mod injection.
2. **Configure Steam launch option (pre-selected, optional):** Quit Steam first so Steam does not overwrite the config on exit. Tartarus backs up `localconfig.vdf` to `localconfig.vdf.tartarus.bak`, adds the wrapper `%command%` option, and switches **Launch mode** to **Steam**.
   - **Vanilla Steam launches stay untouched:** Clicking Play directly inside Steam always starts **vanilla Hades II with zero mods**. Only **Launch modded** inside Tartarus activates mod loading.
3. **Full user choice:** Uncheck Steam (or any step) if you prefer not to configure it now, or click **Set up manually** to configure binary signing, launch mode, or Steam options yourself later in **Settings**.

> **Note:** On Steam updates to Hades II, Steam may re-sign the game binary; clicking **Patch binary** in **Settings** (or the setup banner) restores injection support.

## Building from Source

### Prerequisites
- Xcode 26+ (or Xcode Command Line Tools on macOS)
- `cmake` (`brew install cmake`)
- Rust toolchain (`rustup` / `cargo`) for `lovely-lib`

### Run unit tests & build Release `.dmg`
```sh
# 1. Initialize submodules (Dobby and Dear ImGui)
git submodule update --init --recursive

# 2. Run Swift unit tests (security, archive safety, SemVer, VDF, UI geometry)
xcodebuild test \
  -project Manager/TartarusManager.xcodeproj \
  -scheme TartarusManager \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:TartarusManagerTests

# 3. Build Release libHell2Modding.dylib + TartarusManager.app + DMG/ZIP in dist/
./scripts/build_release.sh
```

Release artifacts (`TartarusManager-<version>-arm64.dmg`, `.zip`, and `SHA256SUMS.txt`) are written to `dist/`.

## AI Development Disclosure

Tartarus Mod Manager (SwiftUI app, native C++/Objective-C++/Rust mod loader, unit tests, and documentation) was built using **Google Gemini** via **Antigravity** under human direction, review, and testing by [@ySimoz](https://github.com/ySimoz).

## Icon & Asset Attribution (No AI Assets)

Tartarus Mod Manager contains **no AI-generated images** and **no copyrighted game assets**.

- **App icon & logo ([`docs/logo.svg`](docs/logo.svg)):** Derived from the human-drawn [`flame.svg`](https://github.com/lucide-icons/lucide/blob/main/icons/flame.svg) icon by **Lucide Icons** ([lucide.dev/icons/flame](https://lucide.dev/icons/flame), ISC License), styled in Tartarus green on dark graphite.
- **In-app UI icons:** Apple **SF Symbols** ([developer.apple.com/sf-symbols](https://developer.apple.com/sf-symbols/)).
- See [`docs/ASSET_CREDITS.md`](docs/ASSET_CREDITS.md) for full asset provenance and contributor guidelines.

## Third-Party Open Source

- [Dobby](https://github.com/jmpews/Dobby) — inline hooking (`Apache-2.0` / compatible submodules)
- [lovely-lib](https://github.com/ethangreen-dev/lovely-injector) — Lua patch application
- [LPeg](https://www.inf.puc-rio.br/~roberto/lpeg/) — Lua pattern matching (`MIT`)
- [Dear ImGui](https://github.com/ocornut/imgui) — Metal overlay UI (`MIT`)
- [Lucide Icons](https://lucide.dev/) — flame logo glyph (`ISC`)

## Disclaimer

Tartarus Mod Manager is an independent open-source project and is not affiliated with or endorsed by Supergiant Games. All data lives locally under `~/Library/Application Support/TartarusManager/`.

## License

Licensed under the [MIT License](LICENSE).
