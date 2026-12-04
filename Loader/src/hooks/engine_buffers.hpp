#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>

namespace hell2modding::hooks {

/// Expanded open-addressing HashGuid table and string arena (8x capacity vs vanilla).
struct ExtendedHashGuidTable {
    static constexpr uint32_t kVanillaCapacity = 262144u;
    static constexpr uint32_t kCapacity = 262144u * 8u;
    static constexpr uint32_t kBufferSize = 64u * 1024u * 1024u;
    static constexpr uint32_t kEmptySlot = 0xFFFFFFFFu;

    std::unique_ptr<uint64_t[]> hashes;
    std::unique_ptr<uint32_t[]> indices;
    std::unique_ptr<char[]> buffer;
    uint32_t buffer_len = 0;
    uint32_t item_count = 0;
    std::mutex mutex;

    void init() {
        hashes = std::make_unique<uint64_t[]>(kCapacity);
        indices = std::make_unique<uint32_t[]>(kCapacity);
        buffer = std::make_unique<char[]>(kBufferSize);
        std::fill_n(hashes.get(), kCapacity, uint64_t{0});
        std::fill_n(indices.get(), kCapacity, kEmptySlot);
        std::fill_n(buffer.get(), kBufferSize, '\0');
        buffer_len = 0;
        item_count = 0;
    }

    char* data() noexcept {
        return buffer.get();
    }

    uint32_t migrate_vanilla(
        const char* vanilla_buf,
        uint32_t vanilla_len,
        const uint32_t* vanilla_indices,
        const uint64_t* vanilla_hashes,
        uint32_t vanilla_count
    ) {
        (void)vanilla_count;
        std::lock_guard<std::mutex> lock(mutex);
        const uint32_t copy_len = std::min(vanilla_len, kBufferSize);
        if (vanilla_buf && copy_len > 0) {
            std::memcpy(buffer.get(), vanilla_buf, copy_len);
        }
        buffer_len = copy_len;

        uint32_t migrated = 0;
        if (vanilla_indices && vanilla_hashes) {
            for (uint32_t i = 0; i < kVanillaCapacity; ++i) {
                const uint32_t offset = vanilla_indices[i];
                if (offset == kEmptySlot) {
                    continue;
                }
                const uint64_t h = vanilla_hashes[i];
                uint32_t slot = static_cast<uint32_t>(h) & (kCapacity - 1u);
                while (indices[slot] != kEmptySlot) {
                    slot = (slot + 1u) & (kCapacity - 1u);
                }
                hashes[slot] = h;
                indices[slot] = offset;
                ++migrated;
            }
        }
        item_count = migrated;
        return migrated;
    }

    template <typename HashFn>
    uint32_t intern(
        const char* input,
        size_t len,
        HashFn&& hash_fn,
        uint32_t* mirror_buf_len = nullptr,
        uint32_t* mirror_item_count = nullptr
    ) {
        if (!input || !indices || !hashes || !buffer) {
            return 0;
        }
        if (len == 0) {
            len = std::strlen(input);
        }
        const uint32_t effective_len = static_cast<uint32_t>(len);
        const uint64_t h = hash_fn(input, static_cast<size_t>(effective_len));

        std::lock_guard<std::mutex> lock(mutex);
        uint32_t slot = static_cast<uint32_t>(h) & (kCapacity - 1u);
        for (uint32_t probes = 0; probes < kCapacity; ++probes) {
            const uint32_t existing = indices[slot];
            if (existing == kEmptySlot) {
                if (item_count + 1u >= kCapacity ||
                    static_cast<uint64_t>(buffer_len) + effective_len + 1u > kBufferSize) {
                    return 0;
                }
                const uint32_t offset = buffer_len;
                if (effective_len > 0) {
                    std::memcpy(buffer.get() + offset, input, effective_len);
                }
                buffer[offset + effective_len] = '\0';
                hashes[slot] = h;
                indices[slot] = offset;
                buffer_len = offset + effective_len + 1u;
                ++item_count;
                if (mirror_buf_len) {
                    *mirror_buf_len = buffer_len;
                }
                if (mirror_item_count) {
                    *mirror_item_count = item_count;
                }
                return offset;
            }
            if (hashes[slot] == h) {
                return existing;
            }
            slot = (slot + 1u) & (kCapacity - 1u);
        }
        return 0;
    }

    template <typename HashFn>
    uint32_t lookup(const char* input, size_t len, HashFn&& hash_fn) {
        if (!input || !indices || !hashes) {
            return 0;
        }
        if (len == 0) {
            len = std::strlen(input);
        }
        const uint32_t effective_len = static_cast<uint32_t>(len);
        const uint64_t h = hash_fn(input, static_cast<size_t>(effective_len));

        std::lock_guard<std::mutex> lock(mutex);
        uint32_t slot = static_cast<uint32_t>(h) & (kCapacity - 1u);
        for (uint32_t probes = 0; probes < kCapacity; ++probes) {
            const uint32_t existing = indices[slot];
            if (existing == kEmptySlot) {
                return 0;
            }
            if (hashes[slot] == h) {
                return existing;
            }
            slot = (slot + 1u) & (kCapacity - 1u);
        }
        return 0;
    }
};

/// Expanded TextData string arenas (8x vanilla sStringsBuffer and sTempStringsBuffer).
struct ExtendedTextBuffers {
    static constexpr size_t kMainCapacity = 56u * 1024u * 1024u;
    static constexpr size_t kTempCapacity = 2u * 1024u * 1024u;

    std::unique_ptr<char[]> main_buf;
    std::unique_ptr<char[]> temp_buf;
    std::mutex mutex;

    void init() {
        main_buf = std::make_unique<char[]>(kMainCapacity);
        temp_buf = std::make_unique<char[]>(kTempCapacity);
        std::fill_n(main_buf.get(), kMainCapacity, '\0');
        std::fill_n(temp_buf.get(), kTempCapacity, '\0');
    }

    char* copy_string(const char* src, size_t len, bool use_temp, uint64_t& cursor) {
        std::lock_guard<std::mutex> lock(mutex);
        char* buf = use_temp ? temp_buf.get() : main_buf.get();
        const size_t cap = use_temp ? kTempCapacity : kMainCapacity;
        if (!buf || cursor + len + 1 > cap) {
            return nullptr;
        }
        char* dst = buf + cursor;
        if (len > 0 && src) {
            std::memcpy(dst, src, len);
        }
        dst[len] = '\0';
        cursor += len + 1;
        return dst;
    }

    char* cleanup_and_copy_verbatim(const char* src, size_t len, bool use_temp, uint64_t& cursor) {
        std::lock_guard<std::mutex> lock(mutex);
        char* buf = use_temp ? temp_buf.get() : main_buf.get();
        const size_t cap = use_temp ? kTempCapacity : kMainCapacity;
        if (!buf || cursor + len >= cap || (!src && len > 0)) {
            return nullptr;
        }

        char* dst = buf + cursor;
        size_t out_len = 0;
        for (size_t i = 0; i < len; ++i) {
            const unsigned char ch = static_cast<unsigned char>(src[i]);
            if (ch == '\t' || ch == '\r') {
                continue;
            }
            if (ch == '\n') {
                if (cursor + out_len + 4 >= cap) {
                    return nullptr;
                }
                dst[out_len++] = ' ';
                dst[out_len++] = '\\';
                dst[out_len++] = 'n';
                dst[out_len++] = ' ';
            } else {
                if (cursor + out_len + 1 >= cap) {
                    return nullptr;
                }
                dst[out_len++] = static_cast<char>(ch);
            }
        }

        auto is_ws = [](char ch) -> bool {
            return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r';
        };

        size_t start = 0;
        size_t end = out_len;
        if (out_len >= 2) {
            while (start + 1 < out_len) {
                if (is_ws(dst[start])) {
                    ++start;
                } else if (dst[start] == '\\' && dst[start + 1] == 'n') {
                    start += 2;
                } else {
                    break;
                }
            }
            while (end > start + 1) {
                const size_t last = end - 1;
                if (is_ws(dst[last])) {
                    --end;
                } else if (dst[last] == 'n' && dst[last - 1] == '\\') {
                    end -= 2;
                } else {
                    break;
                }
            }
            if (start > end) {
                start = end;
            }
        }

        dst[end] = '\0';
        const size_t final_bytes = (end - start) + 1;
        std::memmove(dst, dst + start, final_bytes);
        cursor += final_bytes;
        return dst;
    }
};

}  // namespace hell2modding::hooks
