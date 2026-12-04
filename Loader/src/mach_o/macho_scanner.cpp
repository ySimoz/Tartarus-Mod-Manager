#include "macho_scanner.hpp"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <mach-o/nlist.h>

#include <cstring>
#include <optional>
#include <vector>

namespace hell2modding::macho {
namespace {

struct PatternByte {
    uint8_t value = 0;
    bool wildcard = false;
};

int hex_nibble(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

std::optional<std::vector<PatternByte>> parse_pattern(std::string_view pattern) {
    std::vector<PatternByte> bytes;
    size_t i = 0;
    while (i < pattern.size()) {
        while (i < pattern.size() && (pattern[i] == ' ' || pattern[i] == '\t')) {
            ++i;
        }
        if (i >= pattern.size()) break;

        size_t end = i;
        while (end < pattern.size() && pattern[end] != ' ' && pattern[end] != '\t') {
            ++end;
        }
        const std::string_view token = pattern.substr(i, end - i);
        i = end;

        if (token == "?" || token == "??") {
            bytes.push_back({0, true});
            continue;
        }
        if (token.size() != 2) return std::nullopt;

        const int hi = hex_nibble(token[0]);
        const int lo = hex_nibble(token[1]);
        if (hi < 0 || lo < 0) return std::nullopt;
        bytes.push_back({static_cast<uint8_t>((hi << 4) | lo), false});
    }
    if (bytes.empty()) return std::nullopt;
    return bytes;
}

}  // namespace

ImageInfo build_image_info(uint32_t index, const mach_header_64* header, const char* path) {
    ImageInfo info;
    info.header = header;
    info.slide = _dyld_get_image_vmaddr_slide(index);
    info.path = path;

    // getsegmentdata already returns a slide-adjusted runtime pointer on macOS.
    unsigned long text_size = 0;
    info.text_start = getsegmentdata(info.header, "__TEXT", &text_size);
    info.text_size = static_cast<size_t>(text_size);
    return info;
}

ImageInfo get_main_image_info() {
    const uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const mach_header* raw_header = _dyld_get_image_header(i);
        if (!raw_header || raw_header->magic != MH_MAGIC_64 || raw_header->filetype != MH_EXECUTE) {
            continue;
        }
        return build_image_info(i, reinterpret_cast<const mach_header_64*>(raw_header), _dyld_get_image_name(i));
    }
    return {};
}

ImageInfo get_image_info_by_suffix(std::string_view suffix) {
    if (suffix.empty()) {
        return {};
    }
    const uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        const mach_header* raw_header = _dyld_get_image_header(i);
        const char* path = _dyld_get_image_name(i);
        if (!raw_header || raw_header->magic != MH_MAGIC_64 || !path) {
            continue;
        }
        if (std::string_view(path).ends_with(suffix)) {
            return build_image_info(i, reinterpret_cast<const mach_header_64*>(raw_header), path);
        }
    }
    return {};
}

void* resolve_symbol(const char* name) {
    if (!name || name[0] == '\0') {
        return nullptr;
    }
    return dlsym(RTLD_MAIN_ONLY, name);
}

void* resolve_local_symbol(const char* name) {
    if (!name || name[0] == '\0') {
        return nullptr;
    }
    const ImageInfo info = get_main_image_info();
    if (!info.header) {
        return nullptr;
    }

    const struct symtab_command* symtab = nullptr;
    const struct segment_command_64* linkedit = nullptr;
    const uint8_t* cmd_ptr = reinterpret_cast<const uint8_t*>(info.header) + sizeof(mach_header_64);
    for (uint32_t i = 0; i < info.header->ncmds; ++i) {
        const auto* cmd = reinterpret_cast<const struct load_command*>(cmd_ptr);
        if (cmd->cmdsize < sizeof(struct load_command)) {
            break;
        }
        if (cmd->cmd == LC_SYMTAB) {
            symtab = reinterpret_cast<const struct symtab_command*>(cmd);
        } else if (cmd->cmd == LC_SEGMENT_64) {
            const auto* seg = reinterpret_cast<const struct segment_command_64*>(cmd);
            if (std::strcmp(seg->segname, "__LINKEDIT") == 0) {
                linkedit = seg;
            }
        }
        cmd_ptr += cmd->cmdsize;
    }

    if (!symtab || !linkedit ||
        symtab->symoff < linkedit->fileoff ||
        symtab->stroff < linkedit->fileoff ||
        linkedit->filesize < (symtab->stroff - linkedit->fileoff) + symtab->strsize) {
        return nullptr;
    }

    const uintptr_t linkedit_base =
        static_cast<uintptr_t>(info.slide) + static_cast<uintptr_t>(linkedit->vmaddr - linkedit->fileoff);
    const auto* syms = reinterpret_cast<const struct nlist_64*>(linkedit_base + symtab->symoff);
    const char* strtab = reinterpret_cast<const char*>(linkedit_base + symtab->stroff);

    for (uint32_t i = 0; i < symtab->nsyms; ++i) {
        if ((syms[i].n_type & N_STAB) != 0 || (syms[i].n_type & N_TYPE) != N_SECT) {
            continue;
        }
        const uint32_t strx = syms[i].n_un.n_strx;
        if (strx >= symtab->strsize) {
            continue;
        }
        const char* sym_name = strtab + strx;
        if (std::strcmp(sym_name, name) == 0 ||
            (sym_name[0] == '_' && name[0] != '_' && std::strcmp(sym_name + 1, name) == 0)) {
            return reinterpret_cast<void*>(static_cast<uintptr_t>(syms[i].n_value) + static_cast<uintptr_t>(info.slide));
        }
    }
    return nullptr;
}

const uint8_t* find_pattern(const uint8_t* start, size_t size, std::string_view pattern) {
    if (!start || size == 0) {
        return nullptr;
    }
    const auto parsed = parse_pattern(pattern);
    if (!parsed || size < parsed->size()) {
        return nullptr;
    }

    const size_t limit = size - parsed->size();
    for (size_t offset = 0; offset <= limit; ++offset) {
        bool matched = true;
        for (size_t j = 0; j < parsed->size(); ++j) {
            const PatternByte& expected = (*parsed)[j];
            if (!expected.wildcard && start[offset + j] != expected.value) {
                matched = false;
                break;
            }
        }
        if (matched) {
            return start + offset;
        }
    }
    return nullptr;
}

}  // namespace hell2modding::macho
