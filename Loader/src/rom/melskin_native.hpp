#pragma once

#include <cstdint>
#include <filesystem>
#include <string>

namespace hell2modding::rom::melskin {

struct ColormapArgs {
    std::string path;
    bool has_dress = false;
    uint8_t dress_rgb[3] = {0, 0, 0};
    bool has_hair = false;
    uint8_t hair_rgb[3] = {0, 0, 0};
    std::string base_name;
    bool has_arm = false;
    int arm_hue = 0;
    bool bright = false;
};

/// Parses MelSkin's `colormap.exe` / `colormap.py` shell command if and only if it targets that tool.
bool try_parse_command(const std::string& command, ColormapArgs& out_args);

/// Returns true iff `candidate` resolves inside `root` (or equals `root`).
bool is_path_within_directory(const std::filesystem::path& candidate,
                              const std::filesystem::path& root);

/// Encodes one 4x4 straight-RGBA block into 16 bytes of BC7 Mode 6.
void encode_bc7_mode6_block(const uint8_t rgba_4x4[64], uint8_t out_block[16]);

/// Runs the MelSkin colormap compositor, writes `Custom/custom.png`, and builds `zerp-MelSkinCustom.pkg`.
bool generate_custom_pkg(const ColormapArgs& args, std::string& out_error);

}  // namespace hell2modding::rom::melskin
