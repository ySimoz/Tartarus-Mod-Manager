#pragma once

#include <cstdint>
#include <filesystem>
#include <mutex>
#include <string>
#include <vector>

struct lua_State;

namespace hell2modding::rom {

struct ProfilePaths {
    std::filesystem::path root;
    std::filesystem::path plugins;
    std::filesystem::path plugins_data;
    std::filesystem::path config;
};

/// Resolves the active ReturnOfModding profile directory layout (creating directories if needed).
ProfilePaths resolve_profile_paths();

/// Initializes the global `rom` table and POSIX compatibility helpers (`io`, `os`, `require("lpeg")`) on `L`.
void init_rom_for_state(lua_State* L);

/// Loads enabled plugins from `<profile>/plugins/*/main.lua` using `orig_loadbufferx`.
using LoadBufferFn = int (*)(lua_State*, const char*, size_t, const char*, const char*);
void load_plugins_for_state(lua_State* L, LoadBufferFn orig_loadbufferx);

/// Runs registered `rom.on_import.pre` or `rom.on_import.post` callbacks for `chunk_name`.
void invoke_import_callbacks(lua_State* L, const char* phase_field, const char* chunk_name);

/// Releases per-state callback/input registrations when `L` closes.
void cleanup_state(lua_State* L);

/// Runs registered `rom.gui` callbacks while an ImGui frame is active on the Lua thread.
void run_gui_callbacks(lua_State* L, bool overlay_open);

/// Queues a host key press event to be matched against `rom.inputs` bindings on the Lua thread.
void dispatch_key_event(const std::string& key_name, bool shift, bool ctrl, bool alt, bool cmd);

/// Invokes queued `rom.inputs` callbacks safely on `L`.
void drain_pending_inputs(lua_State* L);

/// Marks the start/end of Lua-driven ImGui calls so `PopStyleColor` / `End` / `EndDisabled` cannot underflow.
void begin_imgui_frame_tracking();
void end_imgui_frame_tracking();

using PCallKFn = int (*)(lua_State*, int, int, int, int, int (*)(lua_State*));

/// Shared recursive mutex serializing Lua VM access across threads (e.g., LoadTaskScheduler SJSON hooks vs MainThread).
std::recursive_mutex& lua_vm_mutex();

/// Returns true if any `rom.data.on_sjson_read_as_string` callback is currently registered.
bool has_sjson_hooks();

/// Returns true if any registered SJSON hook matches `full_path`.
bool has_sjson_hook_for_path(const std::string& full_path);

/// Runs matching SJSON hooks on `content`; returns true if `content` was modified.
bool apply_sjson_hooks(const std::string& full_path, std::string& content, PCallKFn raw_pcallk);

/// Resolves a registered file redirect (`register_sjson_file`, `register_plugin_file`,
/// `register_file_redirect`, or `rom.audio.load_bank`) for an engine path or component.
bool resolve_registered_file_path(const char* base_path, const char* path_component, std::string& out_abs_path);

/// Returns override package HashGuid list if `package_id` has overrides registered.
bool get_package_overrides(uint32_t package_id, std::vector<uint32_t>& out_ids);

/// Sets or clears the pending audio bank path for `rom.audio.load_bank`.
void set_pending_audio_bank_path(std::string path);

/// Returns extra mod content directories (`plugins_data/*/Content/<subDir>` and
/// `plugins_data/*/Hell2Modding-SJSON/<rest>`) to enumerate alongside vanilla `Content/<subDir>`.
std::vector<std::string> collect_extra_content_dirs(const char* sub_dir);

/// Registers all non-vanilla regular files in `abs_dir` under `sub_dir/<filename>`.
void register_directory_files(const char* sub_dir, const std::string& abs_dir);

}  // namespace hell2modding::rom
