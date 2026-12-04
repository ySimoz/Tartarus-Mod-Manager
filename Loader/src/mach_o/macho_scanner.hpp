#pragma once

#include <cstddef>
#include <cstdint>
#include <mach-o/loader.h>
#include <string_view>

namespace hell2modding::macho {

struct ImageInfo {
    const mach_header_64* header = nullptr;
    intptr_t slide = 0;
    const char* path = nullptr;
    const uint8_t* text_start = nullptr;
    size_t text_size = 0;
};

/// Returns Mach-O header, ASLR slide, and __TEXT segment bounds for the host executable (image 0).
ImageInfo get_main_image_info();

/// Returns Mach-O header, ASLR slide, and __TEXT segment bounds for the first loaded image whose path ends with suffix.
ImageInfo get_image_info_by_suffix(std::string_view suffix);

/// Resolves an exported C symbol from the host executable (pass name without leading '_').
void* resolve_symbol(const char* name);

/// Resolves a local/static symbol from the host executable's Mach-O LC_SYMTAB (matches exact or leading '_').
void* resolve_local_symbol(const char* name);

/// Scans [start, start + size) for space-separated hex bytes with '?' or '??' wildcards.
const uint8_t* find_pattern(const uint8_t* start, size_t size, std::string_view pattern);

}  // namespace hell2modding::macho
