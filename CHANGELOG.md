# Changelog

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
