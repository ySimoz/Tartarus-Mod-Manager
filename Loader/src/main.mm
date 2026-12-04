#import <Foundation/Foundation.h>
#include <os/log.h>

#include "hooks/lua_hooks.hpp"
#include "hooks/metal_hooks.hpp"
#include "logging.hpp"
#include "mach_o/macho_scanner.hpp"

#include <array>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <exception>
#include <mutex>
#include <string>

namespace hell2modding {
namespace {

std::mutex g_log_mutex;
FILE* g_log_file = nullptr;

std::string resolve_log_path() {
    if (const char* custom = std::getenv("HELL2MODDING_LOG_FILE"); custom && custom[0] != '\0') {
        return custom;
    }
    if (const char* home = std::getenv("HOME"); home && home[0] != '\0') {
        return std::string(home) + "/Library/Application Support/TartarusManager/Logs/loader.log";
    }
    return {};
}

void open_log_file_locked() {
    if (g_log_file) {
        return;
    }
    const std::string path = resolve_log_path();
    if (path.empty()) {
        return;
    }
    try {
        @autoreleasepool {
            NSString* ns_path = [NSString stringWithUTF8String:path.c_str()];
            NSString* parent = [ns_path stringByDeletingLastPathComponent];
            if (parent.length > 0) {
                [[NSFileManager defaultManager] createDirectoryAtPath:parent
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil];
            }
        }
        g_log_file = std::fopen(path.c_str(), "w");
    } catch (...) {
        g_log_file = nullptr;
    }
}

void log_host_summary() {
    const auto info = macho::get_main_image_info();
    if (!info.header) {
        log_fmt("error: main Mach-O image header unavailable or not arm64/64-bit");
        return;
    }

    log_fmt("host image: %s", info.path ? info.path : "<unknown>");
    log_fmt("mach_header_64=%p aslr_slide=0x%tx __TEXT=%p (size=0x%zx)",
            static_cast<const void*>(info.header),
            info.slide,
            static_cast<const void*>(info.text_start),
            info.text_size);

    if (const char* profile_dir = std::getenv("HELL2MODDING_PROFILE_DIR")) {
        log_fmt("profile_dir=%s", profile_dir);
    }

    constexpr std::array<const char*, 4> kLuaSymbols = {
        "luaL_loadbufferx",
        "luaL_loadfilex",
        "lua_pcallk",
        "lua_newstate",
    };
    for (const char* name : kLuaSymbols) {
        if (void* addr = macho::resolve_symbol(name)) {
            log_fmt("symbol %-18s = %p", name, addr);
        } else {
            log_fmt("symbol %-18s = not found", name);
        }
    }
}

}  // namespace

void init_logging() {
    std::lock_guard<std::mutex> lock(g_log_mutex);
    open_log_file_locked();
}

void log_fmt(const char* fmt, ...) {
    char buffer[2048];
    va_list args;
    va_start(args, fmt);
    std::vsnprintf(buffer, sizeof(buffer), fmt, args);
    va_end(args);

    std::lock_guard<std::mutex> lock(g_log_mutex);
    std::fprintf(stderr, "[Hell2Modding] %s\n", buffer);
    std::fflush(stderr);
    if (g_log_file) {
        std::fprintf(g_log_file, "[Hell2Modding] %s\n", buffer);
        std::fflush(g_log_file);
    }
    os_log(OS_LOG_DEFAULT, "[Hell2Modding] %{public}s", buffer);
}

}  // namespace hell2modding

__attribute__((constructor))
static void hell2modding_init() {
    try {
        hell2modding::init_logging();
        hell2modding::log_fmt("Hell2Modding macOS Loaded");
        hell2modding::log_host_summary();
        // Install inline hooks synchronously before main() so no early Lua loads are missed.
        hell2modding::hooks::install_lua_hooks();
        hell2modding::hooks::install_metal_hooks();
    } catch (const std::exception& ex) {
        hell2modding::log_fmt("init exception: %s", ex.what());
    } catch (...) {
        hell2modding::log_fmt("init exception: unknown");
    }
}
