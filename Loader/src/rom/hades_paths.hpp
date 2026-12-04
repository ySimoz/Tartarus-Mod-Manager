#pragma once

#include <algorithm>
#include <cctype>
#include <filesystem>
#include <string>
#include <string_view>

namespace hell2modding::rom {

inline std::string to_ascii_lower(std::string_view sv) {
    std::string out(sv);
    std::transform(out.begin(), out.end(), out.begin(), [](unsigned char ch) {
        return static_cast<char>(std::tolower(ch));
    });
    return out;
}

inline bool ends_with_ci(std::string_view s, std::string_view suffix) {
    if (s.size() < suffix.size()) return false;
    const size_t offset = s.size() - suffix.size();
    for (size_t i = 0; i < suffix.size(); ++i) {
        if (std::tolower(static_cast<unsigned char>(s[offset + i])) !=
            std::tolower(static_cast<unsigned char>(suffix[i]))) {
            return false;
        }
    }
    return true;
}

inline std::filesystem::path find_mac_hades1_app(const std::filesystem::path& base, std::error_code& ec) {
    const auto direct = base / "Game.macOS.app";
    if (std::filesystem::exists(direct, ec)) {
        return direct;
    }
    // On macOS, Content() is inside Hades II.app/Contents/Resources/Content (3 levels deeper
    // than Windows), so FileHandling.lua's 3-parent search lands on ".../Hades II/Hades".
    if (base.filename() == "Hades" && base.parent_path().filename() == "Hades II") {
        const auto sibling = base.parent_path().parent_path() / "Hades" / "Game.macOS.app";
        if (std::filesystem::exists(sibling, ec)) {
            return sibling;
        }
    }
    return {};
}

/// Maps Windows-style Hades 1 paths (Hades.exe, Content/...) to the macOS
/// Game.macOS.app bundle layout when the Windows path does not exist on disk.
inline std::string map_hades1_windows_path(std::string_view norm_path) {
    std::error_code ec;

    // 1. Executable probe: <base>/x64/Hades.exe or <base>/Hades.exe
    for (std::string_view suffix : {"/x64/hades.exe", "/hades.exe"}) {
        if (ends_with_ci(norm_path, suffix)) {
            if (std::filesystem::exists(norm_path, ec)) {
                return std::string(norm_path);
            }
            const std::filesystem::path base(norm_path.substr(0, norm_path.size() - suffix.size()));
            const std::filesystem::path app = find_mac_hades1_app(base, ec);
            if (!app.empty()) {
                const std::filesystem::path mac_exe = app / "Contents" / "MacOS" / "Game.macOS";
                if (std::filesystem::exists(mac_exe, ec)) {
                    return mac_exe.string();
                }
            }
            return std::string(norm_path);
        }
    }

    // 2. Content probe: <base>/Content or <base>/Content/<subpath>
    const std::string lower = to_ascii_lower(norm_path);
    size_t content_pos = lower.find("/content/");
    size_t suffix_start = 0;
    if (content_pos != std::string::npos) {
        suffix_start = content_pos + 8;  // includes leading '/'
    } else if (ends_with_ci(lower, "/content")) {
        content_pos = lower.size() - 8;
        suffix_start = lower.size();
    } else {
        return std::string(norm_path);
    }

    const std::filesystem::path base(norm_path.substr(0, content_pos));
    if (std::filesystem::exists(base / "Content", ec)) {
        return std::string(norm_path);
    }

    const std::filesystem::path app = find_mac_hades1_app(base, ec);
    if (app.empty()) {
        return std::string(norm_path);
    }
    const std::filesystem::path mac_content = app / "Contents" / "Resources" / "Content";
    if (!std::filesystem::exists(mac_content, ec)) {
        return std::string(norm_path);
    }

    if (suffix_start >= norm_path.size()) {
        return mac_content.string();
    }
    return mac_content.string() + std::string(norm_path.substr(suffix_start));
}

}  // namespace hell2modding::rom
