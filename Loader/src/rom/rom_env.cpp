#include "rom_env.hpp"
#include "hades_paths.hpp"
#include "melskin_native.hpp"
#include "overlay_layout.hpp"

#include "../hooks/lua_api.hpp"
#include "../hooks/metal_hooks.hpp"
#include "../logging.hpp"
#include "../mach_o/macho_scanner.hpp"
#include "imgui.h"

#include <algorithm>
#include <array>
#include <cctype>
#include <cfloat>
#include <chrono>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <fstream>
#include <mutex>
#include <set>
#include <sstream>
#include <unordered_map>
#include <unordered_set>
#include <vector>

extern "C" int luaopen_lpeg(lua_State* L);

namespace hell2modding::rom {
namespace {

using namespace hell2modding::lua;

constexpr const char* kFileMetatable = "Hell2Modding.File";
constexpr const char* kIoOutputRegistryKey = "Hell2Modding.IoOutput";

void strip_utf8_bom(std::string& text) {
    if (text.size() >= 3 &&
        static_cast<unsigned char>(text[0]) == 0xEF &&
        static_cast<unsigned char>(text[1]) == 0xBB &&
        static_cast<unsigned char>(text[2]) == 0xBF) {
        text.erase(0, 3);
    }
}

struct LuaFileHandle {
    FILE* fp = nullptr;
    bool closed = false;
    bool owned = true;
};

struct InputBinding {
    int handle = 0;
    bool need_shift = false;
    bool need_ctrl = false;
    bool need_alt = false;
    bool need_cmd = false;
    std::string key_upper;
    int callback_ref = -1;
};

struct PendingKeyEvent {
    std::string key_upper;
    bool shift = false;
    bool ctrl = false;
    bool alt = false;
    bool cmd = false;
};

struct SjsonHook {
    std::string normalized_filter;
    int callback_ref = -1;
};

struct AllModsLoadedHook {
    int callback_ref = -1;
    int plugin_ref = -1;
};

struct MenuBarCallback {
    int ref = -1;
    std::string owner;
};

struct StateCallbacks {
    std::vector<int> imgui_refs;
    std::vector<MenuBarCallback> menu_bar_callbacks;
    std::vector<int> always_draw_refs;
    std::vector<SjsonHook> sjson_hooks;
    std::vector<AllModsLoadedHook> all_mods_loaded_hooks;
    std::vector<InputBinding> key_bindings;
    std::unordered_map<int, int> callback_error_counts;
    int next_input_handle = 1;
    bool all_mods_loaded = false;
};

std::recursive_mutex g_lua_vm_mutex;
std::mutex g_state_mutex;
std::unordered_map<lua_State*, StateCallbacks> g_state_callbacks;
std::vector<PendingKeyEvent> g_pending_keys;
std::unordered_set<std::string> g_logged_missing_imgui;

// Frame-scoped ImGui stack tracking on the Lua thread so mod UI code cannot underflow ImGui stacks.
thread_local bool g_in_imgui_frame = false;
thread_local int g_begin_depth = 0;
thread_local int g_child_depth = 0;
thread_local int g_menu_depth = 0;
thread_local int g_menu_bar_depth = 0;
thread_local int g_combo_depth = 0;
thread_local int g_popup_depth = 0;
thread_local int g_tab_bar_depth = 0;
thread_local int g_tab_item_depth = 0;
thread_local int g_table_depth = 0;
thread_local int g_group_depth = 0;
thread_local int g_tooltip_depth = 0;
thread_local int g_tree_depth = 0;
thread_local int g_id_depth = 0;
thread_local int g_style_color_depth = 0;
thread_local int g_style_var_depth = 0;
thread_local int g_item_width_depth = 0;
thread_local int g_disabled_depth = 0;
thread_local ImGuiID g_hotkey_capture_id = 0;
thread_local bool g_in_overlay_imgui_pass = false;
thread_local bool g_next_win_pos_set = false;
thread_local bool g_next_win_size_set = false;
std::vector<std::string> g_tracked_overlay_windows;
std::string g_focus_window_requested;
bool g_arrange_windows_requested = false;

size_t track_overlay_window(const char* name) {
    const std::string key = name ? name : "";
    for (size_t i = 0; i < g_tracked_overlay_windows.size(); ++i) {
        if (g_tracked_overlay_windows[i] == key) {
            return i;
        }
    }
    g_tracked_overlay_windows.push_back(key);
    return g_tracked_overlay_windows.size() - 1;
}

std::string normalize_slashes(std::string s) {
    std::replace(s.begin(), s.end(), '\\', '/');
    return s;
}

std::string resolve_mod_fs_path(std::string_view raw) {
    return map_hades1_windows_path(normalize_slashes(std::string(raw)));
}

std::string normalize_sjson_path(std::string_view p) {
    std::string out;
    out.reserve(p.size());
    bool prev_slash = false;
    for (unsigned char ch : p) {
        if (ch == '\\' || ch == '/') {
            if (!prev_slash) {
                out.push_back('/');
                prev_slash = true;
            }
        } else {
            out.push_back(static_cast<char>(std::tolower(ch)));
            prev_slash = false;
        }
    }
    return out;
}

bool sjson_path_matches(const std::string& norm_full, const std::string& norm_filter) {
    if (norm_filter.empty() || norm_full == norm_filter) {
        return true;
    }
    return norm_full.size() > norm_filter.size() &&
           norm_full[norm_full.size() - norm_filter.size() - 1] == '/' &&
           norm_full.compare(norm_full.size() - norm_filter.size(), norm_filter.size(), norm_filter) == 0;
}

std::string to_upper(std::string s) {
    for (char& c : s) {
        c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
    }
    return s;
}

std::string trim_copy(std::string str) {
    const auto first = str.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return {};
    const auto last = str.find_last_not_of(" \t\r\n");
    return str.substr(first, last - first + 1);
}

int lua_error_msg(lua_State* L, const char* msg) {
    g_lua.pushstring(L, msg ? msg : "unknown error");
    if (g_lua.error) {
        return g_lua.error(L);
    }
    return 0;
}

void push_lua_number(lua_State* L, double v) {
    if (g_lua.pushnumber) {
        g_lua.pushnumber(L, v);
    } else {
        g_lua.pushinteger(L, static_cast<lua_Integer>(v));
    }
}

std::string resolve_content_dir() {
    const auto info = macho::get_main_image_info();
    if (!info.path) {
        return "";
    }
    std::filesystem::path exe(info.path);
    // <App>.app/Contents/MacOS/<Exe> -> <App>.app/Contents/Resources/Content
    std::filesystem::path content = exe.parent_path().parent_path() / "Resources" / "Content";
    return content.string();
}

std::string resolve_game_install_dir() {
    const auto info = macho::get_main_image_info();
    if (!info.path) {
        return "";
    }
    std::filesystem::path exe(info.path);
    // <Common>/Hades II/<App>.app/Contents/MacOS/<Exe> -> <Common>/Hades II/<App>.app
    // Matches Windows <Common>/Hades II/Ship depth so two get_parent() calls land on <Common>.
    return exe.parent_path().parent_path().parent_path().string();
}

void set_cfunc(lua_State* L, const char* field, lua_CFunction fn) {
    lua_pushcfunction(L, fn);
    g_lua.setfield(L, -2, field);
}

// ============================================================================
// Logging & Paths (`rom.log`, `rom.paths`, `rom.path`)
// ============================================================================

int lua_rom_log_impl(lua_State* L, const char* level) {
    const int n = g_lua.gettop(L);
    std::string msg;
    for (int i = 1; i <= n; ++i) {
        if (i > 1) msg += ' ';
        const int vt = g_lua.type(L, i);
        if (vt == LUA_TNIL) {
            msg += "nil";
        } else if (vt == LUA_TBOOLEAN) {
            msg += g_lua.toboolean(L, i) ? "true" : "false";
        } else if (vt == LUA_TNUMBER || vt == LUA_TSTRING) {
            size_t len = 0;
            const char* s = g_lua.tolstring(L, i, &len);
            if (s) {
                msg.append(s, len);
            }
        } else if (vt == LUA_TTABLE) {
            msg += "<table>";
        } else if (vt == LUA_TFUNCTION) {
            msg += "<function>";
        } else if (vt == LUA_TUSERDATA || vt == LUA_TLIGHTUSERDATA) {
            msg += "<userdata>";
        } else if (vt == LUA_TTHREAD) {
            msg += "<thread>";
        } else {
            msg += "<unknown>";
        }
    }
    log_fmt("[Lua:%s] %s", level, msg.c_str());
    return 0;
}

int lua_log_info(lua_State* L) { return lua_rom_log_impl(L, "INFO"); }
int lua_log_warning(lua_State* L) { return lua_rom_log_impl(L, "WARN"); }
int lua_log_error(lua_State* L) { return lua_rom_log_impl(L, "ERROR"); }
int lua_log_debug(lua_State* L) { return lua_rom_log_impl(L, "DEBUG"); }

int lua_paths_profile(lua_State* L) {
    g_lua.pushstring(L, resolve_profile_paths().root.c_str());
    return 1;
}

int lua_paths_plugins(lua_State* L) {
    g_lua.pushstring(L, resolve_profile_paths().plugins.c_str());
    return 1;
}

int lua_paths_plugins_data(lua_State* L) {
    g_lua.pushstring(L, resolve_profile_paths().plugins_data.c_str());
    return 1;
}

int lua_paths_config(lua_State* L) {
    g_lua.pushstring(L, resolve_profile_paths().config.c_str());
    return 1;
}

int lua_paths_content(lua_State* L) {
    static const std::string content = resolve_content_dir();
    g_lua.pushstring(L, content.c_str());
    return 1;
}

int lua_paths_game_install(lua_State* L) {
    static const std::string install_dir = resolve_game_install_dir();
    g_lua.pushstring(L, install_dir.c_str());
    return 1;
}

int lua_path_combine(lua_State* L) {
    const int n = g_lua.gettop(L);
    std::filesystem::path acc;
    for (int i = 1; i <= n; ++i) {
        if (g_lua.type(L, i) != LUA_TSTRING) continue;
        size_t len = 0;
        const char* part = g_lua.tolstring(L, i, &len);
        if (!part || len == 0) continue;
        std::string norm = normalize_slashes(std::string(part, len));
        if (part[0] == '/' && !acc.empty()) {
            // Preserve genuine POSIX absolute paths passed as later arguments;
            // leading backslashes ('\sub') remain relative to `acc`.
            acc = norm;
            continue;
        }
        while (!norm.empty() && !acc.empty() && norm.front() == '/') {
            norm.erase(norm.begin());
        }
        if (acc.empty()) {
            acc = norm;
        } else {
            acc /= norm;
        }
    }
    g_lua.pushstring(L, acc.lexically_normal().string().c_str());
    return 1;
}

int lua_path_get_parent(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (!s) {
        g_lua.pushstring(L, "");
        return 1;
    }
    std::filesystem::path p(normalize_slashes(s));
    g_lua.pushstring(L, p.parent_path().string().c_str());
    return 1;
}

int lua_path_filename(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (!s) {
        g_lua.pushstring(L, "");
        return 1;
    }
    std::filesystem::path p(normalize_slashes(s));
    g_lua.pushstring(L, p.filename().string().c_str());
    return 1;
}

int lua_path_create_directory(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (!s || s[0] == '\0') {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    std::error_code ec;
    const bool ok = std::filesystem::create_directories(normalize_slashes(s), ec) || !ec;
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}

int lua_path_list_entries(lua_State* L, bool want_dirs) {
    const char* s = lua_tostring(L, 1);
    lua_newtable(L);
    if (!s) return 1;
    std::error_code ec;
    int idx = 1;
    for (const auto& entry : std::filesystem::directory_iterator(resolve_mod_fs_path(s), ec)) {
        if (want_dirs ? entry.is_directory(ec) : entry.is_regular_file(ec)) {
            g_lua.pushstring(L, entry.path().string().c_str());
            g_lua.rawseti(L, -2, idx++);
        }
    }
    return 1;
}

int lua_path_get_files(lua_State* L) { return lua_path_list_entries(L, false); }
int lua_path_get_directories(lua_State* L) { return lua_path_list_entries(L, true); }

int lua_path_stem(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (!s) {
        g_lua.pushstring(L, "");
        return 1;
    }
    g_lua.pushstring(L, std::filesystem::path(normalize_slashes(s)).stem().string().c_str());
    return 1;
}

int lua_path_extension(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (!s) {
        g_lua.pushstring(L, "");
        return 1;
    }
    g_lua.pushstring(L, std::filesystem::path(normalize_slashes(s)).extension().string().c_str());
    return 1;
}

int lua_path_exists(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    std::error_code ec;
    g_lua.pushboolean(L, (s && std::filesystem::exists(resolve_mod_fs_path(s), ec)) ? 1 : 0);
    return 1;
}

int lua_path_is_directory(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    std::error_code ec;
    g_lua.pushboolean(L, (s && std::filesystem::is_directory(resolve_mod_fs_path(s), ec)) ? 1 : 0);
    return 1;
}

int lua_path_is_file(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    std::error_code ec;
    g_lua.pushboolean(L, (s && std::filesystem::is_regular_file(resolve_mod_fs_path(s), ec)) ? 1 : 0);
    return 1;
}

int lua_path_copy_file(lua_State* L) {
    const char* src_raw = lua_tostring(L, 1);
    const char* dst_raw = lua_tostring(L, 2);
    if (!src_raw || !dst_raw) {
        g_lua.pushboolean(L, 0);
        g_lua.pushstring(L, "invalid copy_file path");
        return 2;
    }
    const std::filesystem::path src(resolve_mod_fs_path(src_raw));
    const std::filesystem::path dst(normalize_slashes(dst_raw));
    std::error_code ec;
    if (dst.has_parent_path()) {
        std::filesystem::create_directories(dst.parent_path(), ec);
    }
    const bool ok = std::filesystem::copy_file(
        src, dst, std::filesystem::copy_options::overwrite_existing, ec);
    if (!ok) {
        g_lua.pushboolean(L, 0);
        const std::string msg = ec ? ec.message() : "copy_file failed";
        g_lua.pushstring(L, msg.c_str());
        return 2;
    }
    g_lua.pushboolean(L, 1);
    return 1;
}

// ============================================================================
// POSIX Lua Stdlib Compatibility (`io`, `os`, `package`, `require`)
// ============================================================================

LuaFileHandle* check_file_handle(lua_State* L, int idx) {
    if (!g_lua.touserdata) return nullptr;
    return static_cast<LuaFileHandle*>(g_lua.touserdata(L, idx));
}

int push_file_userdata(lua_State* L, FILE* fp, bool owned) {
    if (!g_lua.newuserdata) {
        g_lua.pushnil(L);
        return 1;
    }
    auto* fh = static_cast<LuaFileHandle*>(g_lua.newuserdata(L, sizeof(LuaFileHandle)));
    fh->fp = fp;
    fh->closed = false;
    fh->owned = owned;
    g_lua.getfield(L, LUA_REGISTRYINDEX, kFileMetatable);
    g_lua.setmetatable(L, -2);
    return 1;
}

int lua_file_close(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (!fh) return 0;
    if (!fh->closed && fh->fp && fh->owned) {
        std::fclose(fh->fp);
    }
    fh->fp = nullptr;
    fh->closed = true;
    g_lua.pushboolean(L, 1);
    return 1;
}

int lua_file_gc(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (fh && !fh->closed && fh->fp && fh->owned) {
        std::fclose(fh->fp);
        fh->fp = nullptr;
        fh->closed = true;
    }
    return 0;
}

int lua_file_flush(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "attempt to use a closed file");
        return 2;
    }
    const int rc = std::fflush(fh->fp);
    if (rc == 0) {
        g_lua.pushboolean(L, 1);
        return 1;
    }
    g_lua.pushnil(L);
    g_lua.pushstring(L, std::strerror(errno));
    return 2;
}

bool read_line(FILE* fp, bool keep_newline, std::string& out) {
    out.clear();
    int ch = 0;
    while ((ch = std::fgetc(fp)) != EOF) {
        if (ch == '\n') {
            if (keep_newline) {
                out.push_back('\n');
            } else if (!out.empty() && out.back() == '\r') {
                out.pop_back();
            }
            return true;
        }
        out.push_back(static_cast<char>(ch));
    }
    return !out.empty();
}

int lua_file_read(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        return lua_error_msg(L, "attempt to use a closed file");
    }

    const int n_args = g_lua.gettop(L) - 1;
    const int count = n_args > 0 ? n_args : 1;
    for (int i = 0; i < count; ++i) {
        const int arg_idx = i + 2;
        if (n_args > 0 && g_lua.type(L, arg_idx) == LUA_TNUMBER) {
            const lua_Integer bytes = lua_tointeger(L, arg_idx);
            if (bytes <= 0) {
                const int next = std::fgetc(fh->fp);
                if (next == EOF) {
                    g_lua.pushnil(L);
                } else {
                    std::ungetc(next, fh->fp);
                    g_lua.pushstring(L, "");
                }
                continue;
            }
            std::string buf(static_cast<size_t>(bytes), '\0');
            const size_t nread = std::fread(buf.data(), 1, buf.size(), fh->fp);
            if (nread == 0) {
                g_lua.pushnil(L);
            } else {
                g_lua.pushlstring(L, buf.data(), nread);
            }
            continue;
        }

        const char* fmt = n_args > 0 ? lua_tostring(L, arg_idx) : "*l";
        if (!fmt) fmt = "*l";
        if (std::strcmp(fmt, "*a") == 0 || std::strcmp(fmt, "*all") == 0 || std::strcmp(fmt, "a") == 0) {
            std::string all;
            char chunk[4096];
            size_t nread = 0;
            while ((nread = std::fread(chunk, 1, sizeof(chunk), fh->fp)) > 0) {
                all.append(chunk, nread);
            }
            g_lua.pushlstring(L, all.data(), all.size());
        } else if (std::strcmp(fmt, "*L") == 0 || std::strcmp(fmt, "L") == 0) {
            std::string line;
            if (read_line(fh->fp, true, line)) {
                g_lua.pushlstring(L, line.data(), line.size());
            } else {
                g_lua.pushnil(L);
            }
        } else if (std::strcmp(fmt, "*n") == 0 || std::strcmp(fmt, "n") == 0) {
            double val = 0.0;
            if (std::fscanf(fh->fp, "%lf", &val) == 1) {
                push_lua_number(L, val);
            } else {
                g_lua.pushnil(L);
            }
        } else {
            std::string line;
            if (read_line(fh->fp, false, line)) {
                g_lua.pushlstring(L, line.data(), line.size());
            } else {
                g_lua.pushnil(L);
            }
        }
    }
    return count;
}

int lua_file_write(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        return lua_error_msg(L, "attempt to use a closed file");
    }
    const int top = g_lua.gettop(L);
    for (int i = 2; i <= top; ++i) {
        size_t len = 0;
        const char* s = g_lua.tolstring(L, i, &len);
        if (!s) {
            return lua_error_msg(L, "invalid argument to file:write");
        }
        if (len > 0 && std::fwrite(s, 1, len, fh->fp) != len) {
            g_lua.pushnil(L);
            g_lua.pushstring(L, std::strerror(errno));
            return 2;
        }
    }
    g_lua.pushvalue(L, 1);
    return 1;
}

int lua_file_lines_iter(lua_State* L) {
    g_lua.pushvalue(L, lua_upvalueindex(1));
    LuaFileHandle* fh = check_file_handle(L, -1);
    lua_pop(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        g_lua.pushnil(L);
        return 1;
    }
    std::string line;
    if (read_line(fh->fp, false, line)) {
        g_lua.pushlstring(L, line.data(), line.size());
    } else {
        g_lua.pushnil(L);
    }
    return 1;
}

int lua_file_lines(lua_State* L) {
    if (g_lua.gettop(L) < 1 || !g_lua.touserdata || !g_lua.touserdata(L, 1)) {
        g_lua.pushnil(L);
        return 1;
    }
    g_lua.pushvalue(L, 1);
    g_lua.pushcclosure(L, lua_file_lines_iter, 1);
    return 1;
}

int lua_file_seek(lua_State* L) {
    LuaFileHandle* fh = check_file_handle(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        return lua_error_msg(L, "attempt to use a closed file");
    }
    const char* whence_str = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TSTRING) ? lua_tostring(L, 2) : "cur";
    const long offset = (g_lua.gettop(L) >= 3 && g_lua.type(L, 3) == LUA_TNUMBER)
        ? static_cast<long>(lua_tointeger(L, 3))
        : 0L;
    int whence = SEEK_CUR;
    if (std::strcmp(whence_str, "set") == 0) whence = SEEK_SET;
    else if (std::strcmp(whence_str, "end") == 0) whence = SEEK_END;
    else if (std::strcmp(whence_str, "cur") != 0) {
        return lua_error_msg(L, "invalid option for 'seek'");
    }
    if (std::fseek(fh->fp, offset, whence) != 0) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, std::strerror(errno));
        return 2;
    }
    g_lua.pushinteger(L, static_cast<lua_Integer>(std::ftell(fh->fp)));
    return 1;
}

int lua_io_type(lua_State* L) {
    if (!g_lua.touserdata || !g_lua.getmetatable) {
        g_lua.pushnil(L);
        return 1;
    }
    auto* fh = static_cast<LuaFileHandle*>(g_lua.touserdata(L, 1));
    if (!fh || !g_lua.getmetatable(L, 1)) {
        g_lua.pushnil(L);
        return 1;
    }
    g_lua.getfield(L, LUA_REGISTRYINDEX, kFileMetatable);
    bool match = false;
    if (g_lua.type(L, -1) == LUA_TTABLE && g_lua.type(L, -2) == LUA_TTABLE) {
        g_lua.getfield(L, -1, "__gc");
        g_lua.getfield(L, -3, "__gc");
        // Verify handle has our file methods table (__index) and expected fields.
        lua_pop(L, 2);
        g_lua.getfield(L, -1, "__index");
        g_lua.getfield(L, -3, "__index");
        match = (g_lua.type(L, -1) == LUA_TTABLE && g_lua.type(L, -2) == LUA_TTABLE);
        lua_pop(L, 2);
    }
    lua_pop(L, 2);
    if (!match) {
        g_lua.pushnil(L);
    } else {
        g_lua.pushstring(L, fh->closed ? "closed file" : "file");
    }
    return 1;
}

int lua_io_close(lua_State* L) {
    if (g_lua.gettop(L) >= 1 && g_lua.type(L, 1) != LUA_TNIL) {
        return lua_file_close(L);
    }
    g_lua.getfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
    LuaFileHandle* fh = check_file_handle(L, -1);
    lua_pop(L, 1);
    if (fh && !fh->closed && fh->fp && fh->owned) {
        std::fclose(fh->fp);
        fh->fp = nullptr;
        fh->closed = true;
    }
    g_lua.pushboolean(L, 1);
    return 1;
}

int lua_io_write(lua_State* L) {
    g_lua.getfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
    LuaFileHandle* fh = check_file_handle(L, -1);
    lua_pop(L, 1);
    if (!fh || fh->closed || !fh->fp) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "standard output file is closed");
        return 2;
    }
    const int top = g_lua.gettop(L);
    for (int i = 1; i <= top; ++i) {
        size_t len = 0;
        const char* s = g_lua.tolstring(L, i, &len);
        if (!s) {
            return lua_error_msg(L, "invalid argument to io.write");
        }
        if (len > 0 && std::fwrite(s, 1, len, fh->fp) != len) {
            g_lua.pushnil(L);
            g_lua.pushstring(L, std::strerror(errno));
            return 2;
        }
    }
    g_lua.pushboolean(L, 1);
    return 1;
}

int lua_io_tmpfile(lua_State* L) {
    FILE* fp = std::tmpfile();
    if (!fp) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, std::strerror(errno));
        return 2;
    }
    return push_file_userdata(L, fp, true);
}

int lua_io_open(lua_State* L) {
    const char* raw_path = lua_tostring(L, 1);
    if (!raw_path) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "bad argument #1 to 'open'");
        return 2;
    }
    const char* mode = g_lua.gettop(L) >= 2 ? lua_tostring(L, 2) : "r";
    if (!mode || mode[0] == '\0') mode = "r";

    const bool is_write = mode[0] == 'w' || mode[0] == 'a' || std::strchr(mode, '+') != nullptr;
    const std::string norm_path = is_write ? normalize_slashes(raw_path) : resolve_mod_fs_path(raw_path);
    if (is_write) {
        std::error_code ec;
        const std::filesystem::path parent = std::filesystem::path(norm_path).parent_path();
        if (!parent.empty()) {
            std::filesystem::create_directories(parent, ec);
        }
    }
    FILE* fp = std::fopen(norm_path.c_str(), mode);
    if (!fp) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, std::strerror(errno));
        g_lua.pushinteger(L, errno);
        return 3;
    }
    return push_file_userdata(L, fp, true);
}

int lua_io_output(lua_State* L) {
    if (g_lua.gettop(L) == 0 || g_lua.type(L, 1) == LUA_TNIL) {
        g_lua.getfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
        return 1;
    }
    if (g_lua.type(L, 1) == LUA_TSTRING) {
        const std::string norm_path = resolve_mod_fs_path(lua_tostring(L, 1));
        FILE* fp = std::fopen(norm_path.c_str(), "w");
        if (!fp) {
            return lua_error_msg(L, std::strerror(errno));
        }
        push_file_userdata(L, fp, true);
    } else {
        g_lua.pushvalue(L, 1);
    }
    g_lua.pushvalue(L, -1);
    g_lua.setfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
    return 1;
}

int lua_io_flush(lua_State* L) {
    g_lua.getfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
    LuaFileHandle* fh = check_file_handle(L, -1);
    lua_pop(L, 1);
    if (fh && !fh->closed && fh->fp) {
        std::fflush(fh->fp);
    }
    return 0;
}

int lua_io_lines_global(lua_State* L) {
    if (g_lua.gettop(L) >= 1 && g_lua.type(L, 1) == LUA_TSTRING) {
        const std::string norm_path = resolve_mod_fs_path(lua_tostring(L, 1));
        FILE* fp = std::fopen(norm_path.c_str(), "r");
        if (!fp) {
            return lua_error_msg(L, std::strerror(errno));
        }
        push_file_userdata(L, fp, true);
        g_lua.pushcclosure(L, lua_file_lines_iter, 1);
        return 1;
    }
    g_lua.pushnil(L);
    return 1;
}

int lua_os_remove(lua_State* L) {
    const char* raw_path = lua_tostring(L, 1);
    if (!raw_path) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "invalid path");
        return 2;
    }
    std::error_code ec;
    const bool ok = std::filesystem::remove(normalize_slashes(raw_path), ec);
    if (ok) {
        g_lua.pushboolean(L, 1);
        return 1;
    }
    g_lua.pushnil(L);
    g_lua.pushstring(L, ec.message().c_str());
    return 2;
}

int lua_os_clock(lua_State* L) {
    push_lua_number(L, static_cast<double>(std::clock()) / static_cast<double>(CLOCKS_PER_SEC));
    return 1;
}

int lua_os_time(lua_State* L) {
    g_lua.pushinteger(L, static_cast<lua_Integer>(std::time(nullptr)));
    return 1;
}

int lua_os_getenv(lua_State* L) {
    const char* name = lua_tostring(L, 1);
    const char* val = name ? std::getenv(name) : nullptr;
    if (val) {
        g_lua.pushstring(L, val);
    } else {
        g_lua.pushnil(L);
    }
    return 1;
}

void scan_plugin_data_packages(const std::string& guid, const std::filesystem::path& data_dir);

int lua_os_execute(lua_State* L) {
    if (g_lua.gettop(L) == 0 || g_lua.type(L, 1) == LUA_TNIL) {
        g_lua.pushboolean(L, 0);
        return 1;
    }

    const char* cmd = lua_tostring(L, 1);
    if (!cmd) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "exit");
        g_lua.pushinteger(L, 1);
        return 3;
    }

    melskin::ColormapArgs args;
    if (!melskin::try_parse_command(cmd, args)) {
        log_fmt("[Lua:WARN] os.execute blocked unsupported command");
        g_lua.pushnil(L);
        g_lua.pushstring(L, "exit");
        g_lua.pushinteger(L, 1);
        return 3;
    }

    const ProfilePaths paths = resolve_profile_paths();
    if (!melskin::is_path_within_directory(args.path, paths.plugins_data)) {
        log_fmt("[Lua:WARN] os.execute blocked command targeting path outside plugins_data");
        g_lua.pushnil(L);
        g_lua.pushstring(L, "exit");
        g_lua.pushinteger(L, 1);
        return 3;
    }

    std::string err;
    if (melskin::generate_custom_pkg(args, err)) {
        const std::filesystem::path data_dir(args.path);
        scan_plugin_data_packages(data_dir.filename().string(), data_dir);
        log_fmt("Native MelSkin colormap generated zerp-MelSkinCustom.pkg");
        g_lua.pushboolean(L, 1);
        g_lua.pushstring(L, "exit");
        g_lua.pushinteger(L, 0);
        return 3;
    }

    log_fmt("[Lua:ERROR] Native MelSkin colormap failed: %s", err.c_str());
    g_lua.pushnil(L);
    g_lua.pushstring(L, "exit");
    g_lua.pushinteger(L, 1);
    return 3;
}

int lua_os_rename(lua_State* L) {
    const char* old_p = lua_tostring(L, 1);
    const char* new_p = lua_tostring(L, 2);
    if (!old_p || !new_p) {
        g_lua.pushnil(L);
        g_lua.pushstring(L, "invalid path");
        return 2;
    }
    std::error_code ec;
    std::filesystem::rename(normalize_slashes(old_p), normalize_slashes(new_p), ec);
    if (!ec) {
        g_lua.pushboolean(L, 1);
        return 1;
    }
    g_lua.pushnil(L);
    g_lua.pushstring(L, ec.message().c_str());
    return 2;
}

int lua_os_difftime(lua_State* L) {
    const time_t t2 = static_cast<time_t>(lua_tonumber(L, 1));
    const time_t t1 = static_cast<time_t>(g_lua.gettop(L) >= 2 ? lua_tonumber(L, 2) : 0.0);
    push_lua_number(L, std::difftime(t2, t1));
    return 1;
}

int lua_os_date(lua_State* L) {
    const char* fmt = (g_lua.gettop(L) >= 1 && g_lua.type(L, 1) == LUA_TSTRING) ? lua_tostring(L, 1) : "%c";
    const time_t t = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TNUMBER)
        ? static_cast<time_t>(lua_tointeger(L, 2))
        : std::time(nullptr);
    bool utc = false;
    if (fmt && fmt[0] == '!') {
        utc = true;
        ++fmt;
    }
    std::tm tm_buf{};
    std::tm* tm_ptr = utc ? ::gmtime_r(&t, &tm_buf) : ::localtime_r(&t, &tm_buf);
    if (!tm_ptr) {
        g_lua.pushnil(L);
        return 1;
    }
    if (fmt && std::strcmp(fmt, "*t") == 0) {
        lua_newtable(L);
        g_lua.pushinteger(L, tm_ptr->tm_sec); g_lua.setfield(L, -2, "sec");
        g_lua.pushinteger(L, tm_ptr->tm_min); g_lua.setfield(L, -2, "min");
        g_lua.pushinteger(L, tm_ptr->tm_hour); g_lua.setfield(L, -2, "hour");
        g_lua.pushinteger(L, tm_ptr->tm_mday); g_lua.setfield(L, -2, "day");
        g_lua.pushinteger(L, tm_ptr->tm_mon + 1); g_lua.setfield(L, -2, "month");
        g_lua.pushinteger(L, tm_ptr->tm_year + 1900); g_lua.setfield(L, -2, "year");
        g_lua.pushinteger(L, tm_ptr->tm_wday + 1); g_lua.setfield(L, -2, "wday");
        g_lua.pushinteger(L, tm_ptr->tm_yday + 1); g_lua.setfield(L, -2, "yday");
        g_lua.pushboolean(L, tm_ptr->tm_isdst > 0 ? 1 : 0); g_lua.setfield(L, -2, "isdst");
        return 1;
    }
    if (!fmt || fmt[0] == '\0') {
        g_lua.pushstring(L, "");
        return 1;
    }
    char out_buf[512];
    const size_t n = std::strftime(out_buf, sizeof(out_buf), fmt, tm_ptr);
    g_lua.pushlstring(L, out_buf, n);
    return 1;
}

bool try_load_lua_module_file(lua_State* L, const std::filesystem::path& file_path, const char* modname) {
    std::error_code ec;
    if (!std::filesystem::is_regular_file(file_path, ec)) {
        return false;
    }
    std::ifstream in(file_path, std::ios::binary);
    if (!in) {
        return false;
    }
    std::stringstream ss;
    ss << in.rdbuf();
    std::string code = ss.str();
    strip_utf8_bom(code);
    const std::string chunk_name = "@" + file_path.string();
    if (g_lua.loadbufferx(L, code.data(), code.size(), chunk_name.c_str(), "t") != LUA_OK) {
        if (g_lua.error) g_lua.error(L);
        return true;
    }
    g_lua.pushstring(L, modname);
    if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
        if (g_lua.error) g_lua.error(L);
        return true;
    }
    if (g_lua.type(L, -1) == LUA_TNIL) {
        lua_pop(L, 1);
        g_lua.pushboolean(L, 1);
    }
    return true;
}

int lua_require_impl(lua_State* L) {
    const char* modname = lua_tostring(L, 1);
    if (!modname) {
        return lua_error_msg(L, "bad argument #1 to 'require' (string expected)");
    }

    g_lua.getglobal(L, "package");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
        lua_newtable(L);
        g_lua.setfield(L, -2, "loaded");
        lua_newtable(L);
        g_lua.setfield(L, -2, "preload");
        g_lua.pushvalue(L, -1);
        g_lua.setglobal(L, "package");
    }
    const int pkg_idx = g_lua.gettop(L);

    g_lua.getfield(L, pkg_idx, "loaded");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
        g_lua.pushvalue(L, -1);
        g_lua.setfield(L, pkg_idx, "loaded");
    }
    const int loaded_idx = g_lua.gettop(L);

    g_lua.getfield(L, loaded_idx, modname);
    if (g_lua.type(L, -1) != LUA_TNIL) {
        return 1;
    }
    lua_pop(L, 1);

    // 1. Check package.preload[modname]
    g_lua.getfield(L, pkg_idx, "preload");
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        g_lua.getfield(L, -1, modname);
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            g_lua.pushstring(L, modname);
            if (lua_pcall(L, 1, 1, 0) != LUA_OK) {
                if (g_lua.error) return g_lua.error(L);
                return 1;
            }
            if (g_lua.type(L, -1) == LUA_TNIL) {
                lua_pop(L, 1);
                g_lua.pushboolean(L, 1);
            }
            g_lua.pushvalue(L, -1);
            g_lua.setfield(L, loaded_idx, modname);
            return 1;
        }
        lua_pop(L, 1);
    }
    lua_pop(L, 1);

    // 2. Check package.path patterns and active _PLUGIN folder if present.
    std::string rel = normalize_slashes(modname);
    std::replace(rel.begin(), rel.end(), '.', '/');

    std::vector<std::string> templates;
    g_lua.getglobal(L, "_PLUGIN");
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        g_lua.getfield(L, -1, "plugins_mod_folder_path");
        if (const char* pdir = lua_tostring(L, -1)) {
            templates.push_back(std::string(pdir) + "/?.lua");
            templates.push_back(std::string(pdir) + "/?/init.lua");
        }
        lua_pop(L, 1);
    }
    lua_pop(L, 1);

    g_lua.getfield(L, pkg_idx, "path");
    if (const char* ppath = lua_tostring(L, -1)) {
        std::istringstream iss(ppath);
        std::string item;
        while (std::getline(iss, item, ';')) {
            if (!item.empty()) templates.push_back(normalize_slashes(item));
        }
    }
    lua_pop(L, 1);

    for (const auto& tmpl : templates) {
        std::string candidate = tmpl;
        const size_t q = candidate.find('?');
        if (q != std::string::npos) {
            candidate.replace(q, 1, rel);
        }
        if (try_load_lua_module_file(L, candidate, modname)) {
            g_lua.pushvalue(L, -1);
            g_lua.setfield(L, loaded_idx, modname);
            return 1;
        }
    }

    lua_pop(L, 2);  // loaded, package
    const std::string err = std::string("module '") + modname + "' not found";
    return lua_error_msg(L, err.c_str());
}

void set_cfunc_if_nil(lua_State* L, const char* field, lua_CFunction fn) {
    g_lua.getfield(L, -1, field);
    const bool is_nil = (g_lua.type(L, -1) == LUA_TNIL);
    lua_pop(L, 1);
    if (is_nil) {
        set_cfunc(L, field, fn);
    }
}

void init_lua_stdlib_compat(lua_State* L) {
    // Ensure File metatable exists in registry.
    g_lua.getfield(L, LUA_REGISTRYINDEX, kFileMetatable);
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);  // mt
        set_cfunc(L, "__gc", lua_file_gc);

        lua_newtable(L);  // methods
        set_cfunc(L, "read", lua_file_read);
        set_cfunc(L, "write", lua_file_write);
        set_cfunc(L, "lines", lua_file_lines);
        set_cfunc(L, "seek", lua_file_seek);
        set_cfunc(L, "flush", lua_file_flush);
        set_cfunc(L, "close", lua_file_close);
        g_lua.setfield(L, -2, "__index");

        g_lua.setfield(L, LUA_REGISTRYINDEX, kFileMetatable);
    } else {
        lua_pop(L, 1);
    }

    // Install POSIX `io` if missing or augment missing functions.
    g_lua.getglobal(L, "io");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
        set_cfunc(L, "open", lua_io_open);
        set_cfunc(L, "output", lua_io_output);
        set_cfunc(L, "flush", lua_io_flush);
        set_cfunc(L, "lines", lua_io_lines_global);
        set_cfunc(L, "type", lua_io_type);
        set_cfunc(L, "close", lua_io_close);
        set_cfunc(L, "write", lua_io_write);
        set_cfunc(L, "tmpfile", lua_io_tmpfile);

        push_file_userdata(L, stdout, false);
        g_lua.pushvalue(L, -1);
        g_lua.setfield(L, LUA_REGISTRYINDEX, kIoOutputRegistryKey);
        g_lua.setfield(L, -2, "stdout");

        push_file_userdata(L, stderr, false);
        g_lua.setfield(L, -2, "stderr");

        push_file_userdata(L, stdin, false);
        g_lua.setfield(L, -2, "stdin");

        g_lua.setglobal(L, "io");
    } else {
        set_cfunc_if_nil(L, "open", lua_io_open);
        set_cfunc_if_nil(L, "type", lua_io_type);
        set_cfunc_if_nil(L, "close", lua_io_close);
        set_cfunc_if_nil(L, "write", lua_io_write);
        set_cfunc_if_nil(L, "tmpfile", lua_io_tmpfile);
        lua_pop(L, 1);
    }

    // Install missing `os` helpers individually without clobbering existing game entries.
    g_lua.getglobal(L, "os");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
    }
    set_cfunc_if_nil(L, "remove", lua_os_remove);
    set_cfunc_if_nil(L, "rename", lua_os_rename);
    set_cfunc_if_nil(L, "clock", lua_os_clock);
    set_cfunc_if_nil(L, "time", lua_os_time);
    set_cfunc_if_nil(L, "difftime", lua_os_difftime);
    set_cfunc_if_nil(L, "date", lua_os_date);
    set_cfunc_if_nil(L, "getenv", lua_os_getenv);
    set_cfunc(L, "execute", lua_os_execute);
    g_lua.setglobal(L, "os");

    // Install `package` + `require` with `lpeg` preloaded for SJSON (`hsjson.lua:416`).
    g_lua.getglobal(L, "package");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
    }
    g_lua.getfield(L, -1, "loaded");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
        g_lua.pushvalue(L, -1);
        g_lua.setfield(L, -3, "loaded");
    }
    lua_pop(L, 1);

    g_lua.getfield(L, -1, "preload");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        lua_newtable(L);
        g_lua.pushvalue(L, -1);
        g_lua.setfield(L, -3, "preload");
    }
    set_cfunc(L, "lpeg", luaopen_lpeg);
    lua_pop(L, 1);  // preload
    g_lua.setglobal(L, "package");

    g_lua.getglobal(L, "require");
    if (g_lua.type(L, -1) == LUA_TNIL) {
        lua_pop(L, 1);
        lua_pushcfunction(L, lua_require_impl);
        g_lua.setglobal(L, "require");
    } else {
        lua_pop(L, 1);
    }

    // Wrap global `loadfile` so Windows-style & Hades 1 paths resolve through `resolve_mod_fs_path`.
    auto lua_loadfile_compat = +[](lua_State* state) -> int {
        const char* raw_path = g_lua.gettop(state) >= 1 ? lua_tostring(state, 1) : nullptr;
        if (!raw_path || !g_lua.loadbufferx) {
            g_lua.pushnil(state);
            g_lua.pushstring(state, "loadfile: invalid filename");
            return 2;
        }
        const std::string resolved = resolve_mod_fs_path(raw_path);
        std::ifstream in(resolved, std::ios::binary);
        if (!in) {
            g_lua.pushnil(state);
            const std::string err = "cannot open " + resolved + ": " + std::strerror(errno);
            g_lua.pushstring(state, err.c_str());
            return 2;
        }
        std::stringstream ss;
        ss << in.rdbuf();
        std::string code = ss.str();
        if (code.size() >= 3 &&
            static_cast<unsigned char>(code[0]) == 0xEF &&
            static_cast<unsigned char>(code[1]) == 0xBB &&
            static_cast<unsigned char>(code[2]) == 0xBF) {
            code.erase(0, 3);
        }
        const char* mode = (g_lua.gettop(state) >= 2 && g_lua.type(state, 2) == LUA_TSTRING)
                               ? lua_tostring(state, 2)
                               : "bt";
        const std::string chunk_name = "@" + resolved;
        if (g_lua.loadbufferx(state, code.data(), code.size(), chunk_name.c_str(), mode) != LUA_OK) {
            g_lua.pushnil(state);
            g_lua.pushvalue(state, -2);
            return 2;
        }
        if (g_lua.gettop(state) >= 3 && g_lua.type(state, 3) != LUA_TNIL && g_lua.setupvalue) {
            g_lua.pushvalue(state, 3);
            if (!g_lua.setupvalue(state, -2, 1)) {
                lua_pop(state, 1);
            }
        }
        return 1;
    };
    lua_pushcfunction(L, lua_loadfile_compat);
    g_lua.setglobal(L, "loadfile");
}

// ============================================================================
// Import Hooks & SJSON Callback Registry
// ============================================================================

int lua_on_import_register(lua_State* L, const char* list_key) {
    if (g_lua.type(L, 1) != LUA_TFUNCTION) {
        return 0;
    }
    g_lua.getglobal(L, "rom");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        return 0;
    }
    g_lua.getfield(L, -1, "on_import");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 2);
        return 0;
    }
    g_lua.getfield(L, -1, list_key);
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        const int next_idx = static_cast<int>(g_lua.rawlen(L, -1)) + 1;
        g_lua.pushvalue(L, 1);
        g_lua.rawseti(L, -2, next_idx);
    }
    lua_pop(L, 3);
    return 0;
}

int lua_on_import_pre(lua_State* L) { return lua_on_import_register(L, "_pre"); }
int lua_on_import_post(lua_State* L) { return lua_on_import_register(L, "_post"); }

int lua_data_on_sjson_read_as_string(lua_State* L) {
    if (g_lua.type(L, 1) != LUA_TFUNCTION) {
        return 0;
    }
    const char* path = g_lua.gettop(L) >= 2 ? lua_tostring(L, 2) : nullptr;
    g_lua.pushvalue(L, 1);
    const int fn_ref = g_lua.ref(L, LUA_REGISTRYINDEX);
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        g_state_callbacks[L].sjson_hooks.push_back(
            SjsonHook{path ? normalize_sjson_path(path) : std::string{}, fn_ref});
    }
    if (path) {
        log_fmt("Registered SJSON hook for %s", path);
    }
    return 0;
}

std::mutex g_redirect_mutex;
std::unordered_map<std::string, std::string> g_file_redirects;       // normalized relpath (lowercase) -> abs path
std::unordered_map<std::string, std::string> g_filename_redirects;   // normalized basename (lowercase) -> abs path
std::unordered_map<uint32_t, std::vector<uint32_t>> g_package_overrides;
std::string g_pending_audio_bank_path;

std::string normalize_rel_key(std::string_view p) {
    std::string out = normalize_sjson_path(p);
    while (!out.empty() && out.front() == '/') {
        out.erase(out.begin());
    }
    while (!out.empty() && out.back() == '/') {
        out.pop_back();
    }
    return out;
}

bool register_redirect_entry(const std::string& rel_key_raw, const std::string& abs_path) {
    const std::string rel_key = normalize_rel_key(rel_key_raw);
    const std::string norm_abs = normalize_slashes(abs_path);
    if (rel_key.empty() || norm_abs.empty()) {
        return false;
    }
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    g_file_redirects[rel_key] = norm_abs;
    const auto slash = rel_key.rfind('/');
    const std::string base = (slash != std::string::npos) ? rel_key.substr(slash + 1) : rel_key;
    if (!base.empty() && g_filename_redirects.find(base) == g_filename_redirects.end()) {
        g_filename_redirects[base] = norm_abs;
    }
    return true;
}

void scan_sjson_data_directory(const std::filesystem::path& base_dir) {
    std::error_code ec;
    if (!std::filesystem::is_directory(base_dir, ec)) {
        return;
    }
    for (const auto& entry : std::filesystem::recursive_directory_iterator(base_dir, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        if (to_ascii_lower(entry.path().extension().string()) != ".sjson") continue;
        const auto rel = std::filesystem::relative(entry.path(), base_dir, ec);
        if (ec) continue;
        register_redirect_entry("Game/" + rel.generic_string(), entry.path().string());
    }
}

void scan_plugin_content_directory(const std::filesystem::path& content_dir) {
    std::error_code ec;
    if (!std::filesystem::is_directory(content_dir, ec)) {
        return;
    }
    static const std::filesystem::path vanilla_content = resolve_content_dir();
    for (const auto& entry : std::filesystem::recursive_directory_iterator(content_dir, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        const std::string fname = entry.path().filename().string();
        if (fname.empty() || fname[0] == '.') continue;
        const auto rel = std::filesystem::relative(entry.path(), content_dir, ec);
        if (ec) continue;
        const std::string rel_str = rel.generic_string();
        if (!vanilla_content.empty() && std::filesystem::is_regular_file(vanilla_content / rel_str, ec)) {
            continue;
        }
        register_redirect_entry(rel_str, entry.path().string());
    }
}

void scan_plugin_data_packages(const std::string& guid, const std::filesystem::path& data_dir) {
    std::error_code ec;
    if (!std::filesystem::is_directory(data_dir, ec)) {
        return;
    }
    auto is_pkg_file = [](const std::filesystem::path& p) {
        const std::string ext = to_ascii_lower(p.extension().string());
        return ext == ".pkg" || ext == ".pkg_manifest";
    };

    const std::filesystem::path dir_720p = data_dir / "720p";
    for (const auto& entry : std::filesystem::directory_iterator(data_dir, ec)) {
        if (!entry.is_regular_file(ec) || !is_pkg_file(entry.path())) {
            continue;
        }
        const std::string fname = entry.path().filename().string();
        if (fname.empty() || fname[0] == '.') {
            continue;
        }
        const std::string abs = entry.path().string();
        register_redirect_entry("Packages/1080p/" + guid + fname, abs);
        register_redirect_entry("Packages/1080p/" + fname, abs);
        if (!std::filesystem::is_regular_file(dir_720p / fname, ec)) {
            register_redirect_entry("Packages/720p/" + guid + fname, abs);
            register_redirect_entry("Packages/720p/" + fname, abs);
        }
    }

    if (std::filesystem::is_directory(dir_720p, ec)) {
        for (const auto& entry : std::filesystem::directory_iterator(dir_720p, ec)) {
            if (!entry.is_regular_file(ec) || !is_pkg_file(entry.path())) {
                continue;
            }
            const std::string fname = entry.path().filename().string();
            if (fname.empty() || fname[0] == '.') {
                continue;
            }
            const std::string abs = entry.path().string();
            register_redirect_entry("Packages/720p/" + guid + fname, abs);
            register_redirect_entry("Packages/720p/" + fname, abs);
        }
    }
}

int lua_data_get_hash_guid_from_string(lua_State* L) {
    size_t len = 0;
    const char* s = g_lua.tolstring(L, 1, &len);
    if (!s) {
        g_lua.pushinteger(L, 0);
        return 1;
    }
    using LookupFn = uint32_t (*)(const char*, size_t);
    static auto lookup = reinterpret_cast<LookupFn>(
        macho::resolve_local_symbol("__ZN3sgg8HashGuid6LookupEPKcm"));
    if (!lookup) {
        g_lua.pushinteger(L, 0);
        return 1;
    }
    const uint32_t id = lookup(s, len);
    push_lua_number(L, static_cast<double>(id));
    return 1;
}

int lua_data_get_string_from_hash_guid(lua_State* L) {
    const uint32_t id = static_cast<uint32_t>(lua_tonumber(L, 1));
    static auto* g_str_buf_ptr = reinterpret_cast<const char**>(
        macho::resolve_local_symbol("__ZN3sgg8HashGuid13gStringBufferE"));
    if (!g_str_buf_ptr || !*g_str_buf_ptr) {
        g_lua.pushstring(L, "");
        return 1;
    }
    g_lua.pushstring(L, &(*g_str_buf_ptr)[id]);
    return 1;
}

int lua_data_load_package_overrides_set(lua_State* L) {
    const uint32_t id = static_cast<uint32_t>(lua_tonumber(L, 1));
    std::vector<uint32_t> overrides;
    if (g_lua.type(L, 2) == LUA_TTABLE) {
        const int tbl = g_lua.absindex(L, 2);
        const int len = static_cast<int>(g_lua.rawlen ? g_lua.rawlen(L, tbl) : 0);
        for (int i = 1; i <= len; ++i) {
            g_lua.rawgeti(L, tbl, i);
            if (g_lua.type(L, -1) == LUA_TNUMBER) {
                overrides.push_back(static_cast<uint32_t>(lua_tonumber(L, -1)));
            }
            lua_pop(L, 1);
        }
    }
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    if (overrides.empty()) {
        g_package_overrides.erase(id);
    } else {
        g_package_overrides[id] = std::move(overrides);
    }
    return 0;
}

int lua_data_load_package_overrides_get(lua_State* L) {
    const uint32_t id = static_cast<uint32_t>(lua_tonumber(L, 1));
    lua_newtable(L);
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    if (auto it = g_package_overrides.find(id); it != g_package_overrides.end()) {
        int idx = 1;
        for (uint32_t ov : it->second) {
            push_lua_number(L, static_cast<double>(ov));
            g_lua.rawseti(L, -2, idx++);
        }
    }
    return 1;
}

int lua_data_register_sjson_file(lua_State* L) {
    const char* raw = lua_tostring(L, 1);
    if (!raw) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const std::string norm = normalize_slashes(raw);
    const std::string marker = "hell2modding-sjson/";
    const auto pos = to_ascii_lower(norm).find(marker);
    if (pos == std::string::npos) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const std::string rel = "Game/" + norm.substr(pos + marker.size());
    g_lua.pushboolean(L, register_redirect_entry(rel, norm) ? 1 : 0);
    return 1;
}

int lua_data_register_content_directory(lua_State* L) {
    const char* raw = lua_tostring(L, 1);
    if (raw) {
        scan_sjson_data_directory(normalize_slashes(raw));
    }
    return 0;
}

int lua_data_register_file_redirect(lua_State* L) {
    const char* rel = lua_tostring(L, 1);
    const char* abs = lua_tostring(L, 2);
    g_lua.pushboolean(L, (rel && abs && register_redirect_entry(rel, abs)) ? 1 : 0);
    return 1;
}

int lua_data_register_plugin_file(lua_State* L) {
    const char* filename_raw = lua_tostring(L, 1);
    const char* abs_raw = lua_tostring(L, 2);
    if (!filename_raw || !abs_raw) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const std::string fname = normalize_slashes(filename_raw);
    const std::string abs = normalize_slashes(abs_raw);
    const std::string lower = to_ascii_lower(fname);
    bool ok = false;
    if (ends_with_ci(lower, ".map_text")) {
        ok = register_redirect_entry("Maps/" + fname, abs);
    } else if (ends_with_ci(lower, ".thing_bin")) {
        ok = register_redirect_entry("Maps/bin/" + fname, abs);
    } else if (ends_with_ci(lower, ".bik") || ends_with_ci(lower, ".bik_atlas")) {
        const bool is_720 = to_ascii_lower(abs).find("/720p/") != std::string::npos;
        ok = register_redirect_entry(std::string(is_720 ? "Movies/720p/" : "Movies/1080p/") + fname, abs);
    } else if (ends_with_ci(lower, ".fsb") || ends_with_ci(lower, ".txt")) {
        ok = register_redirect_entry("Audio/Desktop/VO/" + fname, abs);
    } else if (ends_with_ci(lower, ".pkg") || ends_with_ci(lower, ".pkg_manifest")) {
        const bool is_720 = to_ascii_lower(abs).find("/720p/") != std::string::npos;
        ok = register_redirect_entry(std::string(is_720 ? "Packages/720p/" : "Packages/1080p/") + fname, abs);
    }
    g_lua.pushboolean(L, ok ? 1 : 0);
    return 1;
}

int lua_audio_load_bank(lua_State* L) {
    const char* raw_path = lua_tostring(L, 1);
    if (!raw_path) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    struct EastlStringView {
        const char* data;
        size_t size;
    };
    using LoadBankFn = void (*)(EastlStringView, uint8_t);
    static auto load_bank = reinterpret_cast<LoadBankFn>(
        macho::resolve_local_symbol("__ZN3sgg12AudioManager8LoadBankEN5eastl17basic_string_viewIcEENS_12PackageGroupE"));
    if (!load_bank) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const std::string resolved = resolve_mod_fs_path(raw_path);
    const std::string stem = std::filesystem::path(resolved).stem().string();
    set_pending_audio_bank_path(resolved);
    load_bank(EastlStringView{stem.c_str(), stem.size()}, 2 /*PackageGroup::Base*/);
    set_pending_audio_bank_path({});
    g_lua.pushboolean(L, 1);
    return 1;
}

int lua_mods_on_all_mods_loaded(lua_State* L) {
    if (g_lua.type(L, 1) != LUA_TFUNCTION) {
        return 0;
    }

    bool already_loaded = false;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        already_loaded = g_state_callbacks[L].all_mods_loaded;
    }
    if (already_loaded) {
        g_lua.pushvalue(L, 1);
        if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
            const char* err = lua_tostring(L, -1);
            log_fmt("on_all_mods_loaded callback error: %s", err ? err : "<unknown>");
            lua_pop(L, 1);
        }
        return 0;
    }

    g_lua.pushvalue(L, 1);
    const int cb_ref = g_lua.ref(L, LUA_REGISTRYINDEX);

    int plugin_ref = -1;
    g_lua.getglobal(L, "_PLUGIN");
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        plugin_ref = g_lua.ref(L, LUA_REGISTRYINDEX);
    } else {
        lua_pop(L, 1);
    }

    std::lock_guard<std::mutex> lock(g_state_mutex);
    g_state_callbacks[L].all_mods_loaded_hooks.push_back(AllModsLoadedHook{cb_ref, plugin_ref});
    return 0;
}

// ============================================================================
// TOML Codec (`rom.toml.decodeFromFile` / `encodeToFile`) & `rom.config`
// ============================================================================

std::string strip_comment_outside_quotes(const std::string& line) {
    bool in_double = false;
    bool in_single = false;
    bool escaped = false;
    for (size_t i = 0; i < line.size(); ++i) {
        const char c = line[i];
        if (in_double) {
            if (escaped) escaped = false;
            else if (c == '\\') escaped = true;
            else if (c == '"') in_double = false;
        } else if (in_single) {
            if (c == '\'') in_single = false;
        } else {
            if (c == '"') in_double = true;
            else if (c == '\'') in_single = true;
            else if (c == '#') return line.substr(0, i);
        }
    }
    return line;
}

std::string unescape_toml_string(const std::string& raw, bool is_basic) {
    if (raw.size() < 2) return raw;
    const std::string inner = raw.substr(1, raw.size() - 2);
    if (!is_basic) return inner;
    std::string out;
    out.reserve(inner.size());
    for (size_t i = 0; i < inner.size(); ++i) {
        if (inner[i] == '\\' && i + 1 < inner.size()) {
            const char next = inner[++i];
            switch (next) {
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case '\\': out.push_back('\\'); break;
                case '"': out.push_back('"'); break;
                default: out.push_back(next); break;
            }
        } else {
            out.push_back(inner[i]);
        }
    }
    return out;
}

std::vector<std::string> split_toml_path(const std::string& header) {
    std::vector<std::string> parts;
    std::string cur;
    bool in_double = false;
    bool in_single = false;
    bool was_quoted = false;
    for (size_t i = 0; i < header.size(); ++i) {
        const char c = header[i];
        if (in_double) {
            if (c == '\\' && i + 1 < header.size()) {
                cur.push_back(header[++i]);
            } else if (c == '"') {
                in_double = false;
            } else {
                cur.push_back(c);
            }
        } else if (in_single) {
            if (c == '\'') in_single = false;
            else cur.push_back(c);
        } else if (c == '"') {
            in_double = true;
            was_quoted = true;
        } else if (c == '\'') {
            in_single = true;
            was_quoted = true;
        } else if (c == '.') {
            std::string trimmed = was_quoted ? cur : trim_copy(cur);
            if (!trimmed.empty()) parts.push_back(trimmed);
            cur.clear();
            was_quoted = false;
        } else {
            cur.push_back(c);
        }
    }
    std::string trimmed = was_quoted ? cur : trim_copy(cur);
    if (!trimmed.empty()) parts.push_back(trimmed);
    return parts;
}

void push_target_section_table(lua_State* L, int root_idx, const std::vector<std::string>& path_parts) {
    g_lua.pushvalue(L, root_idx);
    for (const auto& part : path_parts) {
        g_lua.getfield(L, -1, part.c_str());
        if (g_lua.type(L, -1) != LUA_TTABLE) {
            lua_pop(L, 1);
            lua_newtable(L);
            g_lua.pushvalue(L, -1);
            g_lua.setfield(L, -3, part.c_str());
        }
        g_lua.remove(L, -2);
    }
}

void push_toml_value(lua_State* L, const std::string& val_raw) {
    const std::string val = trim_copy(val_raw);
    if (val == "true" || val == "false") {
        g_lua.pushboolean(L, val == "true" ? 1 : 0);
        return;
    }
    if (val.size() >= 2 && val.front() == '"' && val.back() == '"') {
        const std::string s = unescape_toml_string(val, true);
        g_lua.pushlstring(L, s.data(), s.size());
        return;
    }
    if (val.size() >= 2 && val.front() == '\'' && val.back() == '\'') {
        const std::string s = unescape_toml_string(val, false);
        g_lua.pushlstring(L, s.data(), s.size());
        return;
    }
    if (val.size() >= 2 && ((val.front() == '[' && val.back() == ']') || (val.front() == '{' && val.back() == '}'))) {
        const bool is_inline_table = (val.front() == '{');
        lua_newtable(L);
        const std::string inner = val.substr(1, val.size() - 2);
        std::vector<std::string> items;
        std::string cur;
        bool in_double = false;
        bool in_single = false;
        int nest_depth = 0;
        for (size_t i = 0; i < inner.size(); ++i) {
            const char c = inner[i];
            if (in_double) {
                cur.push_back(c);
                if (c == '\\' && i + 1 < inner.size()) {
                    cur.push_back(inner[++i]);
                } else if (c == '"') {
                    in_double = false;
                }
            } else if (in_single) {
                cur.push_back(c);
                if (c == '\'') in_single = false;
            } else if (c == '"') {
                in_double = true;
                cur.push_back(c);
            } else if (c == '\'') {
                in_single = true;
                cur.push_back(c);
            } else if (c == '[' || c == '{') {
                ++nest_depth;
                cur.push_back(c);
            } else if (c == ']' || c == '}') {
                --nest_depth;
                cur.push_back(c);
            } else if (c == ',' && nest_depth == 0) {
                std::string t = trim_copy(cur);
                if (!t.empty()) items.push_back(t);
                cur.clear();
            } else {
                cur.push_back(c);
            }
        }
        std::string last_item = trim_copy(cur);
        if (!last_item.empty()) items.push_back(last_item);

        if (is_inline_table) {
            const int tbl_idx = g_lua.gettop(L);
            for (const auto& item : items) {
                const auto eq = item.find('=');
                if (eq == std::string::npos) continue;
                auto key_parts = split_toml_path(trim_copy(item.substr(0, eq)));
                const std::string sub_val = trim_copy(item.substr(eq + 1));
                if (key_parts.empty() || sub_val.empty()) continue;
                const std::string leaf = key_parts.back();
                key_parts.pop_back();
                push_target_section_table(L, tbl_idx, key_parts);
                push_toml_value(L, sub_val);
                g_lua.setfield(L, -2, leaf.c_str());
                lua_pop(L, 1);
            }
        } else {
            for (size_t i = 0; i < items.size(); ++i) {
                push_toml_value(L, items[i]);
                g_lua.rawseti(L, -2, static_cast<int>(i + 1));
            }
        }
        return;
    }

    char* endptr = nullptr;
    const double num = std::strtod(val.c_str(), &endptr);
    if (endptr && endptr != val.c_str() && *endptr == '\0') {
        push_lua_number(L, num);
        return;
    }

    g_lua.pushlstring(L, val.data(), val.size());
}

int bracket_delta_outside_quotes(const std::string& s) {
    int delta = 0;
    bool in_double = false;
    bool in_single = false;
    bool escaped = false;
    for (size_t i = 0; i < s.size(); ++i) {
        const char c = s[i];
        if (in_double) {
            if (escaped) escaped = false;
            else if (c == '\\') escaped = true;
            else if (c == '"') in_double = false;
        } else if (in_single) {
            if (c == '\'') in_single = false;
        } else {
            if (c == '"') in_double = true;
            else if (c == '\'') in_single = true;
            else if (c == '[' || c == '{') ++delta;
            else if (c == ']' || c == '}') --delta;
        }
    }
    return delta;
}

void parse_toml_string(lua_State* L, std::string content) {
    strip_utf8_bom(content);

    lua_newtable(L);  // root table at stack top
    const int root_idx = g_lua.gettop(L);
    std::vector<std::string> current_section;

    std::istringstream stream(content);
    std::string line;
    std::string pending;
    int pending_depth = 0;

    while (std::getline(stream, line)) {
        const std::string cleaned = trim_copy(strip_comment_outside_quotes(line));
        if (cleaned.empty() && pending.empty()) continue;

        if (!pending.empty()) {
            if (!cleaned.empty()) {
                pending += ' ';
                pending += cleaned;
                pending_depth += bracket_delta_outside_quotes(cleaned);
            }
            if (pending_depth > 0) {
                continue;
            }
        } else if (cleaned.front() != '[' && cleaned.find('=') != std::string::npos) {
            const int d = bracket_delta_outside_quotes(cleaned);
            if (d > 0) {
                pending = cleaned;
                pending_depth = d;
                continue;
            }
            pending = cleaned;
        } else {
            pending = cleaned;
        }

        const std::string stmt = std::move(pending);
        pending.clear();
        pending_depth = 0;
        if (stmt.empty()) continue;

        if (stmt.front() == '[' && stmt.back() == ']') {
            current_section = split_toml_path(stmt.substr(1, stmt.size() - 2));
            push_target_section_table(L, root_idx, current_section);
            lua_pop(L, 1);
            continue;
        }

        const auto eq = stmt.find('=');
        if (eq == std::string::npos) continue;
        std::vector<std::string> key_parts = split_toml_path(trim_copy(stmt.substr(0, eq)));
        const std::string val = trim_copy(stmt.substr(eq + 1));
        if (key_parts.empty() || val.empty()) continue;

        const std::string leaf_key = key_parts.back();
        key_parts.pop_back();
        std::vector<std::string> full_section = current_section;
        full_section.insert(full_section.end(), key_parts.begin(), key_parts.end());

        push_target_section_table(L, root_idx, full_section);
        push_toml_value(L, val);
        g_lua.setfield(L, -2, leaf_key.c_str());
        lua_pop(L, 1);
    }
}

int lua_toml_decode(lua_State* L) {
    size_t len = 0;
    const char* raw = g_lua.tolstring(L, 1, &len);
    if (!raw) {
        return lua_error_msg(L, "invalid TOML string");
    }
    parse_toml_string(L, std::string(raw, len));
    return 1;
}

int lua_toml_decode_from_file(lua_State* L) {
    const char* raw_path = lua_tostring(L, 1);
    if (!raw_path) {
        return lua_error_msg(L, "invalid TOML path");
    }
    const std::string path = normalize_slashes(raw_path);
    std::ifstream in(path, std::ios::binary);
    if (!in) {
        // Raising a Lua error matches sol2/lua-toml and lets Chalk's pcall fall back cleanly.
        const std::string msg = "failed to open TOML file: " + path;
        return lua_error_msg(L, msg.c_str());
    }
    std::stringstream ss;
    ss << in.rdbuf();
    parse_toml_string(L, ss.str());
    return 1;
}

std::string escape_toml_string(const char* s, size_t len) {
    std::string out = "\"";
    for (size_t i = 0; i < len; ++i) {
        switch (s[i]) {
            case '\\': out += "\\\\"; break;
            case '"': out += "\\\""; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default: out.push_back(s[i]); break;
        }
    }
    out.push_back('"');
    return out;
}

std::string format_toml_key(const std::string& key) {
    const bool bare = !key.empty() && std::all_of(key.begin(), key.end(), [](unsigned char c) {
        return std::isalnum(c) || c == '_' || c == '-';
    });
    return bare ? key : escape_toml_string(key.data(), key.size());
}

bool is_pure_toml_array(lua_State* L, int tbl_idx) {
    if (tbl_idx < 0) tbl_idx = g_lua.gettop(L) + tbl_idx + 1;
    const size_t seq_len = g_lua.rawlen(L, tbl_idx);
    if (seq_len == 0) return false;

    size_t count = 0;
    bool all_ok = true;
    g_lua.pushnil(L);
    while (g_lua.next(L, tbl_idx) != 0) {
        ++count;
        const int kt = g_lua.type(L, -2);
        const int vt = g_lua.type(L, -1);
        const lua_Integer ki = (kt == LUA_TNUMBER) ? lua_tointeger(L, -2) : 0;
        const lua_Number kn = (kt == LUA_TNUMBER) ? lua_tonumber(L, -2) : 0.0;
        const bool valid_key = (kt == LUA_TNUMBER && ki >= 1 && static_cast<size_t>(ki) <= seq_len && static_cast<double>(ki) == kn);
        const bool valid_val = (vt == LUA_TBOOLEAN || vt == LUA_TNUMBER || vt == LUA_TSTRING ||
                                (vt == LUA_TTABLE && is_pure_toml_array(L, -1)));
        if (!valid_key || !valid_val) {
            all_ok = false;
        }
        lua_pop(L, 1);
    }
    return all_ok && count == seq_len;
}

std::string encode_toml_value(lua_State* L, int val_idx) {
    if (val_idx < 0) val_idx = g_lua.gettop(L) + val_idx + 1;
    const int vt = g_lua.type(L, val_idx);
    if (vt == LUA_TBOOLEAN) {
        return g_lua.toboolean(L, val_idx) ? "true" : "false";
    }
    if (vt == LUA_TNUMBER) {
        std::ostringstream ss;
        ss << lua_tonumber(L, val_idx);
        return ss.str();
    }
    if (vt == LUA_TSTRING) {
        size_t len = 0;
        const char* vs = g_lua.tolstring(L, val_idx, &len);
        return escape_toml_string(vs ? vs : "", len);
    }
    if (vt == LUA_TTABLE) {
        const size_t seq_len = g_lua.rawlen(L, val_idx);
        std::string out = "[";
        for (size_t i = 1; i <= seq_len; ++i) {
            if (i > 1) out += ", ";
            g_lua.rawgeti(L, val_idx, static_cast<int>(i));
            out += encode_toml_value(L, -1);
            lua_pop(L, 1);
        }
        out.push_back(']');
        return out;
    }
    return "\"\"";
}

void write_toml_section(lua_State* L, int tbl_idx, const std::string& prefix, std::ostream& out) {
    if (tbl_idx < 0) {
        tbl_idx = g_lua.gettop(L) + tbl_idx + 1;
    }

    if (!prefix.empty()) {
        out << "\n[" << prefix << "]\n";
    }

    std::vector<std::string> child_tables;
    g_lua.pushnil(L);
    while (g_lua.next(L, tbl_idx) != 0) {
        std::string key;
        if (g_lua.type(L, -2) == LUA_TSTRING) {
            key = lua_tostring(L, -2);
        } else if (g_lua.type(L, -2) == LUA_TNUMBER) {
            key = std::to_string(lua_tointeger(L, -2));
        }
        if (!key.empty()) {
            const int vt = g_lua.type(L, -1);
            if (vt == LUA_TBOOLEAN || vt == LUA_TNUMBER || vt == LUA_TSTRING) {
                out << format_toml_key(key) << " = " << encode_toml_value(L, -1) << "\n";
            } else if (vt == LUA_TTABLE) {
                if (is_pure_toml_array(L, -1)) {
                    out << format_toml_key(key) << " = " << encode_toml_value(L, -1) << "\n";
                } else {
                    child_tables.push_back(key);
                }
            }
        }
        lua_pop(L, 1);
    }

    for (const auto& child : child_tables) {
        g_lua.getfield(L, tbl_idx, child.c_str());
        if (g_lua.type(L, -1) == LUA_TTABLE) {
            const std::string sub_prefix = prefix.empty() ? format_toml_key(child) : (prefix + "." + format_toml_key(child));
            write_toml_section(L, -1, sub_prefix, out);
        }
        lua_pop(L, 1);
    }
}

int lua_toml_encode(lua_State* L) {
    if (g_lua.type(L, 1) != LUA_TTABLE) {
        g_lua.pushstring(L, "");
        return 1;
    }
    std::ostringstream ss;
    write_toml_section(L, 1, "", ss);
    const std::string out = ss.str();
    g_lua.pushlstring(L, out.data(), out.size());
    return 1;
}

int lua_toml_encode_to_file(lua_State* L) {
    if (g_lua.type(L, 1) != LUA_TTABLE) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    std::string file_path;
    if (g_lua.type(L, 2) == LUA_TTABLE) {
        g_lua.getfield(L, 2, "file");
        if (const char* s = lua_tostring(L, -1)) {
            file_path = normalize_slashes(s);
        }
        lua_pop(L, 1);
    } else if (const char* s = lua_tostring(L, 2)) {
        file_path = normalize_slashes(s);
    }
    if (file_path.empty()) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    std::error_code ec;
    std::filesystem::create_directories(std::filesystem::path(file_path).parent_path(), ec);
    std::ofstream out(file_path, std::ios::trunc);
    if (!out) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    write_toml_section(L, 1, "", out);
    g_lua.pushboolean(L, 1);
    return 1;
}

void install_rom_config_subsystem(lua_State* L) {
    // Provides global `__next` metamethod support (used by Chalk/ENVY/DamageMeter)
    // and BepInEx-compatible `rom.config.config_file` needed by SGG_Modding-Chalk 2.x.
    static constexpr const char kConfigLua[] = R"lua(
if rawget(_G, "rawnext") == nil then
    local _rawnext = next
    rawset(_G, "rawnext", _rawnext)
    next = function(t, k)
        local mt = (debug and debug.getmetatable) and debug.getmetatable(t) or getmetatable(t)
        local fn = mt and rawget(mt, "__next")
        if fn then
            return fn(t, k)
        end
        return _rawnext(t, k)
    end
end

local config_file = {}
config_file.__index = config_file

local function format_value(v)
    local tv = type(v)
    if tv == "boolean" then
        return v and "true" or "false"
    elseif tv == "number" then
        return tostring(v)
    elseif tv == "table" then
        local parts = {}
        local n = #v
        for i = 1, n do
            parts[i] = format_value(v[i])
        end
        return "[" .. table.concat(parts, ", ") .. "]"
    else
        local s = tostring(v)
        s = s:gsub("\\", "\\\\"):gsub('"', '\\"'):gsub("\n", "\\n"):gsub("\r", "\\r"):gsub("\t", "\\t")
        return '"' .. s .. '"'
    end
end

local function format_key(k)
    local s = tostring(k)
    if s:match("^[%w_%-]+$") then
        return s
    end
    s = s:gsub("\\", "\\\\"):gsub('"', '\\"')
    return '"' .. s .. '"'
end

function config_file:new(path, save_on_init)
    if self ~= config_file then
        save_on_init = path
        path = self
    end
    local obj = setmetatable({
        config_file_path = path,
        entries = {},
        _loaded = {}
    }, config_file)
    local ok, data = pcall(rom.toml.decodeFromFile, path)
    if ok and type(data) == "table" then
        obj._loaded = data
    end
    if save_on_init and not ok then
        pcall(function() obj:save() end)
    end
    return obj
end

local function lookup_loaded(tbl, section, key)
    local cur = tbl
    for part in tostring(section):gmatch("[^%.]+") do
        if type(cur) ~= "table" then return nil end
        cur = cur[part]
    end
    if type(cur) == "table" then
        return cur[tostring(key)]
    end
    return nil
end

function config_file:bind(section, key, default_value, description)
    local sec_str = tostring(section)
    local key_str = tostring(key)
    for def, entry in pairs(self.entries) do
        if def.section == sec_str and def.key == key_str then
            return entry
        end
    end
    local init_val = lookup_loaded(self._loaded, sec_str, key_str)
    if init_val == nil then
        init_val = default_value
    end
    local owner = self
    local def = { section = sec_str, key = key_str, description = description or "" }
    local entry = {
        _val = init_val,
        default_value = default_value,
        get = function(e) return e._val end,
        set = function(e, v)
            if e._val ~= v then
                e._val = v
                owner:save()
            end
        end
    }
    self.entries[def] = entry
    return entry
end

function config_file:save()
    if not self.config_file_path or self.config_file_path == "" then
        return false
    end
    local parent = rom.path.get_parent(self.config_file_path)
    if parent and parent ~= "" then
        rom.path.create_directory(parent)
    end
    local sections = {}
    local section_names = {}
    for def, entry in pairs(self.entries) do
        if sections[def.section] == nil then
            sections[def.section] = {}
            table.insert(section_names, def.section)
        end
        table.insert(sections[def.section], { key = def.key, value = entry._val, desc = def.description })
    end
    table.sort(section_names)
    local f = io.open(self.config_file_path, "w")
    if not f then
        return false
    end
    for idx, sec in ipairs(section_names) do
        if idx > 1 then f:write("\n") end
        f:write("[" .. sec .. "]\n")
        local items = sections[sec]
        table.sort(items, function(a, b) return a.key < b.key end)
        for _, item in ipairs(items) do
            f:write(format_key(item.key) .. " = " .. format_value(item.value) .. "\n")
        end
    end
    f:close()
    return true
end

rom.config = { config_file = config_file }
)lua";

    const int rc = g_lua.loadbufferx(L, kConfigLua, sizeof(kConfigLua) - 1, "@rom_config.lua", "t");
    if (rc != LUA_OK) {
        const char* err = lua_tostring(L, -1);
        log_fmt("error loading rom.config helper: %s", err ? err : "<unknown>");
        lua_pop(L, 1);
        return;
    }
    if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
        const char* err = lua_tostring(L, -1);
        log_fmt("error executing rom.config helper: %s", err ? err : "<unknown>");
        lua_pop(L, 1);
    }
}

// ============================================================================
// GUI Registry & Dear ImGui Bindings (`rom.gui`, `rom.ImGui`, `rom.ImGuiCol`)
// ============================================================================

int register_gui_callback(lua_State* L, std::vector<int> StateCallbacks::*member) {
    if (g_lua.type(L, 1) != LUA_TFUNCTION) {
        return 0;
    }
    g_lua.pushvalue(L, 1);
    const int ref = g_lua.ref(L, LUA_REGISTRYINDEX);
    std::lock_guard<std::mutex> lock(g_state_mutex);
    (g_state_callbacks[L].*member).push_back(ref);
    return 0;
}

std::string resolve_callback_plugin_guid(lua_State* L, int fn_idx) {
    const int saved_top = g_lua.gettop(L);
    const int abs_fn = g_lua.absindex ? g_lua.absindex(L, fn_idx) : fn_idx;

    g_lua.getglobal(L, "debug");
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        g_lua.getfield(L, -1, "getinfo");
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            g_lua.pushvalue(L, abs_fn);
            g_lua.pushstring(L, "S");
            if (lua_pcall(L, 2, 1, 0) == LUA_OK && g_lua.type(L, -1) == LUA_TTABLE) {
                g_lua.getfield(L, -1, "source");
                if (const char* src = lua_tostring(L, -1)) {
                    const std::string guid = extract_plugin_guid_from_source(src);
                    if (!guid.empty()) {
                        g_lua.settop(L, saved_top);
                        return guid;
                    }
                }
            }
        }
    }
    g_lua.settop(L, saved_top);

    g_lua.getglobal(L, "_PLUGIN");
    if (g_lua.type(L, -1) == LUA_TTABLE) {
        g_lua.getfield(L, -1, "guid");
        if (const char* guid = lua_tostring(L, -1); guid && guid[0] != '\0') {
            std::string result(guid);
            g_lua.settop(L, saved_top);
            return result;
        }
    }
    g_lua.settop(L, saved_top);
    return "Other";
}

int lua_gui_add_imgui(lua_State* L) { return register_gui_callback(L, &StateCallbacks::imgui_refs); }
int lua_gui_add_to_menu_bar(lua_State* L) {
    if (g_lua.type(L, 1) != LUA_TFUNCTION) {
        return 0;
    }
    std::string owner = resolve_callback_plugin_guid(L, 1);
    g_lua.pushvalue(L, 1);
    const int ref = g_lua.ref(L, LUA_REGISTRYINDEX);
    std::lock_guard<std::mutex> lock(g_state_mutex);
    g_state_callbacks[L].menu_bar_callbacks.push_back(MenuBarCallback{ref, std::move(owner)});
    return 0;
}
int lua_gui_add_always_draw_imgui(lua_State* L) { return register_gui_callback(L, &StateCallbacks::always_draw_refs); }

int lua_gui_is_open(lua_State* L) {
    g_lua.pushboolean(L, hooks::is_overlay_open() ? 1 : 0);
    return 1;
}

int lua_gui_toggle(lua_State*) {
    hooks::toggle_overlay();
    return 0;
}

bool imgui_ready() {
    return ImGui::GetCurrentContext() != nullptr && g_in_imgui_frame;
}

struct RomKeyMapping {
    int rom_code;
    const char* name;
    ImGuiKey imgui_key;
};

constexpr std::array<RomKeyMapping, 72> kRomKeys = {{
    {0, "Escape", ImGuiKey_Escape},
    {1, "F1", ImGuiKey_F1},
    {2, "F2", ImGuiKey_F2},
    {3, "F3", ImGuiKey_F3},
    {4, "F4", ImGuiKey_F4},
    {5, "F5", ImGuiKey_F5},
    {6, "F6", ImGuiKey_F6},
    {7, "F7", ImGuiKey_F7},
    {8, "F8", ImGuiKey_F8},
    {9, "F9", ImGuiKey_F9},
    {10, "F10", ImGuiKey_F10},
    {11, "F11", ImGuiKey_F11},
    {12, "F12", ImGuiKey_F12},
    {32, "Space", ImGuiKey_Space},
    {48, "0", ImGuiKey_0}, {49, "1", ImGuiKey_1}, {50, "2", ImGuiKey_2},
    {51, "3", ImGuiKey_3}, {52, "4", ImGuiKey_4}, {53, "5", ImGuiKey_5},
    {54, "6", ImGuiKey_6}, {55, "7", ImGuiKey_7}, {56, "8", ImGuiKey_8},
    {57, "9", ImGuiKey_9},
    {65, "A", ImGuiKey_A}, {66, "B", ImGuiKey_B}, {67, "C", ImGuiKey_C},
    {68, "D", ImGuiKey_D}, {69, "E", ImGuiKey_E}, {70, "F", ImGuiKey_F},
    {71, "G", ImGuiKey_G}, {72, "H", ImGuiKey_H}, {73, "I", ImGuiKey_I},
    {74, "J", ImGuiKey_J}, {75, "K", ImGuiKey_K}, {76, "L", ImGuiKey_L},
    {77, "M", ImGuiKey_M}, {78, "N", ImGuiKey_N}, {79, "O", ImGuiKey_O},
    {80, "P", ImGuiKey_P}, {81, "Q", ImGuiKey_Q}, {82, "R", ImGuiKey_R},
    {83, "S", ImGuiKey_S}, {84, "T", ImGuiKey_T}, {85, "U", ImGuiKey_U},
    {86, "V", ImGuiKey_V}, {87, "W", ImGuiKey_W}, {88, "X", ImGuiKey_X},
    {89, "Y", ImGuiKey_Y}, {90, "Z", ImGuiKey_Z},
    {96, "NumPad0", ImGuiKey_Keypad0}, {97, "NumPad1", ImGuiKey_Keypad1},
    {98, "NumPad2", ImGuiKey_Keypad2}, {99, "NumPad3", ImGuiKey_Keypad3},
    {100, "NumPad4", ImGuiKey_Keypad4}, {101, "NumPad5", ImGuiKey_Keypad5},
    {102, "NumPad6", ImGuiKey_Keypad6}, {103, "NumPad7", ImGuiKey_Keypad7},
    {104, "NumPad8", ImGuiKey_Keypad8}, {105, "NumPad9", ImGuiKey_Keypad9},
    {186, ";", ImGuiKey_Semicolon},
    {187, "=", ImGuiKey_Equal},
    {188, ",", ImGuiKey_Comma},
    {189, "-", ImGuiKey_Minus},
    {190, ".", ImGuiKey_Period},
    {191, "/", ImGuiKey_Slash},
    {192, "`", ImGuiKey_GraveAccent},
    {219, "[", ImGuiKey_LeftBracket},
    {220, "\\", ImGuiKey_Backslash},
    {221, "]", ImGuiKey_RightBracket},
    {222, "'", ImGuiKey_Apostrophe},
    {-1, "", ImGuiKey_None},
}};

const char* rom_key_name(int rom_code) {
    for (const auto& entry : kRomKeys) {
        if (entry.rom_code >= 0 && entry.rom_code == rom_code) {
            return entry.name;
        }
    }
    return "None";
}

int lua_imgui_Begin(lua_State* L) {
    const char* name = lua_tostring(L, 1);
    const bool has_p_open = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TBOOLEAN);
    bool p_open = has_p_open ? (g_lua.toboolean(L, 2) != 0) : true;
    if (!imgui_ready() || !name) {
        g_lua.pushboolean(L, 0);
        if (has_p_open) {
            g_lua.pushboolean(L, p_open ? 1 : 0);
            return 2;
        }
        return 1;
    }
    const int flags_idx = has_p_open ? 3 : 2;
    const ImGuiWindowFlags flags = (g_lua.gettop(L) >= flags_idx && g_lua.type(L, flags_idx) == LUA_TNUMBER)
        ? static_cast<ImGuiWindowFlags>(lua_tointeger(L, flags_idx))
        : ImGuiWindowFlags_None;

    if (g_in_overlay_imgui_pass && g_begin_depth == 0) {
        const size_t slot = track_overlay_window(name);
        const ImVec2 disp = ImGui::GetIO().DisplaySize;
        const OverlayWindowRect rect = compute_overlay_window_rect(slot, disp.x, disp.y);

        if (g_arrange_windows_requested || !g_next_win_pos_set) {
            ImGui::SetNextWindowPos(
                ImVec2(rect.x, rect.y),
                g_arrange_windows_requested ? ImGuiCond_Always : ImGuiCond_FirstUseEver
            );
        }
        if (g_arrange_windows_requested ||
            (!g_next_win_size_set && (flags & ImGuiWindowFlags_AlwaysAutoResize) == 0)) {
            ImGui::SetNextWindowSize(
                ImVec2(rect.w, rect.h),
                g_arrange_windows_requested ? ImGuiCond_Always : ImGuiCond_FirstUseEver
            );
            if (!g_arrange_windows_requested) {
                ImGui::SetNextWindowSizeConstraints(
                    ImVec2(240.0f, 100.0f),
                    ImVec2(rect.viewport_max_w, rect.viewport_max_h)
                );
            }
        }
        if (g_arrange_windows_requested) {
            ImGui::SetNextWindowCollapsed(false, ImGuiCond_Always);
        }
        if (!g_focus_window_requested.empty() && g_focus_window_requested == name) {
            ImGui::SetNextWindowCollapsed(false, ImGuiCond_Always);
            ImGui::SetNextWindowFocus();
            g_focus_window_requested.clear();
        }
    }

    const bool shown = ImGui::Begin(name, has_p_open ? &p_open : nullptr, flags);
    g_next_win_pos_set = false;
    g_next_win_size_set = false;
    ++g_begin_depth;
    g_lua.pushboolean(L, shown ? 1 : 0);
    if (has_p_open) {
        g_lua.pushboolean(L, p_open ? 1 : 0);
        return 2;
    }
    return 1;
}

int lua_imgui_End(lua_State*) {
    if (imgui_ready() && g_begin_depth > 0) {
        ImGui::End();
        --g_begin_depth;
    }
    return 0;
}

int lua_imgui_BeginChild(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    if (!imgui_ready() || !str_id) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const float w = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    const float h = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    ImGuiChildFlags child_flags = ImGuiChildFlags_None;
    if (g_lua.gettop(L) >= 4) {
        if (g_lua.type(L, 4) == LUA_TBOOLEAN) {
            child_flags = g_lua.toboolean(L, 4) ? ImGuiChildFlags_Borders : ImGuiChildFlags_None;
        } else if (g_lua.type(L, 4) == LUA_TNUMBER) {
            child_flags = static_cast<ImGuiChildFlags>(lua_tointeger(L, 4));
        }
    }
    const ImGuiWindowFlags win_flags = (g_lua.gettop(L) >= 5 && g_lua.type(L, 5) == LUA_TNUMBER)
        ? static_cast<ImGuiWindowFlags>(lua_tointeger(L, 5))
        : ImGuiWindowFlags_None;
    const bool shown = ImGui::BeginChild(str_id, ImVec2(w, h), child_flags, win_flags);
    ++g_child_depth;
    g_lua.pushboolean(L, shown ? 1 : 0);
    return 1;
}

int lua_imgui_EndChild(lua_State*) {
    if (imgui_ready() && g_child_depth > 0) {
        ImGui::EndChild();
        --g_child_depth;
    }
    return 0;
}

int lua_imgui_BeginGroup(lua_State*) {
    if (imgui_ready()) {
        ImGui::BeginGroup();
        ++g_group_depth;
    }
    return 0;
}

int lua_imgui_EndGroup(lua_State*) {
    if (imgui_ready() && g_group_depth > 0) {
        ImGui::EndGroup();
        --g_group_depth;
    }
    return 0;
}

int lua_imgui_BeginMenuBar(lua_State* L) {
    if (!imgui_ready()) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool open = ImGui::BeginMenuBar();
    if (open) ++g_menu_bar_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndMenuBar(lua_State*) {
    if (imgui_ready() && g_menu_bar_depth > 0) {
        ImGui::EndMenuBar();
        --g_menu_bar_depth;
    }
    return 0;
}

int lua_imgui_BeginMenu(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool enabled = g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TBOOLEAN ? (g_lua.toboolean(L, 2) != 0) : true;
    const bool open = ImGui::BeginMenu(label, enabled);
    if (open) ++g_menu_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndMenu(lua_State*) {
    if (imgui_ready() && g_menu_depth > 0) {
        ImGui::EndMenu();
        --g_menu_depth;
    }
    return 0;
}

int lua_imgui_MenuItem(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    const char* shortcut = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TSTRING) ? lua_tostring(L, 2) : nullptr;
    const bool has_selected = (g_lua.gettop(L) >= 3 && g_lua.type(L, 3) == LUA_TBOOLEAN);
    bool selected = has_selected ? (g_lua.toboolean(L, 3) != 0) : false;
    const bool enabled = (g_lua.gettop(L) >= 4 && g_lua.type(L, 4) == LUA_TBOOLEAN) ? (g_lua.toboolean(L, 4) != 0) : true;
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        g_lua.pushboolean(L, selected ? 1 : 0);
        return 2;
    }
    const bool clicked = ImGui::MenuItem(label, shortcut, has_selected ? &selected : nullptr, enabled);
    g_lua.pushboolean(L, clicked ? 1 : 0);
    g_lua.pushboolean(L, selected ? 1 : 0);
    return 2;
}

int lua_imgui_BeginTabBar(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    if (!imgui_ready() || !str_id) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiTabBarFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiTabBarFlags>(lua_tointeger(L, 2)) : 0;
    const bool open = ImGui::BeginTabBar(str_id, flags);
    if (open) ++g_tab_bar_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndTabBar(lua_State*) {
    if (imgui_ready() && g_tab_bar_depth > 0) {
        ImGui::EndTabBar();
        --g_tab_bar_depth;
    }
    return 0;
}

int lua_imgui_BeginTabItem(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    const bool has_open = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TBOOLEAN);
    bool open_val = has_open ? (g_lua.toboolean(L, 2) != 0) : true;
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        if (has_open) {
            g_lua.pushboolean(L, open_val ? 1 : 0);
            return 2;
        }
        return 1;
    }
    const int flags_idx = has_open ? 3 : 2;
    const ImGuiTabItemFlags flags = (g_lua.gettop(L) >= flags_idx && g_lua.type(L, flags_idx) == LUA_TNUMBER)
        ? static_cast<ImGuiTabItemFlags>(lua_tointeger(L, flags_idx))
        : 0;
    const bool selected = ImGui::BeginTabItem(label, has_open ? &open_val : nullptr, flags);
    if (selected) ++g_tab_item_depth;
    g_lua.pushboolean(L, selected ? 1 : 0);
    if (has_open) {
        g_lua.pushboolean(L, open_val ? 1 : 0);
        return 2;
    }
    return 1;
}

int lua_imgui_EndTabItem(lua_State*) {
    if (imgui_ready() && g_tab_item_depth > 0) {
        ImGui::EndTabItem();
        --g_tab_item_depth;
    }
    return 0;
}

int lua_imgui_BeginTable(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    const int columns = g_lua.gettop(L) >= 2 ? static_cast<int>(lua_tointeger(L, 2)) : 0;
    if (!imgui_ready() || !str_id || columns <= 0) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiTableFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiTableFlags>(lua_tointeger(L, 3)) : 0;
    const float ow = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 0.0f;
    const float oh = g_lua.gettop(L) >= 5 ? static_cast<float>(lua_tonumber(L, 5)) : 0.0f;
    const float iw = g_lua.gettop(L) >= 6 ? static_cast<float>(lua_tonumber(L, 6)) : 0.0f;
    const bool open = ImGui::BeginTable(str_id, columns, flags, ImVec2(ow, oh), iw);
    if (open) ++g_table_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndTable(lua_State*) {
    if (imgui_ready() && g_table_depth > 0) {
        ImGui::EndTable();
        --g_table_depth;
    }
    return 0;
}

int lua_imgui_TableSetupColumn(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (imgui_ready() && g_table_depth > 0 && label) {
        const ImGuiTableColumnFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiTableColumnFlags>(lua_tointeger(L, 2)) : 0;
        const float init_w = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
        const ImGuiID user_id = g_lua.gettop(L) >= 4 ? static_cast<ImGuiID>(lua_tointeger(L, 4)) : 0;
        ImGui::TableSetupColumn(label, flags, init_w, user_id);
    }
    return 0;
}

int lua_imgui_TableHeadersRow(lua_State*) {
    if (imgui_ready() && g_table_depth > 0) ImGui::TableHeadersRow();
    return 0;
}

int lua_imgui_TableNextRow(lua_State* L) {
    if (imgui_ready() && g_table_depth > 0) {
        const ImGuiTableRowFlags flags = g_lua.gettop(L) >= 1 ? static_cast<ImGuiTableRowFlags>(lua_tointeger(L, 1)) : 0;
        const float min_h = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
        ImGui::TableNextRow(flags, min_h);
    }
    return 0;
}

int lua_imgui_TableNextColumn(lua_State* L) {
    g_lua.pushboolean(L, (imgui_ready() && g_table_depth > 0 && ImGui::TableNextColumn()) ? 1 : 0);
    return 1;
}

int lua_imgui_TableSetColumnIndex(lua_State* L) {
    const int idx = g_lua.gettop(L) >= 1 ? static_cast<int>(lua_tointeger(L, 1)) : 0;
    g_lua.pushboolean(L, (imgui_ready() && g_table_depth > 0 && ImGui::TableSetColumnIndex(idx)) ? 1 : 0);
    return 1;
}

int lua_imgui_BeginTooltip(lua_State* L) {
    if (!imgui_ready()) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool open = ImGui::BeginTooltip();
    if (open) ++g_tooltip_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndTooltip(lua_State*) {
    if (imgui_ready() && g_tooltip_depth > 0) {
        ImGui::EndTooltip();
        --g_tooltip_depth;
    }
    return 0;
}

int lua_imgui_SetTooltip(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (imgui_ready() && s) ImGui::SetTooltip("%s", s);
    return 0;
}

int lua_imgui_OpenPopup(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    if (imgui_ready() && str_id) {
        const ImGuiPopupFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiPopupFlags>(lua_tointeger(L, 2)) : 0;
        ImGui::OpenPopup(str_id, flags);
    }
    return 0;
}

int lua_imgui_BeginPopup(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    if (!imgui_ready() || !str_id) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiWindowFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiWindowFlags>(lua_tointeger(L, 2)) : 0;
    const bool open = ImGui::BeginPopup(str_id, flags);
    if (open) ++g_popup_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_BeginPopupModal(lua_State* L) {
    const char* name = lua_tostring(L, 1);
    const bool has_p_open = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TBOOLEAN);
    bool p_open = has_p_open ? (g_lua.toboolean(L, 2) != 0) : true;
    if (!imgui_ready() || !name) {
        g_lua.pushboolean(L, 0);
        if (has_p_open) {
            g_lua.pushboolean(L, p_open ? 1 : 0);
            return 2;
        }
        return 1;
    }
    const int flags_idx = has_p_open ? 3 : 2;
    const ImGuiWindowFlags flags = (g_lua.gettop(L) >= flags_idx && g_lua.type(L, flags_idx) == LUA_TNUMBER)
        ? static_cast<ImGuiWindowFlags>(lua_tointeger(L, flags_idx))
        : 0;
    const bool open = ImGui::BeginPopupModal(name, has_p_open ? &p_open : nullptr, flags);
    if (open) ++g_popup_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    if (has_p_open) {
        g_lua.pushboolean(L, p_open ? 1 : 0);
        return 2;
    }
    return 1;
}

int lua_imgui_CloseCurrentPopup(lua_State*) {
    if (imgui_ready()) ImGui::CloseCurrentPopup();
    return 0;
}

int lua_imgui_EndPopup(lua_State*) {
    if (imgui_ready() && g_popup_depth > 0) {
        ImGui::EndPopup();
        --g_popup_depth;
    }
    return 0;
}

int lua_imgui_TreeNode(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool open = ImGui::TreeNode(label, "%s", label);
    if (open) ++g_tree_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_TreeNodeEx(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiTreeNodeFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiTreeNodeFlags>(lua_tointeger(L, 2)) : 0;
    const bool open = ImGui::TreeNodeEx(label, flags);
    if (open && (flags & ImGuiTreeNodeFlags_NoTreePushOnOpen) == 0) {
        ++g_tree_depth;
    }
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_TreePop(lua_State*) {
    if (imgui_ready() && g_tree_depth > 0) {
        ImGui::TreePop();
        --g_tree_depth;
    }
    return 0;
}

int lua_imgui_CollapsingHeader(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiTreeNodeFlags flags = g_lua.gettop(L) >= 2 ? static_cast<ImGuiTreeNodeFlags>(lua_tointeger(L, 2)) : 0;
    g_lua.pushboolean(L, ImGui::CollapsingHeader(label, flags) ? 1 : 0);
    return 1;
}

int lua_imgui_Checkbox(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    bool val = g_lua.gettop(L) >= 2 ? (g_lua.toboolean(L, 2) != 0) : false;
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, val ? 1 : 0);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const bool changed = ImGui::Checkbox(label, &val);
    g_lua.pushboolean(L, val ? 1 : 0);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_Button(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const float w = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    const float h = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    g_lua.pushboolean(L, ImGui::Button(label, ImVec2(w, h)) ? 1 : 0);
    return 1;
}

int lua_imgui_RadioButton(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool active = g_lua.gettop(L) >= 2 ? (g_lua.toboolean(L, 2) != 0) : false;
    g_lua.pushboolean(L, ImGui::RadioButton(label, active) ? 1 : 0);
    return 1;
}

int lua_imgui_SmallButton(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    g_lua.pushboolean(L, (imgui_ready() && label && ImGui::SmallButton(label)) ? 1 : 0);
    return 1;
}

int lua_imgui_InvisibleButton(lua_State* L) {
    const char* str_id = lua_tostring(L, 1);
    const float w = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    const float h = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    const ImGuiButtonFlags flags = g_lua.gettop(L) >= 4 ? static_cast<ImGuiButtonFlags>(lua_tointeger(L, 4)) : 0;
    g_lua.pushboolean(L, (imgui_ready() && str_id && ImGui::InvisibleButton(str_id, ImVec2(w, h), flags)) ? 1 : 0);
    return 1;
}

int lua_imgui_Text(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (imgui_ready() && s) ImGui::TextUnformatted(s);
    return 0;
}

int lua_imgui_TextColored(lua_State* L) {
    if (!imgui_ready() || g_lua.gettop(L) < 5) return 0;
    const float r = static_cast<float>(lua_tonumber(L, 1));
    const float g = static_cast<float>(lua_tonumber(L, 2));
    const float b = static_cast<float>(lua_tonumber(L, 3));
    const float a = static_cast<float>(lua_tonumber(L, 4));
    const char* s = lua_tostring(L, 5);
    if (s) ImGui::TextColored(ImVec4(r, g, b, a), "%s", s);
    return 0;
}

int lua_imgui_TextDisabled(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (imgui_ready() && s) ImGui::TextDisabled("%s", s);
    return 0;
}

int lua_imgui_BulletText(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (imgui_ready() && s) ImGui::BulletText("%s", s);
    return 0;
}

int lua_imgui_TextWrapped(lua_State* L) {
    const char* s = lua_tostring(L, 1);
    if (imgui_ready() && s) ImGui::TextWrapped("%s", s);
    return 0;
}

int lua_imgui_ProgressBar(lua_State* L) {
    if (!imgui_ready()) return 0;
    const float fraction = g_lua.gettop(L) >= 1 ? static_cast<float>(lua_tonumber(L, 1)) : 0.0f;
    const float sw = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : -FLT_MIN;
    const float sh = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    const char* overlay = (g_lua.gettop(L) >= 4 && g_lua.type(L, 4) == LUA_TSTRING) ? lua_tostring(L, 4) : nullptr;
    ImGui::ProgressBar(fraction, ImVec2(sw, sh), overlay);
    return 0;
}

int lua_imgui_InputText(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    const char* init = g_lua.gettop(L) >= 2 ? lua_tostring(L, 2) : "";
    const std::string initial = init ? init : "";
    if (!imgui_ready() || !label) {
        g_lua.pushlstring(L, initial.data(), initial.size());
        g_lua.pushboolean(L, 0);
        return 2;
    }
    size_t cap = 256;
    if (g_lua.gettop(L) >= 3 && g_lua.type(L, 3) == LUA_TNUMBER) {
        const lua_Integer req = lua_tointeger(L, 3);
        if (req > 0 && req <= 8192) {
            cap = static_cast<size_t>(req);
        }
    }
    cap = std::max(cap, initial.size() + 64);
    std::vector<char> buf(cap, '\0');
    std::memcpy(buf.data(), initial.data(), std::min(initial.size(), cap - 1));
    const bool changed = ImGui::InputText(label, buf.data(), buf.size());
    g_lua.pushstring(L, buf.data());
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_InputTextMultiline(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    const char* init = g_lua.gettop(L) >= 2 ? lua_tostring(L, 2) : "";
    const std::string initial = init ? init : "";
    if (!imgui_ready() || !label) {
        g_lua.pushlstring(L, initial.data(), initial.size());
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const size_t cap = std::max<size_t>(2048, initial.size() + 256);
    std::vector<char> buf(cap, '\0');
    std::memcpy(buf.data(), initial.data(), std::min(initial.size(), cap - 1));
    const float w = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    const float h = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 0.0f;
    const ImGuiInputTextFlags flags = g_lua.gettop(L) >= 5 ? static_cast<ImGuiInputTextFlags>(lua_tointeger(L, 5)) : 0;
    const bool changed = ImGui::InputTextMultiline(label, buf.data(), buf.size(), ImVec2(w, h), flags);
    g_lua.pushstring(L, buf.data());
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_InputFloat(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float val = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    if (!imgui_ready() || !label) {
        push_lua_number(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const float step = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    const float step_fast = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 0.0f;
    const char* fmt = (g_lua.gettop(L) >= 5 && g_lua.type(L, 5) == LUA_TSTRING) ? lua_tostring(L, 5) : "%.3f";
    const ImGuiInputTextFlags flags = g_lua.gettop(L) >= 6 ? static_cast<ImGuiInputTextFlags>(lua_tointeger(L, 6)) : 0;
    const bool changed = ImGui::InputFloat(label, &val, step, step_fast, fmt, flags);
    push_lua_number(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_DragInt(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    int val = g_lua.gettop(L) >= 2 ? static_cast<int>(lua_tointeger(L, 2)) : 0;
    if (!imgui_ready() || !label) {
        g_lua.pushinteger(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const float speed = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 1.0f;
    const int v_min = g_lua.gettop(L) >= 4 ? static_cast<int>(lua_tointeger(L, 4)) : 0;
    const int v_max = g_lua.gettop(L) >= 5 ? static_cast<int>(lua_tointeger(L, 5)) : 0;
    const char* fmt = (g_lua.gettop(L) >= 6 && g_lua.type(L, 6) == LUA_TSTRING) ? lua_tostring(L, 6) : "%d";
    const ImGuiSliderFlags flags = g_lua.gettop(L) >= 7 ? static_cast<ImGuiSliderFlags>(lua_tointeger(L, 7)) : 0;
    const bool changed = ImGui::DragInt(label, &val, speed, v_min, v_max, fmt, flags);
    g_lua.pushinteger(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_DragFloat(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float val = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    if (!imgui_ready() || !label) {
        push_lua_number(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const float speed = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 1.0f;
    const float v_min = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 0.0f;
    const float v_max = g_lua.gettop(L) >= 5 ? static_cast<float>(lua_tonumber(L, 5)) : 0.0f;
    const char* fmt = (g_lua.gettop(L) >= 6 && g_lua.type(L, 6) == LUA_TSTRING) ? lua_tostring(L, 6) : "%.3f";
    const ImGuiSliderFlags flags = g_lua.gettop(L) >= 7 ? static_cast<ImGuiSliderFlags>(lua_tointeger(L, 7)) : 0;
    const bool changed = ImGui::DragFloat(label, &val, speed, v_min, v_max, fmt, flags);
    push_lua_number(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_InputInt(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    int val = g_lua.gettop(L) >= 2 ? static_cast<int>(lua_tointeger(L, 2)) : 0;
    if (!imgui_ready() || !label) {
        g_lua.pushinteger(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const int step = g_lua.gettop(L) >= 3 ? static_cast<int>(lua_tointeger(L, 3)) : 1;
    const int step_fast = g_lua.gettop(L) >= 4 ? static_cast<int>(lua_tointeger(L, 4)) : 100;
    const bool changed = ImGui::InputInt(label, &val, step, step_fast);
    g_lua.pushinteger(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_SliderInt(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    int val = g_lua.gettop(L) >= 2 ? static_cast<int>(lua_tointeger(L, 2)) : 0;
    const int v_min = g_lua.gettop(L) >= 3 ? static_cast<int>(lua_tointeger(L, 3)) : 0;
    const int v_max = g_lua.gettop(L) >= 4 ? static_cast<int>(lua_tointeger(L, 4)) : 100;
    if (!imgui_ready() || !label) {
        g_lua.pushinteger(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const char* fmt = (g_lua.gettop(L) >= 5 && g_lua.type(L, 5) == LUA_TSTRING) ? lua_tostring(L, 5) : "%d";
    const bool changed = ImGui::SliderInt(label, &val, v_min, v_max, fmt);
    g_lua.pushinteger(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_SliderFloat(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float val = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
    const float v_min = g_lua.gettop(L) >= 3 ? static_cast<float>(lua_tonumber(L, 3)) : 0.0f;
    const float v_max = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 1.0f;
    if (!imgui_ready() || !label) {
        push_lua_number(L, val);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    const char* fmt = (g_lua.gettop(L) >= 5 && g_lua.type(L, 5) == LUA_TSTRING) ? lua_tostring(L, 5) : "%.3f";
    const bool changed = ImGui::SliderFloat(label, &val, v_min, v_max, fmt);
    push_lua_number(L, val);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_ColorEdit4(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float col[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    if (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TTABLE) {
        for (int i = 0; i < 4; ++i) {
            g_lua.rawgeti(L, 2, i + 1);
            if (g_lua.type(L, -1) == LUA_TNUMBER) {
                col[i] = static_cast<float>(lua_tonumber(L, -1));
            }
            lua_pop(L, 1);
        }
    }
    bool changed = false;
    if (imgui_ready() && label) {
        const ImGuiColorEditFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiColorEditFlags>(lua_tointeger(L, 3)) : 0;
        changed = ImGui::ColorEdit4(label, col, flags);
    }
    lua_newtable(L);
    for (int i = 0; i < 4; ++i) {
        push_lua_number(L, col[i]);
        g_lua.rawseti(L, -2, i + 1);
    }
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_ColorEdit3(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float col[3] = {1.0f, 1.0f, 1.0f};
    if (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TTABLE) {
        for (int i = 0; i < 3; ++i) {
            g_lua.rawgeti(L, 2, i + 1);
            if (g_lua.type(L, -1) == LUA_TNUMBER) {
                col[i] = static_cast<float>(lua_tonumber(L, -1));
            }
            lua_pop(L, 1);
        }
    }
    bool changed = false;
    if (imgui_ready() && label) {
        const ImGuiColorEditFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiColorEditFlags>(lua_tointeger(L, 3)) : 0;
        changed = ImGui::ColorEdit3(label, col, flags);
    }
    lua_newtable(L);
    for (int i = 0; i < 3; ++i) {
        push_lua_number(L, col[i]);
        g_lua.rawseti(L, -2, i + 1);
    }
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_ColorPicker4(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    float col[4] = {1.0f, 1.0f, 1.0f, 1.0f};
    if (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TTABLE) {
        for (int i = 0; i < 4; ++i) {
            g_lua.rawgeti(L, 2, i + 1);
            if (g_lua.type(L, -1) == LUA_TNUMBER) {
                col[i] = static_cast<float>(lua_tonumber(L, -1));
            }
            lua_pop(L, 1);
        }
    }
    bool changed = false;
    if (imgui_ready() && label) {
        const ImGuiColorEditFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiColorEditFlags>(lua_tointeger(L, 3)) : 0;
        changed = ImGui::ColorPicker4(label, col, flags);
    }
    lua_newtable(L);
    for (int i = 0; i < 4; ++i) {
        push_lua_number(L, col[i]);
        g_lua.rawseti(L, -2, i + 1);
    }
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_Combo(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    int current_item = g_lua.gettop(L) >= 2 ? static_cast<int>(lua_tointeger(L, 2)) : 0;
    if (!imgui_ready() || !label || g_lua.gettop(L) < 3) {
        g_lua.pushinteger(L, current_item);
        g_lua.pushboolean(L, 0);
        return 2;
    }
    bool changed = false;
    if (g_lua.type(L, 3) == LUA_TTABLE) {
        const size_t n = g_lua.rawlen(L, 3);
        std::vector<std::string> storage;
        std::vector<const char*> ptrs;
        storage.reserve(n);
        ptrs.reserve(n);
        for (size_t i = 1; i <= n; ++i) {
            g_lua.rawgeti(L, 3, static_cast<int>(i));
            const char* s = lua_tostring(L, -1);
            storage.emplace_back(s ? s : "");
            lua_pop(L, 1);
        }
        for (const auto& s : storage) {
            ptrs.push_back(s.c_str());
        }
        const int max_h = g_lua.gettop(L) >= 4 ? static_cast<int>(lua_tointeger(L, 4)) : -1;
        changed = ImGui::Combo(label, &current_item, ptrs.data(), static_cast<int>(ptrs.size()), max_h);
    } else if (g_lua.type(L, 3) == LUA_TSTRING) {
        size_t len = 0;
        const char* raw = g_lua.tolstring(L, 3, &len);
        std::string items_nul(raw ? raw : "", len);
        items_nul.push_back('\0');
        items_nul.push_back('\0');
        const int max_h = g_lua.gettop(L) >= 4 ? static_cast<int>(lua_tointeger(L, 4)) : -1;
        changed = ImGui::Combo(label, &current_item, items_nul.c_str(), max_h);
    }
    g_lua.pushinteger(L, current_item);
    g_lua.pushboolean(L, changed ? 1 : 0);
    return 2;
}

int lua_imgui_BeginCombo(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    const char* preview = g_lua.gettop(L) >= 2 ? lua_tostring(L, 2) : "";
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const ImGuiComboFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiComboFlags>(lua_tointeger(L, 3)) : 0;
    const bool open = ImGui::BeginCombo(label, preview ? preview : "", flags);
    if (open) ++g_combo_depth;
    g_lua.pushboolean(L, open ? 1 : 0);
    return 1;
}

int lua_imgui_EndCombo(lua_State*) {
    if (imgui_ready() && g_combo_depth > 0) {
        ImGui::EndCombo();
        --g_combo_depth;
    }
    return 0;
}

int lua_imgui_Selectable(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        return 1;
    }
    const bool selected = g_lua.gettop(L) >= 2 ? (g_lua.toboolean(L, 2) != 0) : false;
    const ImGuiSelectableFlags flags = g_lua.gettop(L) >= 3 ? static_cast<ImGuiSelectableFlags>(lua_tointeger(L, 3)) : 0;
    g_lua.pushboolean(L, ImGui::Selectable(label, selected, flags) ? 1 : 0);
    return 1;
}

int lua_imgui_SetItemDefaultFocus(lua_State*) {
    if (imgui_ready()) ImGui::SetItemDefaultFocus();
    return 0;
}

int lua_imgui_SameLine(lua_State* L) {
    if (!imgui_ready()) return 0;
    const float offset = g_lua.gettop(L) >= 1 ? static_cast<float>(lua_tonumber(L, 1)) : 0.0f;
    const float spacing = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : -1.0f;
    ImGui::SameLine(offset, spacing);
    return 0;
}

int lua_imgui_Separator(lua_State*) {
    if (imgui_ready()) ImGui::Separator();
    return 0;
}

int lua_imgui_Spacing(lua_State*) {
    if (imgui_ready()) ImGui::Spacing();
    return 0;
}

int lua_imgui_Indent(lua_State* L) {
    if (imgui_ready()) {
        const float w = g_lua.gettop(L) >= 1 ? static_cast<float>(lua_tonumber(L, 1)) : 0.0f;
        ImGui::Indent(w);
    }
    return 0;
}

int lua_imgui_Unindent(lua_State* L) {
    if (imgui_ready()) {
        const float w = g_lua.gettop(L) >= 1 ? static_cast<float>(lua_tonumber(L, 1)) : 0.0f;
        ImGui::Unindent(w);
    }
    return 0;
}

int lua_imgui_PushItemWidth(lua_State* L) {
    if (imgui_ready() && g_lua.gettop(L) >= 1) {
        ImGui::PushItemWidth(static_cast<float>(lua_tonumber(L, 1)));
        ++g_item_width_depth;
    }
    return 0;
}

int lua_imgui_PopItemWidth(lua_State*) {
    if (imgui_ready() && g_item_width_depth > 0) {
        ImGui::PopItemWidth();
        --g_item_width_depth;
    }
    return 0;
}

int lua_imgui_PushStyleColor(lua_State* L) {
    if (!imgui_ready() || g_lua.gettop(L) < 5) return 0;
    const int idx = static_cast<int>(lua_tointeger(L, 1));
    if (idx < 0 || idx >= ImGuiCol_COUNT) return 0;
    const float r = static_cast<float>(lua_tonumber(L, 2));
    const float g = static_cast<float>(lua_tonumber(L, 3));
    const float b = static_cast<float>(lua_tonumber(L, 4));
    const float a = static_cast<float>(lua_tonumber(L, 5));
    ImGui::PushStyleColor(idx, ImVec4(r, g, b, a));
    ++g_style_color_depth;
    return 0;
}

int lua_imgui_PopStyleColor(lua_State* L) {
    if (!imgui_ready()) return 0;
    int count = g_lua.gettop(L) >= 1 ? static_cast<int>(lua_tointeger(L, 1)) : 1;
    // Clamp to currently pushed count so unconditional PopStyleColor(n) calls (e.g. DamageMeter) never assert.
    count = std::clamp(count, 0, g_style_color_depth);
    if (count > 0) {
        ImGui::PopStyleColor(count);
        g_style_color_depth -= count;
    }
    return 0;
}

bool is_vec2_style_var(int idx) {
    switch (idx) {
        case ImGuiStyleVar_WindowPadding:
        case ImGuiStyleVar_WindowMinSize:
        case ImGuiStyleVar_WindowTitleAlign:
        case ImGuiStyleVar_FramePadding:
        case ImGuiStyleVar_ItemSpacing:
        case ImGuiStyleVar_ItemInnerSpacing:
        case ImGuiStyleVar_CellPadding:
        case ImGuiStyleVar_TableAngledHeadersTextAlign:
        case ImGuiStyleVar_ButtonTextAlign:
        case ImGuiStyleVar_SelectableTextAlign:
        case ImGuiStyleVar_SeparatorTextAlign:
        case ImGuiStyleVar_SeparatorTextPadding:
            return true;
        default:
            return false;
    }
}

int lua_imgui_PushStyleVar(lua_State* L) {
    if (!imgui_ready() || g_lua.gettop(L) < 2) return 0;
    const int idx = static_cast<int>(lua_tointeger(L, 1));
    if (idx < 0 || idx >= ImGuiStyleVar_COUNT) return 0;
    if (is_vec2_style_var(idx)) {
        if (g_lua.gettop(L) < 3) return 0;
        const float x = static_cast<float>(lua_tonumber(L, 2));
        const float y = static_cast<float>(lua_tonumber(L, 3));
        ImGui::PushStyleVar(idx, ImVec2(x, y));
        ++g_style_var_depth;
    } else {
        const float v = static_cast<float>(lua_tonumber(L, 2));
        ImGui::PushStyleVar(idx, v);
        ++g_style_var_depth;
    }
    return 0;
}

int lua_imgui_PopStyleVar(lua_State* L) {
    if (!imgui_ready()) return 0;
    int count = g_lua.gettop(L) >= 1 ? static_cast<int>(lua_tointeger(L, 1)) : 1;
    count = std::clamp(count, 0, g_style_var_depth);
    if (count > 0) {
        ImGui::PopStyleVar(count);
        g_style_var_depth -= count;
    }
    return 0;
}

int lua_imgui_PushID(lua_State* L) {
    if (!imgui_ready() || g_lua.gettop(L) < 1) return 0;
    if (g_lua.type(L, 1) == LUA_TNUMBER) {
        ImGui::PushID(static_cast<int>(lua_tointeger(L, 1)));
        ++g_id_depth;
    } else if (const char* s = lua_tostring(L, 1)) {
        ImGui::PushID(s);
        ++g_id_depth;
    }
    return 0;
}

int lua_imgui_PopID(lua_State*) {
    if (imgui_ready() && g_id_depth > 0) {
        ImGui::PopID();
        --g_id_depth;
    }
    return 0;
}

int lua_imgui_Dummy(lua_State* L) {
    if (imgui_ready()) {
        const float w = g_lua.gettop(L) >= 1 ? static_cast<float>(lua_tonumber(L, 1)) : 0.0f;
        const float h = g_lua.gettop(L) >= 2 ? static_cast<float>(lua_tonumber(L, 2)) : 0.0f;
        ImGui::Dummy(ImVec2(w, h));
    }
    return 0;
}

int lua_imgui_NewLine(lua_State*) {
    if (imgui_ready()) ImGui::NewLine();
    return 0;
}

int lua_imgui_Columns(lua_State* L) {
    if (imgui_ready()) {
        const int count = std::max(1, g_lua.gettop(L) >= 1 ? static_cast<int>(lua_tointeger(L, 1)) : 1);
        const char* id = (g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TSTRING) ? lua_tostring(L, 2) : nullptr;
        const bool border = g_lua.gettop(L) >= 3 ? (g_lua.toboolean(L, 3) != 0) : true;
        ImGui::Columns(count, id, border);
    }
    return 0;
}

int lua_imgui_NextColumn(lua_State*) {
    if (imgui_ready()) ImGui::NextColumn();
    return 0;
}

int lua_imgui_SetNextItemWidth(lua_State* L) {
    if (imgui_ready() && g_lua.gettop(L) >= 1) {
        ImGui::SetNextItemWidth(static_cast<float>(lua_tonumber(L, 1)));
    }
    return 0;
}

int lua_imgui_SetNextWindowSize(lua_State* L) {
    if (imgui_ready() && g_lua.gettop(L) >= 2) {
        const float w = static_cast<float>(lua_tonumber(L, 1));
        const float h = static_cast<float>(lua_tonumber(L, 2));
        const ImGuiCond cond = g_lua.gettop(L) >= 3 ? static_cast<ImGuiCond>(lua_tointeger(L, 3)) : 0;
        ImGui::SetNextWindowSize(ImVec2(w, h), cond);
        g_next_win_size_set = true;
    }
    return 0;
}

int lua_imgui_SetNextWindowPos(lua_State* L) {
    if (imgui_ready() && g_lua.gettop(L) >= 2) {
        const float x = static_cast<float>(lua_tonumber(L, 1));
        const float y = static_cast<float>(lua_tonumber(L, 2));
        const ImGuiCond cond = g_lua.gettop(L) >= 3 ? static_cast<ImGuiCond>(lua_tointeger(L, 3)) : 0;
        const float px = g_lua.gettop(L) >= 4 ? static_cast<float>(lua_tonumber(L, 4)) : 0.0f;
        const float py = g_lua.gettop(L) >= 5 ? static_cast<float>(lua_tonumber(L, 5)) : 0.0f;
        ImGui::SetNextWindowPos(ImVec2(x, y), cond, ImVec2(px, py));
        g_next_win_pos_set = true;
    }
    return 0;
}

int lua_imgui_SetNextWindowBgAlpha(lua_State* L) {
    if (imgui_ready() && g_lua.gettop(L) >= 1) {
        ImGui::SetNextWindowBgAlpha(static_cast<float>(lua_tonumber(L, 1)));
    }
    return 0;
}

int lua_imgui_IsItemHovered(lua_State* L) {
    const ImGuiHoveredFlags flags = g_lua.gettop(L) >= 1 ? static_cast<ImGuiHoveredFlags>(lua_tointeger(L, 1)) : 0;
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsItemHovered(flags)) ? 1 : 0);
    return 1;
}

int lua_imgui_IsItemClicked(lua_State* L) {
    const ImGuiMouseButton btn = g_lua.gettop(L) >= 1 ? static_cast<ImGuiMouseButton>(lua_tointeger(L, 1)) : ImGuiMouseButton_Left;
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsItemClicked(btn)) ? 1 : 0);
    return 1;
}

int lua_imgui_IsItemActive(lua_State* L) {
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsItemActive()) ? 1 : 0);
    return 1;
}

int lua_imgui_IsItemFocused(lua_State* L) {
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsItemFocused()) ? 1 : 0);
    return 1;
}

int lua_imgui_IsWindowHovered(lua_State* L) {
    const ImGuiHoveredFlags flags = g_lua.gettop(L) >= 1 ? static_cast<ImGuiHoveredFlags>(lua_tointeger(L, 1)) : 0;
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsWindowHovered(flags)) ? 1 : 0);
    return 1;
}

int lua_imgui_IsWindowFocused(lua_State* L) {
    const ImGuiFocusedFlags flags = g_lua.gettop(L) >= 1 ? static_cast<ImGuiFocusedFlags>(lua_tointeger(L, 1)) : 0;
    g_lua.pushboolean(L, (imgui_ready() && ImGui::IsWindowFocused(flags)) ? 1 : 0);
    return 1;
}

int lua_imgui_GetWindowWidth(lua_State* L) {
    push_lua_number(L, imgui_ready() ? ImGui::GetWindowWidth() : 0.0);
    return 1;
}

int lua_imgui_GetWindowHeight(lua_State* L) {
    push_lua_number(L, imgui_ready() ? ImGui::GetWindowHeight() : 0.0);
    return 1;
}

int lua_imgui_GetWindowSize(lua_State* L) {
    const ImVec2 sz = imgui_ready() ? ImGui::GetWindowSize() : ImVec2(0.0f, 0.0f);
    push_lua_number(L, sz.x);
    push_lua_number(L, sz.y);
    return 2;
}

int lua_imgui_GetContentRegionAvail(lua_State* L) {
    const ImVec2 sz = imgui_ready() ? ImGui::GetContentRegionAvail() : ImVec2(0.0f, 0.0f);
    push_lua_number(L, sz.x);
    push_lua_number(L, sz.y);
    return 2;
}

int lua_imgui_CalcTextSize(lua_State* L) {
    const char* text = lua_tostring(L, 1);
    const ImVec2 sz = (imgui_ready() && text) ? ImGui::CalcTextSize(text) : ImVec2(0.0f, 0.0f);
    push_lua_number(L, sz.x);
    push_lua_number(L, sz.y);
    return 2;
}

int lua_imgui_SetClipboardText(lua_State* L) {
    const char* text = lua_tostring(L, 1);
    if (imgui_ready() && text) {
        ImGui::SetClipboardText(text);
    }
    return 0;
}

int lua_imgui_BeginDisabled(lua_State* L) {
    if (!imgui_ready()) return 0;
    const bool disabled = g_lua.gettop(L) >= 1 ? (g_lua.toboolean(L, 1) != 0) : true;
    ImGui::BeginDisabled(disabled);
    ++g_disabled_depth;
    return 0;
}

int lua_imgui_EndDisabled(lua_State*) {
    if (imgui_ready() && g_disabled_depth > 0) {
        ImGui::EndDisabled();
        --g_disabled_depth;
    }
    return 0;
}

int lua_imgui_Hotkey(lua_State* L) {
    const char* label = lua_tostring(L, 1);
    int current_code = g_lua.gettop(L) >= 2 && g_lua.type(L, 2) == LUA_TNUMBER
        ? static_cast<int>(lua_tointeger(L, 2))
        : 0;
    if (!imgui_ready() || !label) {
        g_lua.pushboolean(L, 0);
        g_lua.pushinteger(L, current_code);
        return 2;
    }

    const ImGuiID id = ImGui::GetID(label);
    const bool capturing = (g_hotkey_capture_id == id);
    std::string btn_text = capturing ? "Press key..." : rom_key_name(current_code);
    btn_text += "##";
    btn_text += label;

    if (ImGui::Button(btn_text.c_str(), ImVec2(-FLT_MIN, 0.0f))) {
        g_hotkey_capture_id = capturing ? 0 : id;
    }

    bool changed = false;
    if (capturing) {
        for (const auto& entry : kRomKeys) {
            if (entry.rom_code < 0) break;
            if (ImGui::IsKeyPressed(entry.imgui_key, false)) {
                current_code = entry.rom_code;
                g_hotkey_capture_id = 0;
                changed = true;
                break;
            }
        }
    }

    g_lua.pushboolean(L, changed ? 1 : 0);
    g_lua.pushinteger(L, current_code);
    return 2;
}

int lua_imgui_fallback_noop(lua_State* L) {
    g_lua.pushboolean(L, 0);
    return 1;
}

int lua_imgui_index(lua_State* L) {
    if (const char* name = lua_tostring(L, 2)) {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        if (g_logged_missing_imgui.insert(name).second) {
            log_fmt("ImGui method not bound (using no-op): rom.ImGui.%s", name);
        }
    }
    lua_pushcfunction(L, lua_imgui_fallback_noop);
    return 1;
}

void populate_imgui_col_table(lua_State* L) {
    struct ColEntry {
        const char* name;
        int value;
    };
    constexpr std::array<ColEntry, 55> kCols = {{
        {"Text", ImGuiCol_Text},
        {"TextDisabled", ImGuiCol_TextDisabled},
        {"WindowBg", ImGuiCol_WindowBg},
        {"ChildBg", ImGuiCol_ChildBg},
        {"PopupBg", ImGuiCol_PopupBg},
        {"Border", ImGuiCol_Border},
        {"BorderShadow", ImGuiCol_BorderShadow},
        {"FrameBg", ImGuiCol_FrameBg},
        {"FrameBgHovered", ImGuiCol_FrameBgHovered},
        {"FrameBgActive", ImGuiCol_FrameBgActive},
        {"TitleBg", ImGuiCol_TitleBg},
        {"TitleBgActive", ImGuiCol_TitleBgActive},
        {"TitleBgCollapsed", ImGuiCol_TitleBgCollapsed},
        {"MenuBarBg", ImGuiCol_MenuBarBg},
        {"ScrollbarBg", ImGuiCol_ScrollbarBg},
        {"ScrollbarGrab", ImGuiCol_ScrollbarGrab},
        {"ScrollbarGrabHovered", ImGuiCol_ScrollbarGrabHovered},
        {"ScrollbarGrabActive", ImGuiCol_ScrollbarGrabActive},
        {"CheckMark", ImGuiCol_CheckMark},
        {"SliderGrab", ImGuiCol_SliderGrab},
        {"SliderGrabActive", ImGuiCol_SliderGrabActive},
        {"Button", ImGuiCol_Button},
        {"ButtonHovered", ImGuiCol_ButtonHovered},
        {"ButtonActive", ImGuiCol_ButtonActive},
        {"Header", ImGuiCol_Header},
        {"HeaderHovered", ImGuiCol_HeaderHovered},
        {"HeaderActive", ImGuiCol_HeaderActive},
        {"Separator", ImGuiCol_Separator},
        {"SeparatorHovered", ImGuiCol_SeparatorHovered},
        {"SeparatorActive", ImGuiCol_SeparatorActive},
        {"ResizeGrip", ImGuiCol_ResizeGrip},
        {"ResizeGripHovered", ImGuiCol_ResizeGripHovered},
        {"ResizeGripActive", ImGuiCol_ResizeGripActive},
        {"TabHovered", ImGuiCol_TabHovered},
        {"Tab", ImGuiCol_Tab},
        {"TabSelected", ImGuiCol_TabSelected},
        {"TabSelectedOverline", ImGuiCol_TabSelectedOverline},
        {"TabDimmed", ImGuiCol_TabDimmed},
        {"TabDimmedSelected", ImGuiCol_TabDimmedSelected},
        {"TabDimmedSelectedOverline", ImGuiCol_TabDimmedSelectedOverline},
        {"PlotLines", ImGuiCol_PlotLines},
        {"PlotLinesHovered", ImGuiCol_PlotLinesHovered},
        {"PlotHistogram", ImGuiCol_PlotHistogram},
        {"PlotHistogramHovered", ImGuiCol_PlotHistogramHovered},
        {"TableHeaderBg", ImGuiCol_TableHeaderBg},
        {"TableBorderStrong", ImGuiCol_TableBorderStrong},
        {"TableBorderLight", ImGuiCol_TableBorderLight},
        {"TableRowBg", ImGuiCol_TableRowBg},
        {"TableRowBgAlt", ImGuiCol_TableRowBgAlt},
        {"TextLink", ImGuiCol_TextLink},
        {"TextSelectedBg", ImGuiCol_TextSelectedBg},
        {"DragDropTarget", ImGuiCol_DragDropTarget},
        {"NavCursor", ImGuiCol_NavCursor},
        {"NavWindowingHighlight", ImGuiCol_NavWindowingHighlight},
        {"ModalWindowDimBg", ImGuiCol_ModalWindowDimBg},
    }};
    lua_newtable(L);
    for (const auto& entry : kCols) {
        g_lua.pushinteger(L, entry.value);
        g_lua.setfield(L, -2, entry.name);
    }
    g_lua.setfield(L, -2, "ImGuiCol");
}

struct ImGuiEnumEntry {
    const char* name;
    int value;
};

template <size_t N>
void populate_enum_table(lua_State* L, const char* table_name, const std::array<ImGuiEnumEntry, N>& entries) {
    lua_newtable(L);
    for (const auto& entry : entries) {
        g_lua.pushinteger(L, entry.value);
        g_lua.setfield(L, -2, entry.name);
    }
    g_lua.setfield(L, -2, table_name);
}

void populate_imgui_enum_tables(lua_State* L) {
    populate_imgui_col_table(L);

    constexpr std::array<ImGuiEnumEntry, 23> kWindowFlags = {{
        {"None", ImGuiWindowFlags_None},
        {"NoTitleBar", ImGuiWindowFlags_NoTitleBar},
        {"NoResize", ImGuiWindowFlags_NoResize},
        {"NoMove", ImGuiWindowFlags_NoMove},
        {"NoScrollbar", ImGuiWindowFlags_NoScrollbar},
        {"NoScrollWithMouse", ImGuiWindowFlags_NoScrollWithMouse},
        {"NoCollapse", ImGuiWindowFlags_NoCollapse},
        {"AlwaysAutoResize", ImGuiWindowFlags_AlwaysAutoResize},
        {"NoBackground", ImGuiWindowFlags_NoBackground},
        {"NoSavedSettings", ImGuiWindowFlags_NoSavedSettings},
        {"NoMouseInputs", ImGuiWindowFlags_NoMouseInputs},
        {"MenuBar", ImGuiWindowFlags_MenuBar},
        {"HorizontalScrollbar", ImGuiWindowFlags_HorizontalScrollbar},
        {"NoFocusOnAppearing", ImGuiWindowFlags_NoFocusOnAppearing},
        {"NoBringToFrontOnFocus", ImGuiWindowFlags_NoBringToFrontOnFocus},
        {"AlwaysVerticalScrollbar", ImGuiWindowFlags_AlwaysVerticalScrollbar},
        {"AlwaysHorizontalScrollbar", ImGuiWindowFlags_AlwaysHorizontalScrollbar},
        {"NoNavInputs", ImGuiWindowFlags_NoNavInputs},
        {"NoNavFocus", ImGuiWindowFlags_NoNavFocus},
        {"UnsavedDocument", ImGuiWindowFlags_UnsavedDocument},
        {"NoNav", ImGuiWindowFlags_NoNav},
        {"NoDecoration", ImGuiWindowFlags_NoDecoration},
        {"NoInputs", ImGuiWindowFlags_NoInputs},
    }};
    populate_enum_table(L, "ImGuiWindowFlags", kWindowFlags);

    constexpr std::array<ImGuiEnumEntry, 10> kChildFlags = {{
        {"None", ImGuiChildFlags_None},
        {"Borders", ImGuiChildFlags_Borders},
        {"Border", ImGuiChildFlags_Border},
        {"AlwaysUseWindowPadding", ImGuiChildFlags_AlwaysUseWindowPadding},
        {"ResizeX", ImGuiChildFlags_ResizeX},
        {"ResizeY", ImGuiChildFlags_ResizeY},
        {"AutoResizeX", ImGuiChildFlags_AutoResizeX},
        {"AutoResizeY", ImGuiChildFlags_AutoResizeY},
        {"AlwaysAutoResize", ImGuiChildFlags_AlwaysAutoResize},
        {"FrameStyle", ImGuiChildFlags_FrameStyle},
    }};
    populate_enum_table(L, "ImGuiChildFlags", kChildFlags);

    constexpr std::array<ImGuiEnumEntry, 13> kTreeFlags = {{
        {"None", ImGuiTreeNodeFlags_None},
        {"Selected", ImGuiTreeNodeFlags_Selected},
        {"Framed", ImGuiTreeNodeFlags_Framed},
        {"AllowOverlap", ImGuiTreeNodeFlags_AllowOverlap},
        {"NoTreePushOnOpen", ImGuiTreeNodeFlags_NoTreePushOnOpen},
        {"NoAutoOpenOnLog", ImGuiTreeNodeFlags_NoAutoOpenOnLog},
        {"DefaultOpen", ImGuiTreeNodeFlags_DefaultOpen},
        {"OpenOnDoubleClick", ImGuiTreeNodeFlags_OpenOnDoubleClick},
        {"OpenOnArrow", ImGuiTreeNodeFlags_OpenOnArrow},
        {"Leaf", ImGuiTreeNodeFlags_Leaf},
        {"Bullet", ImGuiTreeNodeFlags_Bullet},
        {"FramePadding", ImGuiTreeNodeFlags_FramePadding},
        {"CollapsingHeader", ImGuiTreeNodeFlags_CollapsingHeader},
    }};
    populate_enum_table(L, "ImGuiTreeNodeFlags", kTreeFlags);

    constexpr std::array<ImGuiEnumEntry, 17> kTableFlags = {{
        {"None", ImGuiTableFlags_None},
        {"Resizable", ImGuiTableFlags_Resizable},
        {"Reorderable", ImGuiTableFlags_Reorderable},
        {"Hideable", ImGuiTableFlags_Hideable},
        {"Sortable", ImGuiTableFlags_Sortable},
        {"NoSavedSettings", ImGuiTableFlags_NoSavedSettings},
        {"RowBg", ImGuiTableFlags_RowBg},
        {"BordersInnerH", ImGuiTableFlags_BordersInnerH},
        {"BordersOuterH", ImGuiTableFlags_BordersOuterH},
        {"BordersInnerV", ImGuiTableFlags_BordersInnerV},
        {"BordersOuterV", ImGuiTableFlags_BordersOuterV},
        {"BordersH", ImGuiTableFlags_BordersH},
        {"BordersV", ImGuiTableFlags_BordersV},
        {"BordersInner", ImGuiTableFlags_BordersInner},
        {"BordersOuter", ImGuiTableFlags_BordersOuter},
        {"Borders", ImGuiTableFlags_Borders},
        {"SizingStretchSame", ImGuiTableFlags_SizingStretchSame},
    }};
    populate_enum_table(L, "ImGuiTableFlags", kTableFlags);

    constexpr std::array<ImGuiEnumEntry, 15> kColorEditFlags = {{
        {"None", ImGuiColorEditFlags_None},
        {"NoAlpha", ImGuiColorEditFlags_NoAlpha},
        {"NoPicker", ImGuiColorEditFlags_NoPicker},
        {"NoOptions", ImGuiColorEditFlags_NoOptions},
        {"NoSmallPreview", ImGuiColorEditFlags_NoSmallPreview},
        {"NoInputs", ImGuiColorEditFlags_NoInputs},
        {"NoTooltip", ImGuiColorEditFlags_NoTooltip},
        {"NoLabel", ImGuiColorEditFlags_NoLabel},
        {"NoSidePreview", ImGuiColorEditFlags_NoSidePreview},
        {"NoDragDrop", ImGuiColorEditFlags_NoDragDrop},
        {"AlphaBar", ImGuiColorEditFlags_AlphaBar},
        {"AlphaPreview", ImGuiColorEditFlags_AlphaPreview},
        {"DisplayRGB", ImGuiColorEditFlags_DisplayRGB},
        {"DisplayHSV", ImGuiColorEditFlags_DisplayHSV},
        {"DisplayHex", ImGuiColorEditFlags_DisplayHex},
    }};
    populate_enum_table(L, "ImGuiColorEditFlags", kColorEditFlags);

    constexpr std::array<ImGuiEnumEntry, 6> kSelectableFlags = {{
        {"None", ImGuiSelectableFlags_None},
        {"NoAutoClosePopups", ImGuiSelectableFlags_NoAutoClosePopups},
        {"DontClosePopups", ImGuiSelectableFlags_DontClosePopups},
        {"SpanAllColumns", ImGuiSelectableFlags_SpanAllColumns},
        {"AllowDoubleClick", ImGuiSelectableFlags_AllowDoubleClick},
        {"Disabled", ImGuiSelectableFlags_Disabled},
    }};
    populate_enum_table(L, "ImGuiSelectableFlags", kSelectableFlags);

    constexpr std::array<ImGuiEnumEntry, 9> kInputTextFlags = {{
        {"None", ImGuiInputTextFlags_None},
        {"CharsDecimal", ImGuiInputTextFlags_CharsDecimal},
        {"CharsHexadecimal", ImGuiInputTextFlags_CharsHexadecimal},
        {"CharsUppercase", ImGuiInputTextFlags_CharsUppercase},
        {"CharsNoBlank", ImGuiInputTextFlags_CharsNoBlank},
        {"AllowTabInput", ImGuiInputTextFlags_AllowTabInput},
        {"EnterReturnsTrue", ImGuiInputTextFlags_EnterReturnsTrue},
        {"ReadOnly", ImGuiInputTextFlags_ReadOnly},
        {"Password", ImGuiInputTextFlags_Password},
    }};
    populate_enum_table(L, "ImGuiInputTextFlags", kInputTextFlags);

    constexpr std::array<ImGuiEnumEntry, 18> kStyleVars = {{
        {"Alpha", ImGuiStyleVar_Alpha},
        {"DisabledAlpha", ImGuiStyleVar_DisabledAlpha},
        {"WindowPadding", ImGuiStyleVar_WindowPadding},
        {"WindowRounding", ImGuiStyleVar_WindowRounding},
        {"WindowBorderSize", ImGuiStyleVar_WindowBorderSize},
        {"WindowMinSize", ImGuiStyleVar_WindowMinSize},
        {"WindowTitleAlign", ImGuiStyleVar_WindowTitleAlign},
        {"ChildRounding", ImGuiStyleVar_ChildRounding},
        {"ChildBorderSize", ImGuiStyleVar_ChildBorderSize},
        {"PopupRounding", ImGuiStyleVar_PopupRounding},
        {"FramePadding", ImGuiStyleVar_FramePadding},
        {"FrameRounding", ImGuiStyleVar_FrameRounding},
        {"FrameBorderSize", ImGuiStyleVar_FrameBorderSize},
        {"ItemSpacing", ImGuiStyleVar_ItemSpacing},
        {"ItemInnerSpacing", ImGuiStyleVar_ItemInnerSpacing},
        {"IndentSpacing", ImGuiStyleVar_IndentSpacing},
        {"CellPadding", ImGuiStyleVar_CellPadding},
        {"GrabRounding", ImGuiStyleVar_GrabRounding},
    }};
    populate_enum_table(L, "ImGuiStyleVar", kStyleVars);

    constexpr std::array<ImGuiEnumEntry, 5> kCond = {{
        {"None", ImGuiCond_None},
        {"Always", ImGuiCond_Always},
        {"Once", ImGuiCond_Once},
        {"FirstUseEver", ImGuiCond_FirstUseEver},
        {"Appearing", ImGuiCond_Appearing},
    }};
    populate_enum_table(L, "ImGuiCond", kCond);

    constexpr std::array<ImGuiEnumEntry, 8> kHoveredFlags = {{
        {"None", ImGuiHoveredFlags_None},
        {"ChildWindows", ImGuiHoveredFlags_ChildWindows},
        {"RootWindow", ImGuiHoveredFlags_RootWindow},
        {"AnyWindow", ImGuiHoveredFlags_AnyWindow},
        {"AllowWhenBlockedByPopup", ImGuiHoveredFlags_AllowWhenBlockedByPopup},
        {"AllowWhenBlockedByActiveItem", ImGuiHoveredFlags_AllowWhenBlockedByActiveItem},
        {"AllowWhenDisabled", ImGuiHoveredFlags_AllowWhenDisabled},
        {"ForTooltip", ImGuiHoveredFlags_ForTooltip},
    }};
    populate_enum_table(L, "ImGuiHoveredFlags", kHoveredFlags);
}

// ============================================================================
// Input Binding Registry (`rom.inputs`)
// ============================================================================

void parse_keybind_string(const std::string& raw, InputBinding& out) {
    std::string spaced = raw;
    std::replace(spaced.begin(), spaced.end(), '+', ' ');
    std::istringstream iss(spaced);
    std::string token;
    while (iss >> token) {
        std::string upper = to_upper(token);
        if (upper == "NONE") continue;
        if (upper == "CTRL" || upper == "CONTROL" || upper == "LCTRL" || upper == "RCTRL") {
            out.need_ctrl = true;
        } else if (upper == "ALT" || upper == "OPTION" || upper == "LALT" || upper == "RALT") {
            out.need_alt = true;
        } else if (upper == "SHIFT" || upper == "LSHIFT" || upper == "RSHIFT") {
            out.need_shift = true;
        } else if (upper == "CMD" || upper == "SUPER" || upper == "WIN" || upper == "COMMAND") {
            out.need_cmd = true;
        } else {
            if (upper.size() == 1 && upper[0] >= '0' && upper[0] <= '9') {
                upper = "D" + upper;
            } else if (upper == "BACKSPACE") {
                upper = "BACK";
            } else if (upper == "RETURN") {
                upper = "ENTER";
            } else if (upper == "ESC") {
                upper = "ESCAPE";
            } else if (upper == "DEL") {
                upper = "DELETE";
            } else if (upper == "INS") {
                upper = "INSERT";
            } else if (upper == "PGUP" || upper == "PRIOR") {
                upper = "PAGEUP";
            } else if (upper == "PGDN" || upper == "NEXT") {
                upper = "PAGEDOWN";
            } else if (upper == "UPARROW") {
                upper = "UP";
            } else if (upper == "DOWNARROW") {
                upper = "DOWN";
            } else if (upper == "LEFTARROW") {
                upper = "LEFT";
            } else if (upper == "RIGHTARROW") {
                upper = "RIGHT";
            }
            out.key_upper = upper;
        }
    }
}

int lua_inputs_on_key_pressed(lua_State* L) {
    std::string keybind_str;
    int fn_stack_idx = 0;

    if (g_lua.type(L, 1) == LUA_TTABLE) {
        g_lua.rawgeti(L, 1, 1);
        if (g_lua.type(L, -1) == LUA_TSTRING) {
            keybind_str = lua_tostring(L, -1);
        }
        lua_pop(L, 1);
        if (keybind_str.empty()) {
            g_lua.getfield(L, 1, "Key");
            if (g_lua.type(L, -1) == LUA_TSTRING) keybind_str = lua_tostring(L, -1);
            lua_pop(L, 1);
        }

        // Check numeric element [2], then named keys Callback/Func, then any function entry.
        g_lua.rawgeti(L, 1, 2);
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            fn_stack_idx = g_lua.gettop(L);
        } else {
            lua_pop(L, 1);
            g_lua.getfield(L, 1, "Callback");
            if (g_lua.type(L, -1) == LUA_TFUNCTION) {
                fn_stack_idx = g_lua.gettop(L);
            } else {
                lua_pop(L, 1);
                g_lua.pushnil(L);
                while (g_lua.next(L, 1) != 0) {
                    if (g_lua.type(L, -1) == LUA_TFUNCTION) {
                        g_lua.remove(L, -2);
                        fn_stack_idx = g_lua.gettop(L);
                        break;
                    }
                    lua_pop(L, 1);
                }
            }
        }
    } else if (g_lua.type(L, 1) == LUA_TSTRING && g_lua.type(L, 2) == LUA_TFUNCTION) {
        keybind_str = lua_tostring(L, 1);
        g_lua.pushvalue(L, 2);
        fn_stack_idx = g_lua.gettop(L);
    }

    if (fn_stack_idx == 0) {
        g_lua.pushinteger(L, 0);
        return 1;
    }

    g_lua.pushvalue(L, fn_stack_idx);
    const int fn_ref = g_lua.ref(L, LUA_REGISTRYINDEX);
    if (fn_stack_idx > 2) {
        lua_pop(L, 1);
    }

    InputBinding binding;
    parse_keybind_string(keybind_str, binding);
    binding.callback_ref = fn_ref;

    int assigned = 0;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        auto& st = g_state_callbacks[L];
        assigned = st.next_input_handle++;
        binding.handle = assigned;
        st.key_bindings.push_back(std::move(binding));
    }

    g_lua.pushinteger(L, assigned);
    return 1;
}

int lua_inputs_remove_on_key_pressed(lua_State* L) {
    const int target = static_cast<int>(lua_tointeger(L, 1));
    int ref_to_free = -1;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        auto it = g_state_callbacks.find(L);
        if (it != g_state_callbacks.end()) {
            auto& vec = it->second.key_bindings;
            for (auto vit = vec.begin(); vit != vec.end(); ++vit) {
                if (vit->handle == target) {
                    ref_to_free = vit->callback_ref;
                    vec.erase(vit);
                    break;
                }
            }
        }
    }
    if (ref_to_free >= 0) {
        g_lua.unref(L, LUA_REGISTRYINDEX, ref_to_free);
    }
    return 0;
}

// ============================================================================
// Plugin Discovery & Dependency Topological Sort
// ============================================================================

struct PluginEntry {
    std::string guid;
    std::string version = "0.0.0";
    std::filesystem::path folder;
    std::filesystem::path main_lua;
    std::vector<std::string> dependencies;
};

std::string parse_manifest_version(const std::filesystem::path& manifest_path) {
    std::ifstream in(manifest_path);
    if (!in) return "0.0.0";
    std::stringstream ss;
    ss << in.rdbuf();
    const std::string content = ss.str();
    const auto key = content.find("\"version_number\"");
    if (key == std::string::npos) return "0.0.0";
    const auto colon = content.find(':', key + 16);
    if (colon == std::string::npos) return "0.0.0";
    const auto q1 = content.find('"', colon + 1);
    const auto q2 = q1 != std::string::npos ? content.find('"', q1 + 1) : std::string::npos;
    return (q2 != std::string::npos && q2 > q1 + 1) ? content.substr(q1 + 1, q2 - q1 - 1) : "0.0.0";
}

std::vector<std::string> parse_dependencies_array(const std::string& content, size_t start_pos = 0, size_t end_pos = std::string::npos) {
    std::vector<std::string> deps;
    const auto limit = std::min(content.size(), end_pos);
    const auto key_pos = content.find("\"dependencies\"", start_pos);
    if (key_pos == std::string::npos || key_pos >= limit) return deps;
    const auto open_bracket = content.find('[', key_pos);
    if (open_bracket == std::string::npos || open_bracket >= limit) return deps;
    const auto close_bracket = content.find(']', open_bracket);
    if (close_bracket == std::string::npos || close_bracket >= limit) return deps;

    size_t pos = open_bracket + 1;
    while (pos < close_bracket) {
        const auto q1 = content.find('"', pos);
        if (q1 == std::string::npos || q1 >= close_bracket) break;
        const auto q2 = content.find('"', q1 + 1);
        if (q2 == std::string::npos || q2 >= close_bracket) break;
        std::string raw = content.substr(q1 + 1, q2 - q1 - 1);
        const auto last_dash = raw.rfind('-');
        if (last_dash != std::string::npos && last_dash > 0) {
            deps.push_back(raw.substr(0, last_dash));
        }
        pos = q2 + 1;
    }
    return deps;
}

std::vector<std::string> parse_manifest_dependencies(const std::filesystem::path& manifest_path) {
    std::ifstream in(manifest_path, std::ios::binary);
    if (!in) return {};
    std::stringstream ss;
    ss << in.rdbuf();
    std::string content = ss.str();
    strip_utf8_bom(content);
    return parse_dependencies_array(content);
}

std::unordered_map<std::string, std::vector<std::string>> parse_profile_dependencies(const std::filesystem::path& profile_json) {
    std::unordered_map<std::string, std::vector<std::string>> result;
    std::ifstream in(profile_json);
    if (!in) return result;
    std::stringstream ss;
    ss << in.rdbuf();
    const std::string content = ss.str();

    const auto mods_key = content.find("\"mods\"");
    if (mods_key == std::string::npos) return result;
    const auto arr_start = content.find('[', mods_key);
    if (arr_start == std::string::npos) return result;

    size_t i = arr_start + 1;
    while (i < content.size()) {
        while (i < content.size() && content[i] != '{' && content[i] != ']') ++i;
        if (i >= content.size() || content[i] == ']') break;

        const size_t obj_start = i;
        int depth = 0;
        bool in_string = false;
        bool escaped = false;
        while (i < content.size()) {
            const char c = content[i];
            if (in_string) {
                if (escaped) escaped = false;
                else if (c == '\\') escaped = true;
                else if (c == '"') in_string = false;
            } else {
                if (c == '"') in_string = true;
                else if (c == '{') ++depth;
                else if (c == '}') {
                    --depth;
                    if (depth == 0) {
                        ++i;
                        break;
                    }
                }
            }
            ++i;
        }
        const size_t obj_end = i;

        const auto id_key = content.find("\"id\"", obj_start);
        if (id_key != std::string::npos && id_key < obj_end) {
            const auto colon = content.find(':', id_key + 4);
            const auto q1 = colon != std::string::npos ? content.find('"', colon + 1) : std::string::npos;
            const auto q2 = q1 != std::string::npos ? content.find('"', q1 + 1) : std::string::npos;
            if (q2 != std::string::npos && q2 < obj_end) {
                const std::string id = content.substr(q1 + 1, q2 - q1 - 1);
                result[id] = parse_dependencies_array(content, obj_start, obj_end);
            }
        }
    }
    return result;
}

std::vector<PluginEntry> discover_plugins_ordered(const ProfilePaths& paths) {
    const auto profile_deps = parse_profile_dependencies(paths.root / "profile.json");
    std::vector<PluginEntry> found;
    std::error_code ec;
    for (const auto& entry : std::filesystem::directory_iterator(paths.plugins, ec)) {
        if (!entry.is_directory(ec)) continue;
        const auto main_lua = entry.path() / "main.lua";
        if (!std::filesystem::is_regular_file(main_lua, ec)) continue;
        PluginEntry p;
        p.guid = entry.path().filename().string();
        p.version = parse_manifest_version(entry.path() / "manifest.json");
        p.folder = entry.path();
        p.main_lua = main_lua;

        std::unordered_set<std::string> seen;
        for (const auto& d : parse_manifest_dependencies(entry.path() / "manifest.json")) {
            if (seen.insert(d).second) p.dependencies.push_back(d);
        }
        if (auto it = profile_deps.find(p.guid); it != profile_deps.end()) {
            for (const auto& d : it->second) {
                if (seen.insert(d).second) p.dependencies.push_back(d);
            }
        }
        found.push_back(std::move(p));
    }
    std::sort(found.begin(), found.end(), [](const PluginEntry& a, const PluginEntry& b) {
        return a.guid < b.guid;
    });

    std::unordered_map<std::string, size_t> index_by_guid;
    for (size_t i = 0; i < found.size(); ++i) {
        index_by_guid[found[i].guid] = i;
    }

    std::vector<PluginEntry> ordered;
    ordered.reserve(found.size());
    std::vector<int> state(found.size(), 0);

    auto visit = [&](auto& self, size_t idx) -> void {
        if (state[idx] != 0) return;
        state[idx] = 1;
        for (const auto& dep : found[idx].dependencies) {
            if (auto it = index_by_guid.find(dep); it != index_by_guid.end()) {
                self(self, it->second);
            }
        }
        state[idx] = 2;
        ordered.push_back(found[idx]);
    };

    for (size_t i = 0; i < found.size(); ++i) {
        visit(visit, i);
    }
    return ordered;
}

void invoke_ref_list(lua_State* L, const std::vector<int>& refs, const char* label, bool isolate_imgui_id = false) {
    for (int fn_ref : refs) {
        const int saved_top = g_lua.gettop(L);
        begin_imgui_frame_tracking();
        if (isolate_imgui_id) {
            ImGui::PushID(fn_ref);
        }
        g_lua.rawgeti(L, LUA_REGISTRYINDEX, fn_ref);
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
                const char* err = lua_tostring(L, -1);
                int count = 0;
                {
                    std::lock_guard<std::mutex> lock(g_state_mutex);
                    count = ++g_state_callbacks[L].callback_error_counts[fn_ref];
                }
                if (count <= 3) {
                    log_fmt("%s error: %s", label, err ? err : "<unknown>");
                } else if (count == 4) {
                    log_fmt("%s: suppressing further errors for callback ref %d", label, fn_ref);
                }
            }
        }
        end_imgui_frame_tracking();
        if (isolate_imgui_id) {
            ImGui::PopID();
        }
        g_lua.settop(L, saved_top);
    }
}

}  // namespace

ProfilePaths resolve_profile_paths() {
    std::filesystem::path root;
    if (const char* env_dir = std::getenv("HELL2MODDING_PROFILE_DIR"); env_dir && env_dir[0] != '\0') {
        root = env_dir;
    } else if (const char* home = std::getenv("HOME"); home && home[0] != '\0') {
        root = std::filesystem::path(home) / "Library/Application Support/TartarusManager/Profiles/Default";
    } else {
        root = std::filesystem::temp_directory_path() / "TartarusManager/Profiles/Default";
    }

    ProfilePaths paths{
        root,
        root / "plugins",
        root / "plugins_data",
        root / "config",
    };

    std::error_code ec;
    std::filesystem::create_directories(paths.plugins, ec);
    std::filesystem::create_directories(paths.plugins_data, ec);
    std::filesystem::create_directories(paths.config, ec);
    return paths;
}

void init_rom_for_state(lua_State* L) {
    if (!L || !g_lua.has_full_api()) {
        return;
    }

    init_lua_stdlib_compat(L);

    lua_newtable(L);  // rom

    g_lua.getglobal(L, "_G");
    g_lua.setfield(L, -2, "game");

    lua_newtable(L);  // rom.mods
    if (g_lua.setmetatable) {
        lua_newtable(L);  // mt
        lua_newtable(L);  // __index
        set_cfunc(L, "on_all_mods_loaded", lua_mods_on_all_mods_loaded);
        g_lua.setfield(L, -2, "__index");
        g_lua.setmetatable(L, -2);
    } else {
        set_cfunc(L, "on_all_mods_loaded", lua_mods_on_all_mods_loaded);
    }
    g_lua.setfield(L, -2, "mods");

    lua_newtable(L);  // rom.paths
    set_cfunc(L, "profile", lua_paths_profile);
    set_cfunc(L, "plugins", lua_paths_plugins);
    set_cfunc(L, "plugins_data", lua_paths_plugins_data);
    set_cfunc(L, "config", lua_paths_config);
    set_cfunc(L, "Content", lua_paths_content);
    set_cfunc(L, "GameInstall", lua_paths_game_install);
    g_lua.setfield(L, -2, "paths");

    lua_newtable(L);  // rom.log
    set_cfunc(L, "info", lua_log_info);
    set_cfunc(L, "warning", lua_log_warning);
    set_cfunc(L, "error", lua_log_error);
    set_cfunc(L, "debug", lua_log_debug);
    g_lua.setfield(L, -2, "log");

    lua_newtable(L);  // rom.path
    set_cfunc(L, "combine", lua_path_combine);
    set_cfunc(L, "get_parent", lua_path_get_parent);
    set_cfunc(L, "filename", lua_path_filename);
    set_cfunc(L, "stem", lua_path_stem);
    set_cfunc(L, "extension", lua_path_extension);
    set_cfunc(L, "exists", lua_path_exists);
    set_cfunc(L, "is_directory", lua_path_is_directory);
    set_cfunc(L, "is_file", lua_path_is_file);
    set_cfunc(L, "copy_file", lua_path_copy_file);
    set_cfunc(L, "create_directory", lua_path_create_directory);
    set_cfunc(L, "get_files", lua_path_get_files);
    set_cfunc(L, "get_directories", lua_path_get_directories);
    g_lua.setfield(L, -2, "path");

    lua_newtable(L);  // rom.on_import
    set_cfunc(L, "pre", lua_on_import_pre);
    set_cfunc(L, "post", lua_on_import_post);
    lua_newtable(L);
    g_lua.setfield(L, -2, "_pre");
    lua_newtable(L);
    g_lua.setfield(L, -2, "_post");
    g_lua.setfield(L, -2, "on_import");

    lua_newtable(L);  // rom.data
    set_cfunc(L, "on_sjson_read_as_string", lua_data_on_sjson_read_as_string);
    set_cfunc(L, "get_hash_guid_from_string", lua_data_get_hash_guid_from_string);
    set_cfunc(L, "get_string_from_hash_guid", lua_data_get_string_from_hash_guid);
    set_cfunc(L, "load_package_overrides_set", lua_data_load_package_overrides_set);
    set_cfunc(L, "load_package_overrides_get", lua_data_load_package_overrides_get);
    set_cfunc(L, "register_sjson_file", lua_data_register_sjson_file);
    set_cfunc(L, "register_content_directory", lua_data_register_content_directory);
    set_cfunc(L, "register_file_redirect", lua_data_register_file_redirect);
    set_cfunc(L, "register_plugin_file", lua_data_register_plugin_file);
    g_lua.setfield(L, -2, "data");

    lua_newtable(L);  // rom.audio
    set_cfunc(L, "load_bank", lua_audio_load_bank);
    g_lua.setfield(L, -2, "audio");

    lua_newtable(L);  // rom.toml
    set_cfunc(L, "decode", lua_toml_decode);
    set_cfunc(L, "encode", lua_toml_encode);
    set_cfunc(L, "decodeFromFile", lua_toml_decode_from_file);
    set_cfunc(L, "encodeToFile", lua_toml_encode_to_file);
    g_lua.setfield(L, -2, "toml");

    lua_newtable(L);  // rom.gui
    set_cfunc(L, "add_imgui", lua_gui_add_imgui);
    set_cfunc(L, "add_to_menu_bar", lua_gui_add_to_menu_bar);
    set_cfunc(L, "add_always_draw_imgui", lua_gui_add_always_draw_imgui);
    set_cfunc(L, "is_open", lua_gui_is_open);
    set_cfunc(L, "toggle", lua_gui_toggle);
    g_lua.setfield(L, -2, "gui");

    lua_newtable(L);  // rom.inputs
    set_cfunc(L, "on_key_pressed", lua_inputs_on_key_pressed);
    set_cfunc(L, "remove_on_key_pressed", lua_inputs_remove_on_key_pressed);
    g_lua.setfield(L, -2, "inputs");

    populate_imgui_enum_tables(L);

    lua_newtable(L);  // rom.ImGui
    if (g_lua.setmetatable) {
        lua_newtable(L);
        set_cfunc(L, "__index", lua_imgui_index);
        g_lua.setmetatable(L, -2);
    }
    set_cfunc(L, "Begin", lua_imgui_Begin);
    set_cfunc(L, "End", lua_imgui_End);
    set_cfunc(L, "BeginChild", lua_imgui_BeginChild);
    set_cfunc(L, "EndChild", lua_imgui_EndChild);
    set_cfunc(L, "BeginGroup", lua_imgui_BeginGroup);
    set_cfunc(L, "EndGroup", lua_imgui_EndGroup);
    set_cfunc(L, "BeginMenuBar", lua_imgui_BeginMenuBar);
    set_cfunc(L, "EndMenuBar", lua_imgui_EndMenuBar);
    set_cfunc(L, "BeginMenu", lua_imgui_BeginMenu);
    set_cfunc(L, "EndMenu", lua_imgui_EndMenu);
    set_cfunc(L, "MenuItem", lua_imgui_MenuItem);
    set_cfunc(L, "BeginTabBar", lua_imgui_BeginTabBar);
    set_cfunc(L, "EndTabBar", lua_imgui_EndTabBar);
    set_cfunc(L, "BeginTabItem", lua_imgui_BeginTabItem);
    set_cfunc(L, "EndTabItem", lua_imgui_EndTabItem);
    set_cfunc(L, "BeginTable", lua_imgui_BeginTable);
    set_cfunc(L, "EndTable", lua_imgui_EndTable);
    set_cfunc(L, "TableSetupColumn", lua_imgui_TableSetupColumn);
    set_cfunc(L, "TableHeadersRow", lua_imgui_TableHeadersRow);
    set_cfunc(L, "TableNextRow", lua_imgui_TableNextRow);
    set_cfunc(L, "TableNextColumn", lua_imgui_TableNextColumn);
    set_cfunc(L, "TableSetColumnIndex", lua_imgui_TableSetColumnIndex);
    set_cfunc(L, "BeginTooltip", lua_imgui_BeginTooltip);
    set_cfunc(L, "EndTooltip", lua_imgui_EndTooltip);
    set_cfunc(L, "SetTooltip", lua_imgui_SetTooltip);
    set_cfunc(L, "OpenPopup", lua_imgui_OpenPopup);
    set_cfunc(L, "BeginPopup", lua_imgui_BeginPopup);
    set_cfunc(L, "BeginPopupModal", lua_imgui_BeginPopupModal);
    set_cfunc(L, "CloseCurrentPopup", lua_imgui_CloseCurrentPopup);
    set_cfunc(L, "EndPopup", lua_imgui_EndPopup);
    set_cfunc(L, "TreeNode", lua_imgui_TreeNode);
    set_cfunc(L, "TreeNodeEx", lua_imgui_TreeNodeEx);
    set_cfunc(L, "TreePop", lua_imgui_TreePop);
    set_cfunc(L, "CollapsingHeader", lua_imgui_CollapsingHeader);
    set_cfunc(L, "Checkbox", lua_imgui_Checkbox);
    set_cfunc(L, "Button", lua_imgui_Button);
    set_cfunc(L, "SmallButton", lua_imgui_SmallButton);
    set_cfunc(L, "InvisibleButton", lua_imgui_InvisibleButton);
    set_cfunc(L, "RadioButton", lua_imgui_RadioButton);
    set_cfunc(L, "Text", lua_imgui_Text);
    set_cfunc(L, "TextColored", lua_imgui_TextColored);
    set_cfunc(L, "TextDisabled", lua_imgui_TextDisabled);
    set_cfunc(L, "BulletText", lua_imgui_BulletText);
    set_cfunc(L, "TextWrapped", lua_imgui_TextWrapped);
    set_cfunc(L, "ProgressBar", lua_imgui_ProgressBar);
    set_cfunc(L, "InputText", lua_imgui_InputText);
    set_cfunc(L, "InputTextMultiline", lua_imgui_InputTextMultiline);
    set_cfunc(L, "InputInt", lua_imgui_InputInt);
    set_cfunc(L, "InputFloat", lua_imgui_InputFloat);
    set_cfunc(L, "DragInt", lua_imgui_DragInt);
    set_cfunc(L, "DragFloat", lua_imgui_DragFloat);
    set_cfunc(L, "SliderInt", lua_imgui_SliderInt);
    set_cfunc(L, "SliderFloat", lua_imgui_SliderFloat);
    set_cfunc(L, "ColorEdit3", lua_imgui_ColorEdit3);
    set_cfunc(L, "ColorEdit4", lua_imgui_ColorEdit4);
    set_cfunc(L, "ColorPicker4", lua_imgui_ColorPicker4);
    set_cfunc(L, "Combo", lua_imgui_Combo);
    set_cfunc(L, "BeginCombo", lua_imgui_BeginCombo);
    set_cfunc(L, "EndCombo", lua_imgui_EndCombo);
    set_cfunc(L, "Selectable", lua_imgui_Selectable);
    set_cfunc(L, "SetItemDefaultFocus", lua_imgui_SetItemDefaultFocus);
    set_cfunc(L, "SameLine", lua_imgui_SameLine);
    set_cfunc(L, "Separator", lua_imgui_Separator);
    set_cfunc(L, "Spacing", lua_imgui_Spacing);
    set_cfunc(L, "Dummy", lua_imgui_Dummy);
    set_cfunc(L, "NewLine", lua_imgui_NewLine);
    set_cfunc(L, "Columns", lua_imgui_Columns);
    set_cfunc(L, "NextColumn", lua_imgui_NextColumn);
    set_cfunc(L, "Indent", lua_imgui_Indent);
    set_cfunc(L, "Unindent", lua_imgui_Unindent);
    set_cfunc(L, "PushID", lua_imgui_PushID);
    set_cfunc(L, "PopID", lua_imgui_PopID);
    set_cfunc(L, "PushItemWidth", lua_imgui_PushItemWidth);
    set_cfunc(L, "PopItemWidth", lua_imgui_PopItemWidth);
    set_cfunc(L, "SetNextItemWidth", lua_imgui_SetNextItemWidth);
    set_cfunc(L, "SetNextWindowSize", lua_imgui_SetNextWindowSize);
    set_cfunc(L, "SetNextWindowPos", lua_imgui_SetNextWindowPos);
    set_cfunc(L, "SetNextWindowBgAlpha", lua_imgui_SetNextWindowBgAlpha);
    set_cfunc(L, "PushStyleColor", lua_imgui_PushStyleColor);
    set_cfunc(L, "PopStyleColor", lua_imgui_PopStyleColor);
    set_cfunc(L, "PushStyleVar", lua_imgui_PushStyleVar);
    set_cfunc(L, "PopStyleVar", lua_imgui_PopStyleVar);
    set_cfunc(L, "BeginDisabled", lua_imgui_BeginDisabled);
    set_cfunc(L, "EndDisabled", lua_imgui_EndDisabled);
    set_cfunc(L, "IsItemHovered", lua_imgui_IsItemHovered);
    set_cfunc(L, "IsItemClicked", lua_imgui_IsItemClicked);
    set_cfunc(L, "IsItemActive", lua_imgui_IsItemActive);
    set_cfunc(L, "IsItemFocused", lua_imgui_IsItemFocused);
    set_cfunc(L, "IsWindowHovered", lua_imgui_IsWindowHovered);
    set_cfunc(L, "IsWindowFocused", lua_imgui_IsWindowFocused);
    set_cfunc(L, "GetWindowWidth", lua_imgui_GetWindowWidth);
    set_cfunc(L, "GetWindowHeight", lua_imgui_GetWindowHeight);
    set_cfunc(L, "GetWindowSize", lua_imgui_GetWindowSize);
    set_cfunc(L, "GetContentRegionAvail", lua_imgui_GetContentRegionAvail);
    set_cfunc(L, "CalcTextSize", lua_imgui_CalcTextSize);
    set_cfunc(L, "SetClipboardText", lua_imgui_SetClipboardText);
    set_cfunc(L, "Hotkey", lua_imgui_Hotkey);
    g_lua.setfield(L, -2, "ImGui");

    g_lua.setglobal(L, "rom");

    install_rom_config_subsystem(L);

    log_fmt("Initialized global 'rom' table + POSIX stdlib compat for Lua state %p", static_cast<void*>(L));
}

void load_plugins_for_state(lua_State* L, LoadBufferFn orig_loadbufferx) {
    if (!L || !orig_loadbufferx || !g_lua.has_full_api()) {
        return;
    }

    const ProfilePaths paths = resolve_profile_paths();
    const auto plugins = discover_plugins_ordered(paths);
    log_fmt("Found %zu plugin(s) in %s", plugins.size(), paths.plugins.c_str());

    for (const auto& plugin : plugins) {
        const int saved_top = g_lua.gettop(L);
        std::ifstream file(plugin.main_lua, std::ios::binary);
        if (!file) {
            log_fmt("Skipping plugin %s: failed to open main.lua", plugin.guid.c_str());
            continue;
        }
        std::stringstream ss;
        ss << file.rdbuf();
        std::string code = ss.str();
        strip_utf8_bom(code);

        const auto data_dir = paths.plugins_data / plugin.guid;
        const auto sjson_dir = data_dir / "Hell2Modding-SJSON";
        const auto cfg_dir = paths.config / plugin.guid;
        std::error_code ec;
        std::filesystem::create_directories(data_dir, ec);
        std::filesystem::create_directories(sjson_dir, ec);
        std::filesystem::create_directories(cfg_dir, ec);
        scan_sjson_data_directory(sjson_dir);
        scan_plugin_content_directory(data_dir / "Content");
        scan_plugin_data_packages(plugin.guid, data_dir);

        const std::string chunk_name = "@" + plugin.main_lua.string();
        const int load_rc = orig_loadbufferx(L, code.data(), code.size(), chunk_name.c_str(), "t");
        if (load_rc != LUA_OK) {
            const char* err = lua_tostring(L, -1);
            log_fmt("Plugin load error (%s): %s", plugin.guid.c_str(), err ? err : "<unknown>");
            g_lua.settop(L, saved_top);
            continue;
        }

        // Create an isolated per-plugin _ENV with metatable { __index = _G } (required by ENVY).
        lua_newtable(L);  // env
        lua_newtable(L);  // mt
        g_lua.getglobal(L, "_G");
        g_lua.setfield(L, -2, "__index");
        g_lua.setmetatable(L, -2);

        lua_newtable(L);  // _PLUGIN
        g_lua.pushstring(L, plugin.guid.c_str());
        g_lua.setfield(L, -2, "guid");
        g_lua.pushstring(L, plugin.version.c_str());
        g_lua.setfield(L, -2, "version");
        g_lua.pushstring(L, plugin.folder.c_str());
        g_lua.setfield(L, -2, "plugins_mod_folder_path");
        g_lua.pushstring(L, data_dir.c_str());
        g_lua.setfield(L, -2, "plugins_data_mod_folder_path");
        g_lua.pushstring(L, sjson_dir.c_str());
        g_lua.setfield(L, -2, "sjson_data_path");
        g_lua.pushstring(L, cfg_dir.c_str());
        g_lua.setfield(L, -2, "config_mod_folder_path");
        g_lua.pushvalue(L, -1);
        g_lua.setglobal(L, "_PLUGIN");
        g_lua.setfield(L, -2, "_PLUGIN");

        g_lua.getglobal(L, "rom");
        if (g_lua.type(L, -1) == LUA_TTABLE) {
            g_lua.getfield(L, -1, "mods");
            if (g_lua.type(L, -1) == LUA_TTABLE) {
                g_lua.pushvalue(L, -3);  // env
                g_lua.setfield(L, -2, plugin.guid.c_str());
            }
            lua_pop(L, 1);  // mods
        }
        lua_pop(L, 1);  // rom

        if (!g_lua.setupvalue(L, -2, 1)) {
            lua_pop(L, 1);
        }

        const int call_rc = lua_pcall(L, 0, 1, 0);
        if (call_rc != LUA_OK) {
            const char* err = lua_tostring(L, -1);
            log_fmt("Plugin runtime error (%s): %s", plugin.guid.c_str(), err ? err : "<unknown>");
            g_lua.settop(L, saved_top);
            continue;
        }

        if (g_lua.type(L, -1) != LUA_TNIL) {
            g_lua.getglobal(L, "rom");
            if (g_lua.type(L, -1) == LUA_TTABLE) {
                g_lua.getfield(L, -1, "mods");
                if (g_lua.type(L, -1) == LUA_TTABLE) {
                    g_lua.pushvalue(L, -3);
                    g_lua.setfield(L, -2, plugin.guid.c_str());
                }
                lua_pop(L, 1);  // mods
            }
            lua_pop(L, 1);  // rom
        }
        g_lua.settop(L, saved_top);
        log_fmt("Loaded plugin: %s", plugin.guid.c_str());
    }

    std::vector<AllModsLoadedHook> pending_hooks;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        auto& st = g_state_callbacks[L];
        st.all_mods_loaded = true;
        pending_hooks.swap(st.all_mods_loaded_hooks);
    }

    for (const auto& hook : pending_hooks) {
        const int saved_top = g_lua.gettop(L);
        if (hook.plugin_ref >= 0) {
            g_lua.rawgeti(L, LUA_REGISTRYINDEX, hook.plugin_ref);
            g_lua.setglobal(L, "_PLUGIN");
        } else {
            g_lua.pushnil(L);
            g_lua.setglobal(L, "_PLUGIN");
        }

        g_lua.rawgeti(L, LUA_REGISTRYINDEX, hook.callback_ref);
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
                const char* err = lua_tostring(L, -1);
                log_fmt("on_all_mods_loaded callback error: %s", err ? err : "<unknown>");
            }
        }
        g_lua.settop(L, saved_top);
        if (g_lua.unref) {
            g_lua.unref(L, LUA_REGISTRYINDEX, hook.callback_ref);
            if (hook.plugin_ref >= 0) {
                g_lua.unref(L, LUA_REGISTRYINDEX, hook.plugin_ref);
            }
        }
    }

    // Clear global _PLUGIN so post-load game functions cannot leak the last loaded plugin's metadata.
    g_lua.pushnil(L);
    g_lua.setglobal(L, "_PLUGIN");
}

void invoke_import_callbacks(lua_State* L, const char* phase_field, const char* chunk_name) {
    if (!L || !chunk_name || !g_lua.has_full_api()) {
        return;
    }

    g_lua.getglobal(L, "rom");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        return;
    }
    g_lua.getfield(L, -1, "on_import");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 2);
        return;
    }
    g_lua.getfield(L, -1, phase_field);
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 3);
        return;
    }

    const size_t count = g_lua.rawlen(L, -1);
    for (size_t i = 1; i <= count; ++i) {
        const int saved_top = g_lua.gettop(L);
        g_lua.rawgeti(L, -1, static_cast<int>(i));
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            g_lua.pushstring(L, chunk_name);
            if (lua_pcall(L, 1, 0, 0) != LUA_OK) {
                const char* err = lua_tostring(L, -1);
                log_fmt("on_import.%s error (%s): %s", phase_field, chunk_name, err ? err : "<unknown>");
            }
        }
        g_lua.settop(L, saved_top);
    }
    lua_pop(L, 3);
}

void cleanup_state(lua_State* L) {
    std::vector<int> refs_to_unref;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        auto it = g_state_callbacks.find(L);
        if (it != g_state_callbacks.end()) {
            auto collect = [&](const std::vector<int>& vec) {
                for (int r : vec) {
                    if (r >= 0) refs_to_unref.push_back(r);
                }
            };
            collect(it->second.imgui_refs);
            for (const auto& cb : it->second.menu_bar_callbacks) {
                if (cb.ref >= 0) refs_to_unref.push_back(cb.ref);
            }
            collect(it->second.always_draw_refs);
            for (const auto& hook : it->second.sjson_hooks) {
                if (hook.callback_ref >= 0) refs_to_unref.push_back(hook.callback_ref);
            }
            for (const auto& hook : it->second.all_mods_loaded_hooks) {
                if (hook.callback_ref >= 0) refs_to_unref.push_back(hook.callback_ref);
                if (hook.plugin_ref >= 0) refs_to_unref.push_back(hook.plugin_ref);
            }
            for (const auto& kb : it->second.key_bindings) {
                if (kb.callback_ref >= 0) refs_to_unref.push_back(kb.callback_ref);
            }
            g_state_callbacks.erase(it);
        }
    }
    g_tracked_overlay_windows.clear();
    g_focus_window_requested.clear();
    g_arrange_windows_requested = false;
    if (L && g_lua.unref && g_lua.has_full_api()) {
        for (int ref : refs_to_unref) {
            g_lua.unref(L, LUA_REGISTRYINDEX, ref);
        }
    }
}

void begin_imgui_frame_tracking() {
    g_in_imgui_frame = true;
    g_next_win_pos_set = false;
    g_next_win_size_set = false;
    g_begin_depth = 0;
    g_child_depth = 0;
    g_menu_depth = 0;
    g_menu_bar_depth = 0;
    g_combo_depth = 0;
    g_popup_depth = 0;
    g_tab_bar_depth = 0;
    g_tab_item_depth = 0;
    g_table_depth = 0;
    g_group_depth = 0;
    g_tooltip_depth = 0;
    g_tree_depth = 0;
    g_id_depth = 0;
    g_style_color_depth = 0;
    g_style_var_depth = 0;
    g_item_width_depth = 0;
    g_disabled_depth = 0;
}

void end_imgui_frame_tracking() {
    while (g_disabled_depth > 0) {
        ImGui::EndDisabled();
        --g_disabled_depth;
    }
    while (g_item_width_depth > 0) {
        ImGui::PopItemWidth();
        --g_item_width_depth;
    }
    if (g_style_var_depth > 0) {
        ImGui::PopStyleVar(g_style_var_depth);
        g_style_var_depth = 0;
    }
    if (g_style_color_depth > 0) {
        ImGui::PopStyleColor(g_style_color_depth);
        g_style_color_depth = 0;
    }
    while (g_id_depth > 0) {
        ImGui::PopID();
        --g_id_depth;
    }
    while (g_tree_depth > 0) {
        ImGui::TreePop();
        --g_tree_depth;
    }
    while (g_tooltip_depth > 0) {
        ImGui::EndTooltip();
        --g_tooltip_depth;
    }
    while (g_group_depth > 0) {
        ImGui::EndGroup();
        --g_group_depth;
    }
    while (g_table_depth > 0) {
        ImGui::EndTable();
        --g_table_depth;
    }
    while (g_tab_item_depth > 0) {
        ImGui::EndTabItem();
        --g_tab_item_depth;
    }
    while (g_tab_bar_depth > 0) {
        ImGui::EndTabBar();
        --g_tab_bar_depth;
    }
    while (g_popup_depth > 0) {
        ImGui::EndPopup();
        --g_popup_depth;
    }
    while (g_combo_depth > 0) {
        ImGui::EndCombo();
        --g_combo_depth;
    }
    while (g_menu_depth > 0) {
        ImGui::EndMenu();
        --g_menu_depth;
    }
    while (g_menu_bar_depth > 0) {
        ImGui::EndMenuBar();
        --g_menu_bar_depth;
    }
    while (g_child_depth > 0) {
        ImGui::EndChild();
        --g_child_depth;
    }
    while (g_begin_depth > 0) {
        ImGui::End();
        --g_begin_depth;
    }
    g_in_imgui_frame = false;
}

void run_gui_callbacks(lua_State* L, bool overlay_open) {
    if (!L || !g_lua.has_full_api() || !ImGui::GetCurrentContext()) {
        return;
    }

    std::vector<int> always_refs;
    std::vector<MenuBarCallback> menu_callbacks;
    std::vector<int> imgui_refs;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        auto it = g_state_callbacks.find(L);
        if (it == g_state_callbacks.end()) {
            return;
        }
        always_refs = it->second.always_draw_refs;
        if (overlay_open) {
            menu_callbacks = it->second.menu_bar_callbacks;
            imgui_refs = it->second.imgui_refs;
        }
    }

    invoke_ref_list(L, always_refs, "rom.gui.always_draw");

    if (overlay_open) {
        if (ImGui::BeginMainMenuBar()) {
            ImGui::TextUnformatted("Tartarus");
            ImGui::Separator();
            if (!menu_callbacks.empty() && ImGui::BeginMenu("Mods")) {
                std::vector<std::string> owners;
                for (const auto& cb : menu_callbacks) {
                    if (std::find(owners.begin(), owners.end(), cb.owner) == owners.end()) {
                        owners.push_back(cb.owner);
                    }
                }
                for (const auto& owner : owners) {
                    std::vector<int> owner_refs;
                    for (const auto& cb : menu_callbacks) {
                        if (cb.owner == owner) {
                            owner_refs.push_back(cb.ref);
                        }
                    }
                    ImGui::PushID(owner.c_str());
                    if (ImGui::BeginMenu(owner.c_str())) {
                        invoke_ref_list(L, owner_refs, "rom.gui.menu_bar", true);
                        ImGui::EndMenu();
                    }
                    ImGui::PopID();
                }
                ImGui::EndMenu();
            }
            if (!g_tracked_overlay_windows.empty() && ImGui::BeginMenu("Windows")) {
                for (size_t i = 0; i < g_tracked_overlay_windows.size(); ++i) {
                    const std::string& win_name = g_tracked_overlay_windows[i];
                    ImGui::PushID(static_cast<int>(i));
                    if (ImGui::MenuItem(overlay_window_display_label(win_name).c_str())) {
                        g_focus_window_requested = win_name;
                    }
                    ImGui::PopID();
                }
                ImGui::Separator();
                if (ImGui::MenuItem("Arrange Windows")) {
                    g_arrange_windows_requested = true;
                }
                ImGui::EndMenu();
            }
            hooks::draw_theme_menu();
            const float hint_x = ImGui::GetWindowWidth() - 180.0f;
            if (hint_x > ImGui::GetCursorPosX() + 12.0f) {
                ImGui::SameLine(hint_x);
                ImGui::TextDisabled("F1 / Cmd+M: Close");
            }
            ImGui::EndMainMenuBar();
        }
        g_in_overlay_imgui_pass = true;
        invoke_ref_list(L, imgui_refs, "rom.gui.imgui");
        g_in_overlay_imgui_pass = false;
        g_arrange_windows_requested = false;
    }
}

void dispatch_key_event(const std::string& key_name, bool shift, bool ctrl, bool alt, bool cmd) {
    if (key_name.empty()) return;
    std::lock_guard<std::mutex> lock(g_state_mutex);
    g_pending_keys.push_back(PendingKeyEvent{to_upper(key_name), shift, ctrl, alt, cmd});
}

void drain_pending_inputs(lua_State* L) {
    if (!L || !g_lua.has_full_api()) {
        return;
    }

    std::vector<PendingKeyEvent> events;
    std::vector<InputBinding> bindings;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        if (g_pending_keys.empty()) {
            return;
        }
        events.swap(g_pending_keys);
        auto it = g_state_callbacks.find(L);
        if (it != g_state_callbacks.end()) {
            bindings = it->second.key_bindings;
        }
    }

    for (const auto& ev : events) {
        for (const auto& b : bindings) {
            if (b.key_upper.empty() || b.key_upper != ev.key_upper) continue;
            if (b.need_ctrl != ev.ctrl || b.need_alt != ev.alt || b.need_shift != ev.shift || b.need_cmd != ev.cmd) {
                continue;
            }
            const int saved_top = g_lua.gettop(L);
            g_lua.rawgeti(L, LUA_REGISTRYINDEX, b.callback_ref);
            if (g_lua.type(L, -1) == LUA_TFUNCTION) {
                if (lua_pcall(L, 0, 0, 0) != LUA_OK) {
                    const char* err = lua_tostring(L, -1);
                    log_fmt("rom.inputs callback error: %s", err ? err : "<unknown>");
                }
            }
            g_lua.settop(L, saved_top);
        }
    }
}

std::recursive_mutex& lua_vm_mutex() {
    return g_lua_vm_mutex;
}

bool has_sjson_hooks() {
    std::lock_guard<std::mutex> lock(g_state_mutex);
    for (const auto& [state, cb] : g_state_callbacks) {
        (void)state;
        if (!cb.sjson_hooks.empty()) {
            return true;
        }
    }
    return false;
}

bool has_sjson_hook_for_path(const std::string& full_path) {
    const std::string norm = normalize_sjson_path(full_path);
    std::lock_guard<std::mutex> lock(g_state_mutex);
    for (const auto& [state, cb] : g_state_callbacks) {
        (void)state;
        for (const auto& hook : cb.sjson_hooks) {
            if (sjson_path_matches(norm, hook.normalized_filter)) {
                return true;
            }
        }
    }
    return false;
}

bool apply_sjson_hooks(const std::string& full_path, std::string& content, PCallKFn raw_pcallk) {
    std::lock_guard<std::recursive_mutex> vm_lock(g_lua_vm_mutex);
    if (!g_lua.has_full_api()) {
        return false;
    }

    const std::string norm = normalize_sjson_path(full_path);
    std::vector<std::pair<lua_State*, int>> matched;
    {
        std::lock_guard<std::mutex> lock(g_state_mutex);
        for (const auto& [state, cb] : g_state_callbacks) {
            for (const auto& hook : cb.sjson_hooks) {
                if (sjson_path_matches(norm, hook.normalized_filter)) {
                    matched.emplace_back(state, hook.callback_ref);
                }
            }
        }
    }
    if (matched.empty()) {
        return false;
    }

    // Strip UTF-8 BOM if present so hsjson.decode sees clean SJSON input.
    strip_utf8_bom(content);

    const size_t orig_size = content.size();
    bool modified = false;
    size_t ran = 0;

    for (const auto& [L, ref] : matched) {
        const int top = g_lua.gettop(L);
        g_lua.rawgeti(L, LUA_REGISTRYINDEX, ref);
        if (g_lua.type(L, -1) == LUA_TFUNCTION) {
            g_lua.pushlstring(L, full_path.data(), full_path.size());
            g_lua.pushlstring(L, content.data(), content.size());
            const int rc = raw_pcallk ? raw_pcallk(L, 2, 1, 0, 0, nullptr)
                                      : g_lua.pcallk(L, 2, 1, 0, 0, nullptr);
            if (rc == LUA_OK) {
                if (g_lua.type(L, -1) == LUA_TSTRING) {
                    size_t out_len = 0;
                    const char* out_str = g_lua.tolstring(L, -1, &out_len);
                    if (out_str) {
                        content.assign(out_str, out_len);
                        modified = true;
                    }
                }
                ++ran;
            } else {
                const char* err = lua_tostring(L, -1);
                log_fmt("SJSON hook error (%s): %s", full_path.c_str(), err ? err : "<unknown>");
            }
        }
        g_lua.settop(L, top);
    }

    if (modified) {
        log_fmt("Applied %zu SJSON hook(s) to %s (%zu -> %zu bytes)",
                ran, full_path.c_str(), orig_size, content.size());
    }
    return modified;
}

bool resolve_registered_file_path(const char* base_path, const char* path_component, std::string& out_abs_path) {
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    if (!g_pending_audio_bank_path.empty() && path_component) {
        const std::string stem = to_ascii_lower(std::filesystem::path(g_pending_audio_bank_path).stem().string());
        const std::string comp = to_ascii_lower(path_component);
        if (!stem.empty() && comp.find(stem) != std::string::npos) {
            out_abs_path = g_pending_audio_bank_path;
            return true;
        }
    }
    if (!path_component || path_component[0] == '\0') {
        return false;
    }
    const std::string comp_key = normalize_rel_key(path_component);
    if (auto it = g_file_redirects.find(comp_key); it != g_file_redirects.end()) {
        out_abs_path = it->second;
        return true;
    }
    if (base_path && base_path[0] != '\0') {
        std::string combined = normalize_sjson_path(base_path);
        const auto pos = combined.find("/content/");
        if (pos != std::string::npos) {
            std::string rel = normalize_rel_key(combined.substr(pos + 9) + "/" + comp_key);
            if (auto it = g_file_redirects.find(rel); it != g_file_redirects.end()) {
                out_abs_path = it->second;
                return true;
            }
        }
    }
    const auto slash = comp_key.rfind('/');
    const std::string base = (slash != std::string::npos) ? comp_key.substr(slash + 1) : comp_key;
    if (auto it = g_filename_redirects.find(base); it != g_filename_redirects.end()) {
        out_abs_path = it->second;
        return true;
    }
    return false;
}

bool get_package_overrides(uint32_t package_id, std::vector<uint32_t>& out_ids) {
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    auto it = g_package_overrides.find(package_id);
    if (it == g_package_overrides.end()) {
        return false;
    }
    out_ids = it->second;
    return true;
}

void set_pending_audio_bank_path(std::string path) {
    std::lock_guard<std::mutex> lock(g_redirect_mutex);
    g_pending_audio_bank_path = std::move(path);
}

std::vector<std::string> collect_extra_content_dirs(const char* sub_dir) {
    std::vector<std::string> out;
    if (!sub_dir || sub_dir[0] == '\0') {
        return out;
    }
    std::string norm_sub = normalize_slashes(sub_dir);
    while (!norm_sub.empty() && norm_sub.front() == '/') norm_sub.erase(norm_sub.begin());
    while (!norm_sub.empty() && norm_sub.back() == '/') norm_sub.pop_back();
    if (norm_sub.empty()) {
        return out;
    }

    const std::string lower_sub = to_ascii_lower(norm_sub);
    bool is_game_sub = false;
    std::string game_rest;
    if (lower_sub == "game") {
        is_game_sub = true;
    } else if (lower_sub.rfind("game/", 0) == 0) {
        is_game_sub = true;
        game_rest = norm_sub.substr(5);
    }

    const ProfilePaths paths = resolve_profile_paths();
    std::error_code ec;
    if (!std::filesystem::is_directory(paths.plugins_data, ec)) {
        return out;
    }
    for (const auto& entry : std::filesystem::directory_iterator(paths.plugins_data, ec)) {
        if (!entry.is_directory(ec)) continue;
        const auto content_candidate = entry.path() / "Content" / norm_sub;
        if (std::filesystem::is_directory(content_candidate, ec)) {
            out.push_back(content_candidate.string());
        }
        if (is_game_sub) {
            const auto sjson_candidate = game_rest.empty()
                                             ? (entry.path() / "Hell2Modding-SJSON")
                                             : (entry.path() / "Hell2Modding-SJSON" / game_rest);
            if (std::filesystem::is_directory(sjson_candidate, ec)) {
                out.push_back(sjson_candidate.string());
            }
        }
    }
    return out;
}

void register_directory_files(const char* sub_dir, const std::string& abs_dir) {
    if (!sub_dir || sub_dir[0] == '\0' || abs_dir.empty()) {
        return;
    }
    std::string norm_sub = normalize_slashes(sub_dir);
    while (!norm_sub.empty() && norm_sub.front() == '/') norm_sub.erase(norm_sub.begin());
    while (!norm_sub.empty() && norm_sub.back() == '/') norm_sub.pop_back();

    static const std::filesystem::path vanilla_content = resolve_content_dir();
    std::error_code ec;
    for (const auto& entry : std::filesystem::directory_iterator(abs_dir, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        const std::string fname = entry.path().filename().string();
        if (fname.empty() || fname[0] == '.') continue;
        const std::string rel = norm_sub.empty() ? fname : (norm_sub + "/" + fname);
        if (!vanilla_content.empty() && std::filesystem::is_regular_file(vanilla_content / rel, ec)) {
            continue;
        }
        register_redirect_entry(rel, entry.path().string());
    }
}

}  // namespace hell2modding::rom
