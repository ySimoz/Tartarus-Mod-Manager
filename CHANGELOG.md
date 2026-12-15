# Changelog

## [0.1.5] - 2026-12-15

### Fixed
- **Large mod downloads & updates (`ThunderstoreAPI`, `ProfileManager`):** Raised mod archive limits from 256 MiB / 512 MiB extracted / 5,000 entries to **4 GiB** compressed, **20 GiB** extracted, and **50,000** entries so large mods like `Zagreus_Journey` (v2.0.0, 1.75 GiB compressed) download and update cleanly, while keeping zip-slip, symlink, containment, and the self-updater's 256 MiB cap intact.
- **Pre-download size check (`ThunderstoreAPI.downloadPackage`):** Rejects archives whose declared Thunderstore `file_size` exceeds the 4 GiB cap immediately before starting the download instead of failing after transfer completes.
- **Self-updater & catalog ETag caching (`AppUpdater`, `ThunderstoreAPI`):** Set `cachePolicy = .reloadIgnoringLocalCacheData` on manual `If-None-Match` requests so `URLSession`'s `URLCache` cannot serve stale response bodies paired with newer ETag headers.

## [0.1.4] - 2026-12-10

### Added
- **In-app version control & automatic self-updater (`AppUpdater`, `AppUpdateSheet`):** Automatically checks GitHub Releases on launch with `If-None-Match` ETag caching and prompts when a newer release is available:
  - Displays release highlights in a compressed, readable changelog view (stripping repetitive setup/checksum sections) with a toggle to inspect full release notes.
  - Clicking **Cancel** defers the update and pins an **Update to vX.Y.Z** button directly below the sidebar version footer so you can install whenever ready.
  - Downloads `.zip` releases over validated GitHub HTTPS URLs, verifies SHA-256 digests (`digest` / `SHA256SUMS.txt`), rejects downgrades or symlink escapes, confirms `codesign --verify --deep --strict` and bundled `libHell2Modding.dylib`, atomically swaps `.app` bundles with backup rollback on failure, and relaunches automatically.
  - Detects read-only DMG volumes, App Translocation, or non-writable directories before swapping and guides you to **Download on GitHub**.

### Fixed
- **Active profile persistence (`AppStore.activeProfileID`):** Saves the selected or newly created profile across app restarts via `UserDefaults`, falling back to `Default` only if that profile is deleted.
- **Thunderstore search bar focus (`ThunderstorePackageListView`, `ThunderstoreSearchField`):** Replaced the `Group` container under `.safeAreaInset` with `ZStack` so toggling empty search results no longer destroys and unfocuses the search field; expanded the focus/outside-click hitbox to the full 32pt search pill and deferred `makeFirstResponder` out of `updateNSView`.

## [0.1.3] - 2026-12-09

### Added
- **Native macOS support for MelSkin (`zerp-MelSkin` & `zerp-MelSkinHelper`):** Replaced the Windows-only `colormap.exe` dependency with a zero-dependency native C++ generator inside `libHell2Modding.dylib` (`melskin_native.cpp`)—no Python runtime or mod edits required:
  - A scoped `os.execute` shim (`rom_env.cpp`)—a lightweight translator layer inside Tartarus that catches a mod's Windows-only call and runs a native macOS replacement instead—intercepts only MelSkin's `colormap.exe` / `colormap.py` command, verifies `--path` stays contained inside `plugins_data/`, and blocks arbitrary shell execution.
  - PNG layers are decoded via macOS `ImageIO` / `CoreGraphics`, processed through matching dress/hair gradient maps, arm hue-shifting, and alpha compositing, and written to `Custom/custom.png`.
  - Custom textures are downsampled across 6 mip levels (`512×512` down to `16×16`), compressed to BC7 Mode 6 via a pure-C++ encoder, and written atomically to `zerp-MelSkinCustom.pkg` using macOS `libcompression` (`COMPRESSION_LZ4_RAW`).
- **`Adapted for macOS` badge (`ModCompatibility.nativeShim`):** Displays `Adapted` in Thunderstore lists and `Adapted for macOS` in package details for mods handled via Tartarus's native macOS shims (`zerp-MelSkin`, `zerp-MelSkinHelper`), while clearing false Windows-binary warnings.
- **Clickable Windows binary warnings (`WindowsBinaryWarningButton`):** Replaced bare warning icons in **Installed mods** and **Mod library** with a clickable warning badge and explanation popover listing flagged files, plus amber Console warnings on install, library add, and modded launch.

### Fixed
- **MelSkin Apply freeze / Metal overlay deadlock:** Switched `render_snapshot_on_command_buffer` in `metal_hooks.mm` to `std::try_to_lock` on `g_imgui_mutex` so synchronous `game.UnloadPackages` / `game.LoadPackages` calls inside ImGui callbacks do not deadlock with the Metal Render Thread.
- **Automatic `plugins_data` `.pkg` registration:** `scan_plugin_data_packages` in `rom_env.cpp` registers `plugins_data/<guid>/*.pkg` (and `720p/`) under `<guid><filename>` on plugin load and after custom `.pkg` generation so relative mod packages resolve and hot-reload cleanly.
- **Shared library dependency resolution (`AppStore.planLibraryInstall`):** Topologically re-enables disabled dependencies, clones newest stored dependencies from `Store/`, falls back to Thunderstore downloads when missing from `Store/`, reports unresolved dependency IDs, and displays `Add (+N deps)` on library rows.

## [0.1.2] - 2026-12-06

### Added
- **Home screen (`HomeView`):** Minimal default launch view featuring the emerald flame tile, **Tartarus Manager** heading, and **Launch vanilla** / **Launch modded** (or **Stop game**) controls, with the bottom Launch Dock hidden on Home.
- **Ember Ignition & arrival animation:** One-shot startup splash with rising emerald embers handing off seamlessly to a traveling giant flame outline and **Staggered Rise** UI emergence (with `Reduce Motion` fallback and tap/`Esc` skip).
- **Shared Mod Library (`StoredMod`):** Downloads and stores mods once in the shared library so multiple profiles can clone and toggle them independently without re-downloading, with in-app library adding and Settings management (**Reveal in Finder**, **Clean up unused**).
- **Launch button Sheen & Lift motion (`LaunchButtonStyle`):** Added hover lift, press feedback, specular sheen sweep, and `Reduce Motion` fallback to launch/stop buttons on Home and in the Launch Dock.

### Changed
- **Launch Dock default state:** Launch Dock now starts collapsed in its floating bubble on all non-Home tabs (including Installed mods).

### Fixed
- **Reliable Stop game & live Steam tracking:** Added multi-source Hades II process discovery (`NSWorkspace` / bundle ID, `steam-game.pid`, and process-table path scan), graceful quit with `SIGKILL` escalation when the game ignores `SIGTERM`, live sync for externally-launched or Steam-restarted sessions, and `"Stopping..."` button feedback.

## [0.1.1] - 2026-12-04

### Added
- Native macOS Apple Silicon support for **Zagreus' Journey** (`NikkelM-Zagreus_Journey`), running with a macOS Steam copy of **Hades** (`Game.macOS.app`) without CrossOver or Wine.
- Automatic Windows-to-macOS Hades 1 bundle path resolution (`rom.path.*`, `io.open`, `io.lines`, `loadfile`) covering `Hades.exe` / `Game.macOS` and `.app/Contents/Resources/Content/...`.
- `rom.paths.GameInstall()`, `rom.path.copy_file()`, `rom.audio.load_bank()`, `_PLUGIN.sjson_data_path`, `_PLUGIN.version`, and the `rom.data.*` surface (`get_hash_guid_from_string`, `get_string_from_hash_guid`, `load_package_overrides_set`/`get`, `register_sjson_file`, `register_content_directory`, `register_file_redirect`, `register_plugin_file`).

### Fixed
- **Lua & FMOD memory ceilings:** Bypassed Hades II's capped `lua_newstate` allocator and `115 MB` fixed FMOD audio pool (`AudioManager::sMemoryPoolSize`), switching both to the system allocator to prevent out-of-memory crashes in large mods.
- **Loading-screen hang:** Expanded `sgg::HashGuid` (`2,097,152` slots, `64 MB` string arena) and `TextData` string buffers (`56 MB` main / `2 MB` temp) so modded text/animation/obstacle entries finish `ReadTextData` cleanly.
- **Modded content & SJSON mounting:** Hooked `fsGetFilesWithExtension`, `fsAppendPathComponent`, and `GameAssetManager::LoadPackage` to mount `Content/` and `Hell2Modding-SJSON/` subdirectories and load custom `.pkg`/`.bank` assets.
- **FMOD cleanup crash guard & path edge cases:** Added a `libfmodstudio.dylib` NULL-track guard during `EventInstance` rollback and fixed POSIX absolute path handling in `rom.path.combine` and `loadfile`.

## [0.1.0] - 2026-12-04

### Added
- Initial Apple Silicon (`arm64`, macOS 14+) release of Tartarus Mod Manager and `libHell2Modding.dylib` with Thunderstore browser, dependency resolution, profile isolation, Steam launch integration, `lovely.toml` / SJSON patching, and a Dear ImGui Metal overlay.
