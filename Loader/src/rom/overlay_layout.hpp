#pragma once

#include <algorithm>
#include <cstddef>
#include <string>

namespace hell2modding::rom {

struct OverlayWindowRect {
    float x;
    float y;
    float w;
    float h;
    float viewport_max_w;
    float viewport_max_h;
};

// Computes a non-overlapping cascade/grid placement below the main menu bar.
inline OverlayWindowRect compute_overlay_window_rect(size_t slot, float display_w, float display_h) {
    constexpr float top_y = 40.0f;
    constexpr float margin_x = 24.0f;
    constexpr float gap = 16.0f;

    const float safe_w = std::max(display_w, 640.0f);
    const float safe_h = std::max(display_h, 480.0f);
    const float usable_w = std::max(320.0f, safe_w - margin_x * 2.0f);
    const float col_w = std::clamp((usable_w - gap) * 0.5f, 340.0f, 520.0f);
    const size_t cols = std::max<size_t>(1, static_cast<size_t>((usable_w + gap) / (col_w + gap)));

    const size_t col = slot % cols;
    const size_t row = slot / cols;

    float x = margin_x + static_cast<float>(col) * (col_w + gap) + static_cast<float>(row) * 28.0f;
    float y = top_y + static_cast<float>(row) * 44.0f;

    const float max_x = std::max(margin_x, safe_w - std::min(col_w, 300.0f));
    const float max_y = std::max(top_y, safe_h - 160.0f);
    x = std::clamp(x, margin_x, max_x);
    y = std::clamp(y, top_y, max_y);

    const float viewport_max_w = std::max(320.0f, safe_w - margin_x * 2.0f);
    const float viewport_max_h = std::max(220.0f, safe_h - top_y - 28.0f);
    const float h = std::min(520.0f, viewport_max_h);

    return OverlayWindowRect{x, y, col_w, h, viewport_max_w, viewport_max_h};
}

// Strips Dear ImGui's "##" / "###" ID suffix when displaying window titles in menus.
inline std::string overlay_window_display_label(const std::string& raw_name) {
    const size_t id_pos = raw_name.find("##");
    if (id_pos == std::string::npos) {
        return raw_name;
    }
    const std::string visible = raw_name.substr(0, id_pos);
    return visible.empty() ? raw_name : visible;
}

// Extracts "<PluginGUID>" from a Lua chunk source path under ".../plugins/<PluginGUID>/...".
inline std::string extract_plugin_guid_from_source(const std::string& source) {
    std::string normalized = source;
    std::replace(normalized.begin(), normalized.end(), '\\', '/');
    constexpr const char* kMarker = "/plugins/";
    const size_t pos = normalized.rfind(kMarker);
    if (pos == std::string::npos) {
        return {};
    }
    const size_t start = pos + std::char_traits<char>::length(kMarker);
    const size_t end = normalized.find('/', start);
    const std::string guid = (end == std::string::npos)
        ? normalized.substr(start)
        : normalized.substr(start, end - start);
    if (guid.empty() || guid == "." || guid == "..") {
        return {};
    }
    return guid;
}

}  // namespace hell2modding::rom
