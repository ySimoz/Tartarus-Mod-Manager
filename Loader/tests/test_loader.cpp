#include "mach_o/macho_scanner.hpp"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

namespace {
std::string g_last_loaded_buffer;
std::string g_last_loaded_name;
volatile int g_close_count = 0;
}  // namespace

static __attribute__((noinline, optnone, used)) int local_symbol_probe(int v) {
    return v + 42;
}

extern "C" __attribute__((noinline, optnone, visibility("default"), used))
int luaL_loadbufferx(void* L, const char* buff, size_t sz, const char* name, const char* mode) {
    (void)L;
    (void)mode;
    if (buff && sz > 0) {
        g_last_loaded_buffer.assign(buff, sz);
    } else {
        g_last_loaded_buffer.clear();
    }
    g_last_loaded_name = name ? name : "";
    return 0;
}

extern "C" __attribute__((noinline, optnone, visibility("default"), used))
void lua_close(void* L) {
    (void)L;
    g_close_count = g_close_count + 1;
}

int main() {
    using namespace hell2modding::macho;

    const ImageInfo info = get_main_image_info();
    assert(info.header != nullptr);
    assert(info.text_start != nullptr);
    assert(info.text_size > 0);

    void* sym = resolve_symbol("luaL_loadbufferx");
    assert(sym != nullptr);
    const auto sym_addr = reinterpret_cast<uintptr_t>(sym);
    const auto text_begin = reinterpret_cast<uintptr_t>(info.text_start);
    const auto text_end = text_begin + info.text_size;
    assert(sym_addr >= text_begin && sym_addr < text_end);

    assert(resolve_symbol("nonexistent_symbol_xyz") == nullptr);
    assert(resolve_symbol("") == nullptr);

    void* local_sym = resolve_local_symbol("__ZL18local_symbol_probei");
    assert(local_sym == reinterpret_cast<void*>(&local_symbol_probe));
    assert(local_symbol_probe(0) == 42);
    assert(resolve_local_symbol("nonexistent_local_xyz") == nullptr);

    constexpr uint8_t sample[] = {0xff, 0x83, 0x00, 0xd1, 0xfd, 0x7b, 0x01, 0xa9};
    assert(find_pattern(sample, sizeof(sample), "ff 83 00 d1") == sample);
    assert(find_pattern(sample, sizeof(sample), "fd ?? 01 ?") == sample + 4);
    assert(find_pattern(sample, sizeof(sample), "de ad be ef") == nullptr);
    assert(find_pattern(sample, sizeof(sample), "") == nullptr);
    assert(find_pattern(sample, sizeof(sample), "zz") == nullptr);

    // Exercise Dobby inline hook + lovely-lib buffer patching for both extensionless (Hades II) and @*.lua names.
    const char* raw_lua = "local gold = 0\n";
    const int rc1 = luaL_loadbufferx(nullptr, raw_lua, std::strlen(raw_lua), "TestScript", "t");
    assert(rc1 == 0);
    assert(g_last_loaded_name == "TestScript");
    assert(g_last_loaded_buffer == "local gold = 999\n");

    g_last_loaded_buffer.clear();
    const int rc2 = luaL_loadbufferx(nullptr, raw_lua, std::strlen(raw_lua), "@TestScript.lua", "t");
    assert(rc2 == 0);
    assert(g_last_loaded_name == "@TestScript.lua");
    assert(g_last_loaded_buffer == "local gold = 999\n");

    lua_close(nullptr);
    assert(g_close_count == 1);

    std::printf("[test_loader] all assertions passed (patched buffer=%s)\n", g_last_loaded_buffer.c_str());
    return 0;
}
