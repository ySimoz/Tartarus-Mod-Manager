#include "lua_hooks.hpp"

#include "dobby.h"
#include "lovely_lib.h"
#include "lua_api.hpp"
#include "metal_hooks.hpp"
#include "../logging.hpp"
#include "../mach_o/macho_scanner.hpp"
#include "../rom/rom_env.hpp"

#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <limits.h>
#include <mutex>
#include <string>
#include <string_view>
#include <unordered_set>
#include <vector>

namespace hell2modding::hooks {
namespace {

using namespace hell2modding::lua;

using LoadBufferXFn = int (*)(lua_State* L, const char* buff, size_t sz, const char* name, const char* mode);
using CloseFn = void (*)(lua_State* L);
using GcFn = int (*)(lua_State* L, int what, int data);
using PCallKFn = int (*)(lua_State* L, int nargs, int nresults, int errfunc, int ctx, lua_CFunction k);

struct ForgeFileStream {
    const void* pIO;
    FILE* pFile;
    uint64_t reserved0;
    uint64_t reserved1;
    int64_t mSize;
    uint32_t mMode;
    uint32_t pad;
};
using FileStreamOpenFn = bool (*)(void* pIO, uint32_t resourceDir, const char* fileName, uint32_t mode, ForgeFileStream* pOut);

LoadBufferXFn g_orig_loadbufferx = nullptr;
CloseFn g_orig_close = nullptr;
GcFn g_orig_gc = nullptr;
PCallKFn g_orig_pcallk = nullptr;
FileStreamOpenFn g_orig_file_stream_open = nullptr;
std::atomic<const void*> g_file_stream_io_vtable{nullptr};
LovelyPatcher* g_patcher = nullptr;

bool ends_with_ci(const char* str, const char* suffix) {
    if (!str || !suffix) return false;
    const size_t len = std::strlen(str);
    const size_t slen = std::strlen(suffix);
    if (len < slen) return false;
    const char* tail = str + (len - slen);
    for (size_t i = 0; i < slen; ++i) {
        if (std::tolower(static_cast<unsigned char>(tail[i])) !=
            std::tolower(static_cast<unsigned char>(suffix[i]))) {
            return false;
        }
    }
    return true;
}

bool hook_FileStreamOpen(void* pIO, uint32_t resourceDir, const char* fileName, uint32_t mode, ForgeFileStream* pOut) {
    thread_local bool in_sjson_open = false;
    const bool is_read = (mode & 1u) != 0;
    const void* cached_vtable = g_file_stream_io_vtable.load(std::memory_order_acquire);

    bool ok = false;
    if (fileName && fileName[0] == '/' && is_read && pOut && cached_vtable) {
        std::string norm_path;
        norm_path.reserve(std::strlen(fileName));
        bool prev_slash = false;
        for (const char* p = fileName; *p != '\0'; ++p) {
            const char ch = (*p == '\\') ? '/' : *p;
            if (ch == '/') {
                if (!prev_slash) {
                    norm_path.push_back('/');
                    prev_slash = true;
                }
            } else {
                norm_path.push_back(ch);
                prev_slash = false;
            }
        }
        if (FILE* fp = std::fopen(norm_path.c_str(), "rb")) {
            std::fseek(fp, 0, SEEK_END);
            const long sz = std::ftell(fp);
            std::rewind(fp);
            pOut->pIO = cached_vtable;
            pOut->pFile = fp;
            pOut->reserved0 = 0;
            pOut->reserved1 = 0;
            pOut->mSize = sz >= 0 ? static_cast<int64_t>(sz) : -1;
            pOut->mMode = mode;
            ok = true;
            if (ends_with_ci(norm_path.c_str(), ".pkg") || ends_with_ci(norm_path.c_str(), ".pkg_manifest")) {
                log_fmt("Opened mod asset package: %s (%lld bytes)",
                        norm_path.c_str(), static_cast<long long>(pOut->mSize));
            }
        }
    }

    if (!ok) {
        ok = g_orig_file_stream_open(pIO, resourceDir, fileName, mode, pOut);
        if (ok && pOut && pOut->pIO && !cached_vtable) {
            g_file_stream_io_vtable.store(pOut->pIO, std::memory_order_release);
        }
    }

    if (in_sjson_open || !ok || !pOut || !pOut->pFile || !fileName ||
        !is_read || !ends_with_ci(fileName, ".sjson") || !rom::has_sjson_hooks()) {
        return ok;
    }

    in_sjson_open = true;
    struct Guard {
        bool& flag;
        ~Guard() { flag = false; }
    } reset{in_sjson_open};

    char full_path_buf[PATH_MAX] = {};
    const std::string full_path =
        (fcntl(::fileno(pOut->pFile), F_GETPATH, full_path_buf) == 0 && full_path_buf[0] != '\0')
            ? std::string(full_path_buf)
            : std::string(fileName);

    if (!rom::has_sjson_hook_for_path(full_path)) {
        return true;
    }

    std::rewind(pOut->pFile);
    std::string content;
    if (pOut->mSize > 0) {
        content.reserve(static_cast<size_t>(pOut->mSize));
    }
    char chunk[16384];
    for (;;) {
        const size_t n = std::fread(chunk, 1, sizeof(chunk), pOut->pFile);
        if (n > 0) {
            content.append(chunk, n);
        }
        if (n < sizeof(chunk)) {
            break;
        }
    }

    if (rom::apply_sjson_hooks(full_path, content, g_orig_pcallk)) {
        FILE* tmp = std::tmpfile();
        if (tmp && (content.empty() || std::fwrite(content.data(), 1, content.size(), tmp) == content.size())) {
            std::rewind(tmp);
            std::fclose(pOut->pFile);
            pOut->pFile = tmp;
            pOut->mSize = static_cast<int64_t>(content.size());
            return true;
        }
        if (tmp) {
            std::fclose(tmp);
        }
    }

    std::rewind(pOut->pFile);
    return true;
}

std::mutex g_states_mutex;
std::unordered_set<lua_State*> g_initialized_states;
std::atomic<int> g_logged_chunks{0};

thread_local int g_pcall_depth = 0;
thread_local bool g_in_overlay_tick = false;
thread_local std::chrono::steady_clock::time_point g_last_overlay_tick{};
thread_local bool g_has_overlay_tick = false;

bool is_state_initialized(lua_State* L) {
    std::lock_guard<std::mutex> lock(g_states_mutex);
    return g_initialized_states.contains(L);
}

void maybe_tick_overlay(lua_State* L, bool force = false) {
    if (!L || g_in_overlay_tick || !g_lua.has_full_api() || !is_state_initialized(L)) {
        return;
    }
    const auto now = std::chrono::steady_clock::now();
    if (!force && g_has_overlay_tick &&
        std::chrono::duration_cast<std::chrono::milliseconds>(now - g_last_overlay_tick).count() < 15) {
        return;
    }
    g_last_overlay_tick = now;
    g_has_overlay_tick = true;
    g_in_overlay_tick = true;
    struct Guard {
        bool& flag;
        ~Guard() { flag = false; }
    } reset{g_in_overlay_tick};
    tick_overlay_on_lua_thread(L);
}

bool is_script_chunk(const char* name, const char* buff, size_t sz) {
    if (!name || name[0] == '\0' || !buff || sz == 0) {
        return false;
    }
    if (static_cast<unsigned char>(buff[0]) == 0x1b || name[0] == '=') {
        return false;
    }
    std::string_view sv(name);
    if (sv == "chunk" || sv.size() >= 260) {
        return false;
    }
    if (sv.find_first_of("\r\n ") != std::string_view::npos) {
        return false;
    }
    return true;
}

std::string canonical_script_name(const char* name) {
    std::string out = name ? name : "";
    if (!out.empty() && out.front() == '@') {
        out.erase(out.begin());
    }
    for (char& ch : out) {
        if (ch == '\\') ch = '/';
    }
    if (out.size() < 4 || out.compare(out.size() - 4, 4, ".lua") != 0) {
        out += ".lua";
    }
    return out;
}

bool has_post_callbacks(lua_State* L) {
    if (!g_lua.has_full_api()) return false;
    g_lua.getglobal(L, "rom");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 1);
        return false;
    }
    g_lua.getfield(L, -1, "on_import");
    if (g_lua.type(L, -1) != LUA_TTABLE) {
        lua_pop(L, 2);
        return false;
    }
    g_lua.getfield(L, -1, "_post");
    const size_t len = g_lua.type(L, -1) == LUA_TTABLE ? g_lua.rawlen(L, -1) : 0;
    lua_pop(L, 3);
    return len > 0;
}

int post_import_wrapper(lua_State* L) {
    // Upvalues: 1 = compiled chunk function, 2 = chunk name string.
    const int n_args = g_lua.gettop(L);
    g_lua.pushvalue(L, lua_upvalueindex(1));
    for (int i = 1; i <= n_args; ++i) {
        g_lua.pushvalue(L, i);
    }

    const int before_call = g_lua.gettop(L) - n_args - 1;
    const int rc = lua_pcall(L, n_args, LUA_MULTRET, 0);
    if (rc != LUA_OK) {
        const char* err = lua_tostring(L, -1);
        const char* cname = lua_tostring(L, lua_upvalueindex(2));
        log_fmt("Script execution error (%s): %s", cname ? cname : "<chunk>", err ? err : "<unknown>");
        return 1;
    }

    const int n_results = g_lua.gettop(L) - before_call;
    if (const char* cname = lua_tostring(L, lua_upvalueindex(2))) {
        rom::invoke_import_callbacks(L, "_post", cname);
    }
    return n_results;
}

void ensure_state_initialized(lua_State* L) {
    {
        std::lock_guard<std::mutex> lock(g_states_mutex);
        if (g_initialized_states.contains(L)) {
            return;
        }
        g_initialized_states.insert(L);
    }
    rom::init_rom_for_state(L);
    rom::load_plugins_for_state(L, g_orig_loadbufferx);
}

int hook_luaL_loadbufferx(lua_State* L, const char* buff, size_t sz, const char* name, const char* mode) {
    thread_local bool in_hook = false;
    if (in_hook) {
        return g_orig_loadbufferx(L, buff, sz, name, mode);
    }
    in_hook = true;

    struct Guard {
        bool& flag;
        ~Guard() { flag = false; }
    } reset{in_hook};

    std::lock_guard<std::recursive_mutex> vm_lock(rom::lua_vm_mutex());

    const bool is_script = is_script_chunk(name, buff, sz);
    std::string canonical_name;
    if (is_script) {
        canonical_name = canonical_script_name(name);
        if (g_logged_chunks.fetch_add(1, std::memory_order_relaxed) < 10) {
            log_fmt("Intercepted script: state=%p name='%s' canonical='%s' size=%zu",
                    static_cast<void*>(L), name, canonical_name.c_str(), sz);
        }
        if (g_lua.has_full_api()) {
            ensure_state_initialized(L);
        }
    }

    char* patched_buf = nullptr;
    size_t patched_len = 0;
    int load_rc = 0;

    const char* patch_target = is_script ? canonical_name.c_str() : name;
    if (g_patcher && patch_target && buff &&
        lovely_apply_patches(g_patcher, patch_target, buff, sz, &patched_buf, &patched_len) == 1 &&
        patched_buf) {
        log_fmt("Applied lovely patches to %s (%zu -> %zu bytes)", patch_target, sz, patched_len);
        load_rc = g_orig_loadbufferx(L, patched_buf, patched_len, name, mode);
        lovely_free_buffer(patched_buf, patched_len);
    } else {
        load_rc = g_orig_loadbufferx(L, buff, sz, name, mode);
    }

    if (load_rc == LUA_OK && is_script && g_lua.has_full_api()) {
        rom::invoke_import_callbacks(L, "_pre", canonical_name.c_str());

        if (has_post_callbacks(L) && g_lua.type(L, -1) == LUA_TFUNCTION) {
            // Wrap compiled chunk so post-import callbacks fire right after the script runs.
            g_lua.pushstring(L, canonical_name.c_str());
            g_lua.pushcclosure(L, post_import_wrapper, 2);
        }
    }

    return load_rc;
}

int hook_lua_gc(lua_State* L, int what, int data) {
    std::lock_guard<std::recursive_mutex> vm_lock(rom::lua_vm_mutex());
    if (g_pcall_depth == 0) {
        maybe_tick_overlay(L, false);
    }
    return g_orig_gc ? g_orig_gc(L, what, data) : 0;
}

int hook_lua_pcallk(lua_State* L, int nargs, int nresults, int errfunc, int ctx, lua_CFunction k) {
    std::lock_guard<std::recursive_mutex> vm_lock(rom::lua_vm_mutex());
    if (g_in_overlay_tick) {
        return g_orig_pcallk(L, nargs, nresults, errfunc, ctx, k);
    }
    if (g_pcall_depth == 0) {
        maybe_tick_overlay(L, false);
    }
    ++g_pcall_depth;
    struct DepthGuard {
        int& d;
        ~DepthGuard() { --d; }
    } guard{g_pcall_depth};
    return g_orig_pcallk(L, nargs, nresults, errfunc, ctx, k);
}

void hook_lua_close(lua_State* L) {
    std::lock_guard<std::recursive_mutex> vm_lock(rom::lua_vm_mutex());
    {
        std::lock_guard<std::mutex> lock(g_states_mutex);
        g_initialized_states.erase(L);
    }
    rom::cleanup_state(L);
    if (g_orig_close) {
        g_orig_close(L);
    }
}

}  // namespace

bool install_lua_hooks() {
    if (!load_lua_api()) {
        log_fmt("Lua symbols not exported by host image; skipping Lua hooks");
        return false;
    }

    const auto paths = rom::resolve_profile_paths();
    g_patcher = lovely_init(paths.plugins.c_str());
    log_fmt("lovely-lib initialized from %s (%zu patch rule(s))",
            paths.plugins.c_str(),
            lovely_patch_count(g_patcher));

    const int hook_rc = DobbyHook(
        reinterpret_cast<void*>(g_lua.loadbufferx),
        reinterpret_cast<void*>(hook_luaL_loadbufferx),
        reinterpret_cast<void**>(&g_orig_loadbufferx)
    );
    if (hook_rc != 0 || !g_orig_loadbufferx) {
        log_fmt("error: DobbyHook(luaL_loadbufferx) failed (rc=%d)", hook_rc);
        return false;
    }
    log_fmt("Hooked luaL_loadbufferx=%p (trampoline=%p)",
            reinterpret_cast<void*>(g_lua.loadbufferx),
            reinterpret_cast<void*>(g_orig_loadbufferx));

    if (g_lua.close) {
        const int close_rc = DobbyHook(
            reinterpret_cast<void*>(g_lua.close),
            reinterpret_cast<void*>(hook_lua_close),
            reinterpret_cast<void**>(&g_orig_close)
        );
        if (close_rc == 0) {
            log_fmt("Hooked lua_close=%p", reinterpret_cast<void*>(g_lua.close));
        } else {
            log_fmt("warning: DobbyHook(lua_close) failed (rc=%d)", close_rc);
        }
    }

    if (g_lua.gc) {
        const int gc_rc = DobbyHook(
            reinterpret_cast<void*>(g_lua.gc),
            reinterpret_cast<void*>(hook_lua_gc),
            reinterpret_cast<void**>(&g_orig_gc)
        );
        if (gc_rc == 0) {
            log_fmt("Hooked lua_gc=%p", reinterpret_cast<void*>(g_lua.gc));
        }
    }

    if (g_lua.pcallk) {
        const int pcall_rc = DobbyHook(
            reinterpret_cast<void*>(g_lua.pcallk),
            reinterpret_cast<void*>(hook_lua_pcallk),
            reinterpret_cast<void**>(&g_orig_pcallk)
        );
        if (pcall_rc == 0) {
            log_fmt("Hooked lua_pcallk=%p", reinterpret_cast<void*>(g_lua.pcallk));
        }
    }

    if (void* fs_open = macho::resolve_local_symbol(
            "__ZL14FileStreamOpenP11IFileSystem17ResourceDirectoryPKc8FileModeP10FileStream")) {
        const int fs_rc = DobbyHook(
            fs_open,
            reinterpret_cast<void*>(hook_FileStreamOpen),
            reinterpret_cast<void**>(&g_orig_file_stream_open)
        );
        if (fs_rc == 0 && g_orig_file_stream_open) {
            log_fmt("Hooked FileStreamOpen=%p", fs_open);
        } else {
            log_fmt("warning: DobbyHook(FileStreamOpen) failed (rc=%d)", fs_rc);
        }
    } else {
        log_fmt("FileStreamOpen local symbol not present; SJSON C++ hook skipped");
    }

    return true;
}

}  // namespace hell2modding::hooks
