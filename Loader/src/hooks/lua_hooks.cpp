#include "lua_hooks.hpp"

#include "dobby.h"
#include "engine_buffers.hpp"
#include "lovely_lib.h"
#include "lua_api.hpp"
#include "metal_hooks.hpp"
#include "../logging.hpp"
#include "../mach_o/macho_scanner.hpp"
#include "../rom/rom_env.hpp"

#include <algorithm>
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
using FsAppendPathComponentFn = void (*)(const char* basePath, const char* pathComponent, char* output);
using FsGetFilesWithExtensionFn = void (*)(uint32_t resourceDir, const char* subDir, const char* extension, void* outFiles);
using LoadPackageFn = void (*)(void* self, uint32_t packageId, uint8_t group);
using LuaAllocFn = void* (*)(void* ud, void* ptr, size_t osize, size_t nsize);
using NewStateFn = lua_State* (*)(LuaAllocFn f, void* ud);
using StringInternFn = uint32_t (*)(const char* input, size_t len);
using HashLookupFn = uint32_t (*)(const char* input, size_t len);
using SggHashFn = uint64_t (*)(const char* input, size_t len);
using TextCopyFn = char* (*)(const char* src, size_t len);
using FmodCleanupTrackFn = int (*)(void* track_node, void* playback_sys);
using AudioManagerInitFn = void (*)(uint64_t a0, uint64_t a1, uint64_t a2);

LoadBufferXFn g_orig_loadbufferx = nullptr;
CloseFn g_orig_close = nullptr;
GcFn g_orig_gc = nullptr;
PCallKFn g_orig_pcallk = nullptr;
FileStreamOpenFn g_orig_file_stream_open = nullptr;
FsAppendPathComponentFn g_orig_fs_append_path = nullptr;
FsGetFilesWithExtensionFn g_orig_fs_get_files_with_ext = nullptr;
LoadPackageFn g_orig_load_package = nullptr;
NewStateFn g_orig_newstate = nullptr;
StringInternFn g_orig_string_intern = nullptr;
HashLookupFn g_orig_hash_lookup = nullptr;
TextCopyFn g_orig_copy_strings_buf = nullptr;
TextCopyFn g_orig_cleanup_verbatim = nullptr;
FmodCleanupTrackFn g_orig_fmod_cleanup_track = nullptr;
AudioManagerInitFn g_orig_audio_manager_init = nullptr;
int32_t* g_audio_memory_pool_size = nullptr;
SggHashFn g_sgg_hash_fn = nullptr;
uint32_t* g_sgg_buf_len = nullptr;
uint32_t* g_sgg_item_count = nullptr;
uint8_t* g_sgg_using_temp_buf = nullptr;
uint64_t* g_sgg_strings_buf_len = nullptr;
uint64_t* g_sgg_temp_strings_buf_len = nullptr;
ExtendedHashGuidTable g_hash_guid_table;
ExtendedTextBuffers g_text_buffers;
std::atomic<const void*> g_file_stream_io_vtable{nullptr};
LovelyPatcher* g_patcher = nullptr;

thread_local bool g_capture_vanilla_enum_dir = false;
thread_local std::string g_captured_vanilla_enum_dir;
thread_local std::string g_fs_enum_override_dir;
thread_local bool g_in_fs_enum_loop = false;
std::mutex g_logged_dirs_mutex;
std::unordered_set<std::string> g_logged_extra_dirs;

void* system_lua_alloc(void* /*ud*/, void* ptr, size_t /*osize*/, size_t nsize) {
    if (nsize == 0) {
        std::free(ptr);
        return nullptr;
    }
    return std::realloc(ptr, nsize);
}

lua_State* hook_lua_newstate(LuaAllocFn /*f*/, void* /*ud*/) {
    return g_orig_newstate ? g_orig_newstate(system_lua_alloc, nullptr) : nullptr;
}

uint32_t hook_HashGuid_StringIntern(const char* input, size_t len) {
    return g_hash_guid_table.intern(input, len, g_sgg_hash_fn, g_sgg_buf_len, g_sgg_item_count);
}

uint32_t hook_HashGuid_Lookup(const char* input, size_t len) {
    return g_hash_guid_table.lookup(input, len, g_sgg_hash_fn);
}

uint64_t& active_text_cursor(bool& use_temp) {
    use_temp = g_sgg_using_temp_buf && (*g_sgg_using_temp_buf != 0);
    return use_temp ? *g_sgg_temp_strings_buf_len : *g_sgg_strings_buf_len;
}

char* hook_CopyToStringsBuffer(const char* src, size_t len) {
    bool use_temp = false;
    uint64_t& cursor = active_text_cursor(use_temp);
    return g_text_buffers.copy_string(src, len, use_temp, cursor);
}

char* hook_CleanupAndCopyVerbatimString(const char* src, size_t len) {
    bool use_temp = false;
    uint64_t& cursor = active_text_cursor(use_temp);
    return g_text_buffers.cleanup_and_copy_verbatim(src, len, use_temp, cursor);
}

void install_engine_buffer_hooks() {
    auto* string_intern = macho::resolve_local_symbol("__ZN3sgg8HashGuid12StringInternEPKcm");
    auto* hash_lookup = macho::resolve_local_symbol("__ZN3sgg8HashGuid6LookupEPKcm");
    auto* sgg_hash = reinterpret_cast<SggHashFn>(macho::resolve_local_symbol("__ZN3sggL4HashEPKcm"));
    auto** g_string_buf = reinterpret_cast<char**>(macho::resolve_local_symbol("__ZN3sgg8HashGuid13gStringBufferE"));
    auto* s_initialized = reinterpret_cast<uint8_t*>(macho::resolve_local_symbol("__ZN3sggL12sInitializedE"));
    auto* s_indices = reinterpret_cast<const uint32_t*>(macho::resolve_local_symbol("__ZN3sggL8sIndicesE"));
    auto* s_hashes = reinterpret_cast<const uint64_t*>(macho::resolve_local_symbol("__ZN3sggL7sHashesE"));
    auto* s_buf_len = reinterpret_cast<uint32_t*>(macho::resolve_local_symbol("__ZN3sggL10sBufferLenE"));
    auto* s_item_count = reinterpret_cast<uint32_t*>(macho::resolve_local_symbol("__ZN3sggL10sItemCountE"));

    if (!g_orig_string_intern && string_intern && hash_lookup && sgg_hash && g_string_buf &&
        s_initialized && s_indices && s_hashes && s_buf_len && s_item_count) {
        g_sgg_hash_fn = sgg_hash;
        g_sgg_buf_len = s_buf_len;
        g_sgg_item_count = s_item_count;

        g_hash_guid_table.init();
        uint32_t migrated = 0;
        if (*s_initialized != 0) {
            migrated = g_hash_guid_table.migrate_vanilla(*g_string_buf, *s_buf_len, s_indices, s_hashes, *s_item_count);
            *g_string_buf = g_hash_guid_table.data();
        } else {
            *s_initialized = 1;
            *g_string_buf = g_hash_guid_table.data();
            *s_buf_len = 0;
            *s_item_count = 0;
            g_hash_guid_table.intern("", 0, g_sgg_hash_fn, g_sgg_buf_len, g_sgg_item_count);
        }

        const int si_rc = DobbyHook(
            string_intern,
            reinterpret_cast<void*>(hook_HashGuid_StringIntern),
            reinterpret_cast<void**>(&g_orig_string_intern)
        );
        const int lk_rc = DobbyHook(
            hash_lookup,
            reinterpret_cast<void*>(hook_HashGuid_Lookup),
            reinterpret_cast<void**>(&g_orig_hash_lookup)
        );
        if (si_rc == 0 && lk_rc == 0) {
            log_fmt("Hooked sgg::HashGuid (capacity=%u, buffer=64MB, migrated=%u)",
                    ExtendedHashGuidTable::kCapacity, migrated);
        } else {
            log_fmt("warning: DobbyHook(HashGuid) failed (si=%d, lk=%d)", si_rc, lk_rc);
        }
    }

    auto* copy_strings = macho::resolve_local_symbol("__ZN3sggL19CopyToStringsBufferEPKcm");
    auto* cleanup_verbatim = macho::resolve_local_symbol("__ZN3sggL28CleanupAndCopyVerbatimStringEPKcm");
    auto* using_temp = reinterpret_cast<uint8_t*>(macho::resolve_local_symbol("__ZN3sgg16sUsingTempBufferE"));
    auto* strings_len = reinterpret_cast<uint64_t*>(macho::resolve_local_symbol("__ZN3sggL17sStringsBufferLenE"));
    auto* temp_len = reinterpret_cast<uint64_t*>(macho::resolve_local_symbol("__ZN3sggL21sTempStringsBufferLenE"));

    if (!g_orig_copy_strings_buf && copy_strings && cleanup_verbatim &&
        using_temp && strings_len && temp_len) {
        g_sgg_using_temp_buf = using_temp;
        g_sgg_strings_buf_len = strings_len;
        g_sgg_temp_strings_buf_len = temp_len;

        g_text_buffers.init();
        const int cp_rc = DobbyHook(
            copy_strings,
            reinterpret_cast<void*>(hook_CopyToStringsBuffer),
            reinterpret_cast<void**>(&g_orig_copy_strings_buf)
        );
        const int cl_rc = DobbyHook(
            cleanup_verbatim,
            reinterpret_cast<void*>(hook_CleanupAndCopyVerbatimString),
            reinterpret_cast<void**>(&g_orig_cleanup_verbatim)
        );
        if (cp_rc == 0 && cl_rc == 0) {
            log_fmt("Hooked TextData string buffers (main=56MB, temp=2MB)");
        } else {
            log_fmt("warning: DobbyHook(TextData) failed (cp=%d, cl=%d)", cp_rc, cl_rc);
        }
    }
}

int hook_fmod_cleanup_track(void* track_node, void* playback_sys) {
    if (!track_node) {
        return 0;  // FMOD_OK: guard NULL+0x50 dereference during EventInstance rollback
    }
    return g_orig_fmod_cleanup_track ? g_orig_fmod_cleanup_track(track_node, playback_sys) : 0;
}

void hook_AudioManager_Initialize(uint64_t a0, uint64_t a1, uint64_t a2) {
    if (g_audio_memory_pool_size && *g_audio_memory_pool_size > 0) {
        const int32_t prev = *g_audio_memory_pool_size;
        *g_audio_memory_pool_size = 0;
        log_fmt("AudioManager::Initialize: disabled fixed FMOD pool (%d bytes / %d MB) -> system allocator",
                prev, prev / (1024 * 1024));
    }
    if (g_orig_audio_manager_init) {
        g_orig_audio_manager_init(a0, a1, a2);
    }
}

void install_fmod_crash_guard() {
    if (!g_orig_audio_manager_init) {
        auto* audio_init = macho::resolve_local_symbol(
            "__ZN3sgg12AudioManager10InitializeE17ResourceDirectoryS1_b");
        auto* pool_size = reinterpret_cast<int32_t*>(
            macho::resolve_local_symbol("__ZN3sgg12AudioManager15sMemoryPoolSizeE"));
        if (audio_init && pool_size) {
            g_audio_memory_pool_size = pool_size;
            const int init_rc = DobbyHook(
                audio_init,
                reinterpret_cast<void*>(hook_AudioManager_Initialize),
                reinterpret_cast<void**>(&g_orig_audio_manager_init)
            );
            if (init_rc == 0 && g_orig_audio_manager_init) {
                log_fmt("Hooked AudioManager::Initialize=%p (FMOD system allocator)", audio_init);
            } else {
                log_fmt("warning: DobbyHook(AudioManager::Initialize) failed (rc=%d)", init_rc);
            }
        } else {
            log_fmt("warning: AudioManager::Initialize or sMemoryPoolSize symbol not found");
        }
    }

    if (g_orig_fmod_cleanup_track) {
        return;
    }
    const auto fmod_img = macho::get_image_info_by_suffix("libfmodstudio.dylib");
    if (!fmod_img.text_start || fmod_img.text_size == 0) {
        log_fmt("warning: libfmodstudio.dylib image not found; FMOD cleanup guard skipped");
        return;
    }
    constexpr std::string_view kTrackCleanupSig =
        "f6 57 bd a9 f4 4f 01 a9 fd 7b 02 a9 fd 83 00 91 "
        "f4 03 01 aa f3 03 00 aa 15 40 01 91 a8 02 40 f9 "
        "1f 01 15 eb 60 01 00 54";
    const uint8_t* match = macho::find_pattern(fmod_img.text_start, fmod_img.text_size, kTrackCleanupSig);
    if (!match) {
        log_fmt("warning: libfmodstudio.dylib cleanup track pattern not found");
        return;
    }
    const int rc = DobbyHook(
        const_cast<uint8_t*>(match),
        reinterpret_cast<void*>(hook_fmod_cleanup_track),
        reinterpret_cast<void**>(&g_orig_fmod_cleanup_track)
    );
    if (rc == 0 && g_orig_fmod_cleanup_track) {
        log_fmt("Hooked libfmodstudio.dylib cleanup track guard=%p", match);
    } else {
        log_fmt("warning: DobbyHook(libfmodstudio cleanup track) failed (rc=%d)", rc);
    }
}

void hook_fsAppendPathComponent(const char* basePath, const char* pathComponent, char* output) {
    if (g_capture_vanilla_enum_dir) {
        g_capture_vanilla_enum_dir = false;
        g_in_fs_enum_loop = true;
        if (g_orig_fs_append_path) {
            g_orig_fs_append_path(basePath, pathComponent, output);
        }
        g_captured_vanilla_enum_dir = output ? output : "";
        return;
    }
    if (output && !g_fs_enum_override_dir.empty()) {
        std::snprintf(output, 512, "%s", g_fs_enum_override_dir.c_str());
        g_fs_enum_override_dir.clear();
        g_in_fs_enum_loop = true;
        return;
    }
    if (g_in_fs_enum_loop) {
        if (g_orig_fs_append_path) {
            g_orig_fs_append_path(basePath, pathComponent, output);
        }
        return;
    }
    std::string redirected;
    if (output && rom::resolve_registered_file_path(basePath, pathComponent, redirected)) {
        std::snprintf(output, 512, "%s", redirected.c_str());
        return;
    }
    if (g_orig_fs_append_path) {
        g_orig_fs_append_path(basePath, pathComponent, output);
    }
}

void hook_fsGetFilesWithExtension(uint32_t resourceDir, const char* subDir, const char* extension, void* outFiles) {
    if (!g_orig_fs_get_files_with_ext) {
        return;
    }

    thread_local bool in_extra_enum = false;
    if (in_extra_enum) {
        g_orig_fs_get_files_with_ext(resourceDir, subDir, extension, outFiles);
        return;
    }

    in_extra_enum = true;
    struct Guard {
        bool& flag;
        ~Guard() {
            flag = false;
            g_capture_vanilla_enum_dir = false;
            g_captured_vanilla_enum_dir.clear();
            g_fs_enum_override_dir.clear();
            g_in_fs_enum_loop = false;
        }
    } guard{in_extra_enum};

    g_capture_vanilla_enum_dir = true;
    g_captured_vanilla_enum_dir.clear();
    g_in_fs_enum_loop = false;
    g_orig_fs_get_files_with_ext(resourceDir, subDir, extension, outFiles);
    g_capture_vanilla_enum_dir = false;
    g_in_fs_enum_loop = false;

    if (g_captured_vanilla_enum_dir.empty()) {
        return;
    }

    std::string norm = g_captured_vanilla_enum_dir;
    std::replace(norm.begin(), norm.end(), '\\', '/');
    std::string lower;
    lower.reserve(norm.size());
    for (unsigned char ch : norm) {
        lower.push_back(static_cast<char>(std::tolower(ch)));
    }
    const auto pos = lower.find("/content/");
    if (pos == std::string::npos) {
        return;
    }
    std::string content_rel_sub = norm.substr(pos + 9);
    while (!content_rel_sub.empty() && content_rel_sub.front() == '/') {
        content_rel_sub.erase(content_rel_sub.begin());
    }
    while (!content_rel_sub.empty() && content_rel_sub.back() == '/') {
        content_rel_sub.pop_back();
    }
    if (content_rel_sub.empty()) {
        return;
    }

    const auto extra_dirs = rom::collect_extra_content_dirs(content_rel_sub.c_str());
    for (const auto& extra_dir : extra_dirs) {
        {
            std::lock_guard<std::mutex> lock(g_logged_dirs_mutex);
            if (g_logged_extra_dirs.insert(content_rel_sub + "|" + extra_dir).second) {
                log_fmt("Mounted extra content dir: %s -> %s",
                        content_rel_sub.c_str(), extra_dir.c_str());
            }
        }
        rom::register_directory_files(content_rel_sub.c_str(), extra_dir);
        g_fs_enum_override_dir = extra_dir;
        g_in_fs_enum_loop = false;
        g_orig_fs_get_files_with_ext(resourceDir, subDir, extension, outFiles);
        g_fs_enum_override_dir.clear();
        g_in_fs_enum_loop = false;
    }
}

void hook_LoadPackage(void* self, uint32_t packageId, uint8_t group) {
    std::vector<uint32_t> overrides;
    if (g_orig_load_package && rom::get_package_overrides(packageId, overrides)) {
        for (uint32_t ov : overrides) {
            g_orig_load_package(self, ov, group);
        }
        return;
    }
    if (g_orig_load_package) {
        g_orig_load_package(self, packageId, group);
    }
}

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

    if (!g_orig_newstate) {
        if (void* ns_sym = macho::resolve_symbol("lua_newstate")) {
            const int ns_rc = DobbyHook(
                ns_sym,
                reinterpret_cast<void*>(hook_lua_newstate),
                reinterpret_cast<void**>(&g_orig_newstate)
            );
            if (ns_rc == 0 && g_orig_newstate) {
                log_fmt("Hooked lua_newstate=%p (system allocator)", ns_sym);
            }
        }
    }

    if (!g_orig_fs_append_path) {
        if (void* fs_append = macho::resolve_local_symbol("_fsAppendPathComponent")) {
            const int append_rc = DobbyHook(
                fs_append,
                reinterpret_cast<void*>(hook_fsAppendPathComponent),
                reinterpret_cast<void**>(&g_orig_fs_append_path)
            );
            if (append_rc == 0 && g_orig_fs_append_path) {
                log_fmt("Hooked fsAppendPathComponent=%p", fs_append);
            }
        }
    }

    if (!g_orig_fs_get_files_with_ext) {
        if (void* fs_enum = macho::resolve_local_symbol(
                "__Z23fsGetFilesWithExtension17ResourceDirectoryPKcS1_RN5eastl6vectorINS2_12basic_stringIcNS2_15allocator_forgeEEES5_EE")) {
            const int enum_rc = DobbyHook(
                fs_enum,
                reinterpret_cast<void*>(hook_fsGetFilesWithExtension),
                reinterpret_cast<void**>(&g_orig_fs_get_files_with_ext)
            );
            if (enum_rc == 0 && g_orig_fs_get_files_with_ext) {
                log_fmt("Hooked fsGetFilesWithExtension=%p", fs_enum);
            }
        }
    }

    if (!g_orig_load_package) {
        if (void* load_pkg = macho::resolve_local_symbol(
                "__ZN3sgg16GameAssetManager11LoadPackageENS_8HashGuidENS_12PackageGroupE")) {
            const int pkg_rc = DobbyHook(
                load_pkg,
                reinterpret_cast<void*>(hook_LoadPackage),
                reinterpret_cast<void**>(&g_orig_load_package)
            );
            if (pkg_rc == 0 && g_orig_load_package) {
                log_fmt("Hooked GameAssetManager::LoadPackage=%p", load_pkg);
            }
        }
    }

    install_engine_buffer_hooks();
    install_fmod_crash_guard();

    return true;
}

}  // namespace hell2modding::hooks
