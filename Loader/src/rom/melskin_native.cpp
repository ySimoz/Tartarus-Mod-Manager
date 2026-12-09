#include "rom/melskin_native.hpp"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <compression.h>

#include <algorithm>
#include <array>
#include <cctype>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <limits>
#include <vector>

namespace hell2modding::rom::melskin {
namespace {

std::string to_ascii_lower(const std::string& input) {
    std::string out = input;
    for (char& ch : out) {
        ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
    }
    return out;
}

bool contains_ci(const std::string& haystack, const std::string& needle) {
    return to_ascii_lower(haystack).find(to_ascii_lower(needle)) != std::string::npos;
}

std::vector<std::string> tokenize_shell_args(const std::string& input) {
    std::vector<std::string> tokens;
    std::string current;
    bool in_token = false;
    bool in_quotes = false;

    for (size_t i = 0; i < input.size(); ++i) {
        const char ch = input[i];
        if (ch == '"') {
            in_quotes = !in_quotes;
            in_token = true;
        } else if (!in_quotes && std::isspace(static_cast<unsigned char>(ch))) {
            if (in_token) {
                tokens.push_back(current);
                current.clear();
                in_token = false;
            }
        } else {
            current.push_back(ch);
            in_token = true;
        }
    }
    if (in_token) {
        tokens.push_back(current);
    }
    return tokens;
}

bool parse_number(const std::string& raw, double& out_val) {
    if (raw.empty()) {
        return false;
    }
    char* end = nullptr;
    const double val = std::strtod(raw.c_str(), &end);
    if (end == raw.c_str()) {
        return false;
    }
    while (*end != '\0') {
        if (!std::isspace(static_cast<unsigned char>(*end))) {
            return false;
        }
        ++end;
    }
    if (!std::isfinite(val)) {
        return false;
    }
    out_val = val;
    return true;
}

bool parse_rgb_triplet(const std::string& raw, uint8_t out_rgb[3]) {
    size_t c1 = raw.find(',');
    if (c1 == std::string::npos) {
        return false;
    }
    size_t c2 = raw.find(',', c1 + 1);
    if (c2 == std::string::npos || raw.find(',', c2 + 1) != std::string::npos) {
        return false;
    }
    std::string parts[3] = {
        raw.substr(0, c1),
        raw.substr(c1 + 1, c2 - (c1 + 1)),
        raw.substr(c2 + 1),
    };
    for (int i = 0; i < 3; ++i) {
        double v = 0.0;
        if (!parse_number(parts[i], v)) {
            return false;
        }
        const long rounded = std::lround(v);
        out_rgb[i] = static_cast<uint8_t>(std::clamp<long>(rounded, 0, 255));
    }
    return true;
}

bool is_safe_base_name(const std::string& name) {
    if (name.empty()) {
        return false;
    }
    if (name.find('/') != std::string::npos ||
        name.find('\\') != std::string::npos ||
        name.find("..") != std::string::npos) {
        return false;
    }
    return true;
}

struct ImageRGBA {
    uint32_t width = 0;
    uint32_t height = 0;
    std::vector<uint8_t> pixels;  // Straight RGBA, row-major
};

bool load_png_rgba(const std::filesystem::path& path, ImageRGBA& out_img, std::string& out_error) {
    const std::string path_str = path.string();
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault,
        reinterpret_cast<const UInt8*>(path_str.data()),
        static_cast<CFIndex>(path_str.size()),
        false);
    if (!url) {
        out_error = "Failed to create URL for " + path_str;
        return false;
    }

    CGImageSourceRef source = CGImageSourceCreateWithURL(url, nullptr);
    CFRelease(url);
    if (!source) {
        out_error = "Failed to open image " + path_str;
        return false;
    }

    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, nullptr);
    CFRelease(source);
    if (!image) {
        out_error = "Failed to decode image " + path_str;
        return false;
    }

    const size_t w = CGImageGetWidth(image);
    const size_t h = CGImageGetHeight(image);
    if (w == 0 || h == 0 || w > 8192 || h > 8192) {
        CGImageRelease(image);
        out_error = "Unsupported image dimensions in " + path_str;
        return false;
    }

    out_img.width = static_cast<uint32_t>(w);
    out_img.height = static_cast<uint32_t>(h);
    out_img.pixels.assign(w * h * 4, 0);

    const size_t bpc = CGImageGetBitsPerComponent(image);
    const size_t bpp = CGImageGetBitsPerPixel(image);
    const CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    const CGBitmapInfo bitmap_info = CGImageGetBitmapInfo(image);
    const CGBitmapInfo byte_order = bitmap_info & kCGBitmapByteOrderMask;
    const bool big_or_default_order =
        (byte_order == kCGBitmapByteOrderDefault || byte_order == kCGBitmapByteOrder32Big);

    if (bpc == 8 && bpp == 32 && alpha == kCGImageAlphaLast && big_or_default_order) {
        CGDataProviderRef provider = CGImageGetDataProvider(image);
        CFDataRef data = provider ? CGDataProviderCopyData(provider) : nullptr;
        if (data) {
            const size_t stride = CGImageGetBytesPerRow(image);
            const size_t data_len = static_cast<size_t>(CFDataGetLength(data));
            const uint8_t* src = CFDataGetBytePtr(data);
            if (src && stride >= w * 4 && data_len >= (h - 1) * stride + w * 4) {
                for (size_t y = 0; y < h; ++y) {
                    std::memcpy(out_img.pixels.data() + y * w * 4, src + y * stride, w * 4);
                }
                CFRelease(data);
                CGImageRelease(image);
                return true;
            }
            CFRelease(data);
        }
    }

    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) {
        CGImageRelease(image);
        out_error = "Failed to create sRGB color space";
        return false;
    }

    CGContextRef ctx = CGBitmapContextCreate(
        out_img.pixels.data(),
        w,
        h,
        8,
        w * 4,
        srgb,
        static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big));
    CGColorSpaceRelease(srgb);
    if (!ctx) {
        CGImageRelease(image);
        out_error = "Failed to allocate bitmap context";
        return false;
    }

    CGContextDrawImage(ctx, CGRectMake(0, 0, static_cast<CGFloat>(w), static_cast<CGFloat>(h)), image);
    CGContextRelease(ctx);
    CGImageRelease(image);

    for (size_t i = 0; i < w * h; ++i) {
        uint8_t* px = &out_img.pixels[i * 4];
        const uint8_t a = px[3];
        if (a > 0 && a < 255) {
            px[0] = static_cast<uint8_t>(std::min<int>(255, (px[0] * 255 + a / 2) / a));
            px[1] = static_cast<uint8_t>(std::min<int>(255, (px[1] * 255 + a / 2) / a));
            px[2] = static_cast<uint8_t>(std::min<int>(255, (px[2] * 255 + a / 2) / a));
        }
    }
    return true;
}

bool save_png_rgba(const std::filesystem::path& path, const ImageRGBA& img, std::string& out_error) {
    std::error_code ec;
    if (path.has_parent_path()) {
        std::filesystem::create_directories(path.parent_path(), ec);
        if (ec) {
            out_error = "Failed to create directory: " + ec.message();
            return false;
        }
    }

    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    if (!srgb) {
        out_error = "Failed to create sRGB color space";
        return false;
    }

    CFDataRef cf_data = CFDataCreate(
        kCFAllocatorDefault,
        img.pixels.data(),
        static_cast<CFIndex>(img.pixels.size()));
    if (!cf_data) {
        CGColorSpaceRelease(srgb);
        out_error = "Failed to allocate CFData for PNG";
        return false;
    }

    CGDataProviderRef provider = CGDataProviderCreateWithCFData(cf_data);
    CFRelease(cf_data);
    if (!provider) {
        CGColorSpaceRelease(srgb);
        out_error = "Failed to create CGDataProvider for PNG";
        return false;
    }

    CGImageRef cg_img = CGImageCreate(
        img.width,
        img.height,
        8,
        32,
        img.width * 4,
        srgb,
        static_cast<uint32_t>(kCGImageAlphaLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big),
        provider,
        nullptr,
        false,
        kCGRenderingIntentDefault);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(srgb);
    if (!cg_img) {
        out_error = "Failed to create CGImage for " + path.string();
        return false;
    }

    const std::string path_str = path.string();
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        kCFAllocatorDefault,
        reinterpret_cast<const UInt8*>(path_str.data()),
        static_cast<CFIndex>(path_str.size()),
        false);
    if (!url) {
        CGImageRelease(cg_img);
        out_error = "Failed to create output URL";
        return false;
    }

    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, nullptr);
    CFRelease(url);
    if (!dest) {
        CGImageRelease(cg_img);
        out_error = "Failed to create PNG destination " + path_str;
        return false;
    }

    CGImageDestinationAddImage(dest, cg_img, nullptr);
    const bool ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    CGImageRelease(cg_img);
    if (!ok) {
        out_error = "Failed to write PNG " + path_str;
        return false;
    }
    return true;
}

std::array<std::array<uint8_t, 3>, 256> build_gradient_lut(uint8_t mid_pos, const uint8_t rgb[3]) {
    std::array<std::array<uint8_t, 3>, 256> lut{};
    for (int i = 0; i < mid_pos; ++i) {
        const double t = static_cast<double>(i) / static_cast<double>(mid_pos);
        lut[i][0] = static_cast<uint8_t>(t * rgb[0]);
        lut[i][1] = static_cast<uint8_t>(t * rgb[1]);
        lut[i][2] = static_cast<uint8_t>(t * rgb[2]);
    }
    const int tail_size = 255 - mid_pos;
    for (int j = 0; j < tail_size; ++j) {
        const double t = static_cast<double>(j) / static_cast<double>(tail_size);
        lut[mid_pos + j][0] = static_cast<uint8_t>(rgb[0] + t * (255 - rgb[0]));
        lut[mid_pos + j][1] = static_cast<uint8_t>(rgb[1] + t * (255 - rgb[1]));
        lut[mid_pos + j][2] = static_cast<uint8_t>(rgb[2] + t * (255 - rgb[2]));
    }
    lut[255] = {255, 255, 255};
    return lut;
}

void apply_gradient(ImageRGBA& img, const std::array<std::array<uint8_t, 3>, 256>& lut) {
    const size_t count = img.pixels.size() / 4;
    for (size_t i = 0; i < count; ++i) {
        uint8_t* px = &img.pixels[i * 4];
        const int grey = (static_cast<int>(px[0]) + px[1] + px[2]) / 3;
        px[0] = lut[grey][0];
        px[1] = lut[grey][1];
        px[2] = lut[grey][2];
    }
}

void rgb_to_hsv(double r, double g, double b, double& h, double& s, double& v) {
    const double maxc = std::max({r, g, b});
    const double minc = std::min({r, g, b});
    v = maxc;
    if (minc == maxc) {
        h = 0.0;
        s = 0.0;
        return;
    }
    s = (maxc - minc) / maxc;
    const double rc = (maxc - r) / (maxc - minc);
    const double gc = (maxc - g) / (maxc - minc);
    const double bc = (maxc - b) / (maxc - minc);
    if (r == maxc) {
        h = bc - gc;
    } else if (g == maxc) {
        h = 2.0 + rc - bc;
    } else {
        h = 4.0 + gc - rc;
    }
    h = std::fmod(h / 6.0, 1.0);
    if (h < 0.0) {
        h += 1.0;
    }
}

void hsv_to_rgb(double h, double s, double v, double& r, double& g, double& b) {
    if (s == 0.0) {
        r = g = b = v;
        return;
    }
    const int i = static_cast<int>(h * 6.0);
    const double f = (h * 6.0) - i;
    const double p = v * (1.0 - s);
    const double q = v * (1.0 - s * f);
    const double t = v * (1.0 - s * (1.0 - f));
    switch (i % 6) {
        case 0: r = v; g = t; b = p; break;
        case 1: r = q; g = v; b = p; break;
        case 2: r = p; g = v; b = t; break;
        case 3: r = p; g = q; b = v; break;
        case 4: r = t; g = p; b = v; break;
        default: r = v; g = p; b = q; break;
    }
}

void apply_hue_shift(ImageRGBA& img, int hue_degrees) {
    const double shift = static_cast<double>(hue_degrees) / 360.0;
    const size_t count = img.pixels.size() / 4;
    for (size_t i = 0; i < count; ++i) {
        uint8_t* px = &img.pixels[i * 4];
        double h = 0.0, s = 0.0, v = 0.0;
        rgb_to_hsv(px[0] / 255.0, px[1] / 255.0, px[2] / 255.0, h, s, v);
        h = std::fmod(h + shift, 1.0);
        if (h < 0.0) {
            h += 1.0;
        }
        double r = 0.0, g = 0.0, b = 0.0;
        hsv_to_rgb(h, s, v, r, g, b);
        px[0] = static_cast<uint8_t>(std::clamp<int>(static_cast<int>(r * 255.0), 0, 255));
        px[1] = static_cast<uint8_t>(std::clamp<int>(static_cast<int>(g * 255.0), 0, 255));
        px[2] = static_cast<uint8_t>(std::clamp<int>(static_cast<int>(b * 255.0), 0, 255));
    }
}

void alpha_composite(ImageRGBA& dst, const ImageRGBA& src) {
    if (dst.width != src.width || dst.height != src.height) {
        return;
    }
    const size_t count = dst.pixels.size() / 4;
    for (size_t i = 0; i < count; ++i) {
        uint8_t* d = &dst.pixels[i * 4];
        const uint8_t* s = &src.pixels[i * 4];
        const uint8_t sa = s[3];
        if (sa == 0) {
            continue;
        }
        const uint8_t da = d[3];
        if (sa == 255 || da == 0) {
            d[0] = s[0];
            d[1] = s[1];
            d[2] = s[2];
            d[3] = sa;
            continue;
        }
        const double fa = sa / 255.0;
        const double fda = da / 255.0 * (1.0 - fa);
        const double out_a = fa + fda;
        if (out_a <= 0.0) {
            d[0] = d[1] = d[2] = d[3] = 0;
            continue;
        }
        d[0] = static_cast<uint8_t>(std::clamp<long>(std::lround((s[0] * fa + d[0] * fda) / out_a), 0, 255));
        d[1] = static_cast<uint8_t>(std::clamp<long>(std::lround((s[1] * fa + d[1] * fda) / out_a), 0, 255));
        d[2] = static_cast<uint8_t>(std::clamp<long>(std::lround((s[2] * fa + d[2] * fda) / out_a), 0, 255));
        d[3] = static_cast<uint8_t>(std::clamp<long>(std::lround(out_a * 255.0), 0, 255));
    }
}

ImageRGBA resize_bilinear(const ImageRGBA& src, uint32_t dst_w, uint32_t dst_h) {
    if (src.width == dst_w && src.height == dst_h) {
        return src;
    }
    ImageRGBA dst;
    dst.width = dst_w;
    dst.height = dst_h;
    dst.pixels.resize(static_cast<size_t>(dst_w) * dst_h * 4);

    for (uint32_t y = 0; y < dst_h; ++y) {
        const float sy = (y + 0.5f) * static_cast<float>(src.height) / static_cast<float>(dst_h) - 0.5f;
        const int y0 = std::clamp(static_cast<int>(std::floor(sy)), 0, static_cast<int>(src.height) - 1);
        const int y1 = std::min(y0 + 1, static_cast<int>(src.height) - 1);
        const float fy = std::clamp(sy - y0, 0.0f, 1.0f);

        for (uint32_t x = 0; x < dst_w; ++x) {
            const float sx = (x + 0.5f) * static_cast<float>(src.width) / static_cast<float>(dst_w) - 0.5f;
            const int x0 = std::clamp(static_cast<int>(std::floor(sx)), 0, static_cast<int>(src.width) - 1);
            const int x1 = std::min(x0 + 1, static_cast<int>(src.width) - 1);
            const float fx = std::clamp(sx - x0, 0.0f, 1.0f);

            const uint8_t* p00 = &src.pixels[(y0 * src.width + x0) * 4];
            const uint8_t* p10 = &src.pixels[(y0 * src.width + x1) * 4];
            const uint8_t* p01 = &src.pixels[(y1 * src.width + x0) * 4];
            const uint8_t* p11 = &src.pixels[(y1 * src.width + x1) * 4];

            const float w00 = (1.0f - fx) * (1.0f - fy);
            const float w10 = fx * (1.0f - fy);
            const float w01 = (1.0f - fx) * fy;
            const float w11 = fx * fy;

            uint8_t* out = &dst.pixels[(y * dst_w + x) * 4];
            for (int c = 0; c < 4; ++c) {
                const float val = p00[c] * w00 + p10[c] * w10 + p01[c] * w01 + p11[c] * w11;
                out[c] = static_cast<uint8_t>(std::clamp<long>(std::lround(val), 0, 255));
            }
        }
    }
    return dst;
}

ImageRGBA downsample_2x2(const ImageRGBA& src) {
    ImageRGBA dst;
    dst.width = std::max<uint32_t>(1, src.width / 2);
    dst.height = std::max<uint32_t>(1, src.height / 2);
    dst.pixels.resize(static_cast<size_t>(dst.width) * dst.height * 4);

    for (uint32_t y = 0; y < dst.height; ++y) {
        for (uint32_t x = 0; x < dst.width; ++x) {
            uint32_t a_sum = 0;
            uint32_t rgb_sum[3] = {0, 0, 0};
            uint32_t rgb_raw[3] = {0, 0, 0};
            for (uint32_t dy = 0; dy < 2; ++dy) {
                for (uint32_t dx = 0; dx < 2; ++dx) {
                    const uint32_t sx = std::min(src.width - 1, x * 2 + dx);
                    const uint32_t sy = std::min(src.height - 1, y * 2 + dy);
                    const uint8_t* px = &src.pixels[(sy * src.width + sx) * 4];
                    const uint32_t a = px[3];
                    a_sum += a;
                    for (int c = 0; c < 3; ++c) {
                        rgb_sum[c] += px[c] * a;
                        rgb_raw[c] += px[c];
                    }
                }
            }
            uint8_t* out = &dst.pixels[(y * dst.width + x) * 4];
            out[3] = static_cast<uint8_t>((a_sum + 2) / 4);
            if (a_sum > 0) {
                for (int c = 0; c < 3; ++c) {
                    out[c] = static_cast<uint8_t>(std::min<uint32_t>(255, (rgb_sum[c] + a_sum / 2) / a_sum));
                }
            } else {
                for (int c = 0; c < 3; ++c) {
                    out[c] = static_cast<uint8_t>((rgb_raw[c] + 2) / 4);
                }
            }
        }
    }
    return dst;
}

class BitWriter {
public:
    explicit BitWriter(uint8_t* out) : out_(out) {
        std::memset(out_, 0, 16);
    }

    void write(uint32_t value, int bits) {
        for (int i = 0; i < bits; ++i) {
            if ((value >> i) & 1u) {
                out_[bit_pos_ >> 3] |= static_cast<uint8_t>(1u << (bit_pos_ & 7));
            }
            ++bit_pos_;
        }
    }

private:
    uint8_t* out_;
    int bit_pos_ = 0;
};

constexpr std::array<int, 16> kBC7Weights4 = {
    0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64
};

void compute_initial_endpoints_rgba(const uint8_t rgba[64], float e0[4], float e1[4]) {
    float mean[4] = {0, 0, 0, 0};
    float min_c[4] = {255, 255, 255, 255};
    float max_c[4] = {0, 0, 0, 0};

    for (int i = 0; i < 16; ++i) {
        for (int c = 0; c < 4; ++c) {
            const float v = static_cast<float>(rgba[i * 4 + c]);
            mean[c] += v;
            min_c[c] = std::min(min_c[c], v);
            max_c[c] = std::max(max_c[c], v);
        }
    }
    for (int c = 0; c < 4; ++c) {
        mean[c] /= 16.0f;
    }

    float cov[4][4] = {};
    for (int i = 0; i < 16; ++i) {
        float d[4];
        for (int c = 0; c < 4; ++c) {
            d[c] = static_cast<float>(rgba[i * 4 + c]) - mean[c];
        }
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                cov[r][c] += d[r] * d[c];
            }
        }
    }

    float axis[4] = {
        max_c[0] - min_c[0],
        max_c[1] - min_c[1],
        max_c[2] - min_c[2],
        max_c[3] - min_c[3],
    };
    float axis_norm = std::sqrt(axis[0] * axis[0] + axis[1] * axis[1] + axis[2] * axis[2] + axis[3] * axis[3]);
    if (axis_norm < 1e-3f) {
        for (int c = 0; c < 4; ++c) {
            e0[c] = min_c[c];
            e1[c] = max_c[c];
        }
        return;
    }
    for (int c = 0; c < 4; ++c) {
        axis[c] /= axis_norm;
    }

    for (int iter = 0; iter < 4; ++iter) {
        float next[4] = {0, 0, 0, 0};
        for (int r = 0; r < 4; ++r) {
            for (int c = 0; c < 4; ++c) {
                next[r] += cov[r][c] * axis[c];
            }
        }
        const float n = std::sqrt(next[0] * next[0] + next[1] * next[1] + next[2] * next[2] + next[3] * next[3]);
        if (n < 1e-4f) {
            break;
        }
        for (int c = 0; c < 4; ++c) {
            axis[c] = next[c] / n;
        }
    }

    float min_proj = std::numeric_limits<float>::max();
    float max_proj = -std::numeric_limits<float>::max();
    for (int i = 0; i < 16; ++i) {
        float proj = 0.0f;
        for (int c = 0; c < 4; ++c) {
            proj += (static_cast<float>(rgba[i * 4 + c]) - mean[c]) * axis[c];
        }
        min_proj = std::min(min_proj, proj);
        max_proj = std::max(max_proj, proj);
    }

    for (int c = 0; c < 4; ++c) {
        e0[c] = std::clamp(mean[c] + min_proj * axis[c], 0.0f, 255.0f);
        e1[c] = std::clamp(mean[c] + max_proj * axis[c], 0.0f, 255.0f);
    }

    // One least-squares refinement pass using continuous linear weights.
    const float span = max_proj - min_proj;
    if (span > 1e-3f) {
        double a00 = 0, a01 = 0, a11 = 0;
        double b0[4] = {}, b1[4] = {};
        for (int i = 0; i < 16; ++i) {
            float proj = 0.0f;
            for (int c = 0; c < 4; ++c) {
                proj += (static_cast<float>(rgba[i * 4 + c]) - mean[c]) * axis[c];
            }
            const double t = std::clamp(static_cast<double>((proj - min_proj) / span), 0.0, 1.0);
            const double q = static_cast<double>(std::lround(t * 15.0)) / 15.0;
            const double p = 1.0 - q;
            a00 += p * p;
            a01 += p * q;
            a11 += q * q;
            for (int c = 0; c < 4; ++c) {
                const double val = rgba[i * 4 + c];
                b0[c] += p * val;
                b1[c] += q * val;
            }
        }
        const double det = a00 * a11 - a01 * a01;
        if (det > 1e-6) {
            for (int c = 0; c < 4; ++c) {
                const double x0 = (a11 * b0[c] - a01 * b1[c]) / det;
                const double x1 = (a00 * b1[c] - a01 * b0[c]) / det;
                e0[c] = std::clamp(static_cast<float>(x0), 0.0f, 255.0f);
                e1[c] = std::clamp(static_cast<float>(x1), 0.0f, 255.0f);
            }
        }
    }
}

void encode_bc7_mip_image(const ImageRGBA& img, std::vector<uint8_t>& out_bytes) {
    const uint32_t blocks_x = (img.width + 3) / 4;
    const uint32_t blocks_y = (img.height + 3) / 4;
    const size_t start = out_bytes.size();
    out_bytes.resize(start + static_cast<size_t>(blocks_x) * blocks_y * 16);

    for (uint32_t by = 0; by < blocks_y; ++by) {
        for (uint32_t bx = 0; bx < blocks_x; ++bx) {
            uint8_t block_rgba[64];
            for (uint32_t py = 0; py < 4; ++py) {
                const uint32_t sy = std::min(img.height - 1, by * 4 + py);
                for (uint32_t px = 0; px < 4; ++px) {
                    const uint32_t sx = std::min(img.width - 1, bx * 4 + px);
                    const uint8_t* src = &img.pixels[(sy * img.width + sx) * 4];
                    std::memcpy(&block_rgba[(py * 4 + px) * 4], src, 4);
                }
            }
            const size_t offset = start + (static_cast<size_t>(by) * blocks_x + bx) * 16;
            encode_bc7_mode6_block(block_rgba, &out_bytes[offset]);
        }
    }
}

void append_be32(std::vector<uint8_t>& buf, uint32_t val) {
    buf.push_back(static_cast<uint8_t>((val >> 24) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 16) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>(val & 0xFF));
}

void append_le32(std::vector<uint8_t>& buf, uint32_t val) {
    buf.push_back(static_cast<uint8_t>(val & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 8) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 16) & 0xFF));
    buf.push_back(static_cast<uint8_t>((val >> 24) & 0xFF));
}

void append_cs_string(std::vector<uint8_t>& buf, const std::string& str) {
    size_t n = str.size();
    while (n >= 128) {
        buf.push_back(static_cast<uint8_t>((n & 0x7Fu) | 0x80u));
        n >>= 7;
    }
    buf.push_back(static_cast<uint8_t>(n));
    buf.insert(buf.end(), str.begin(), str.end());
}

}  // namespace

bool try_parse_command(const std::string& command, ColormapArgs& out_args) {
    out_args = ColormapArgs{};
    if (!contains_ci(command, "colormap.exe") && !contains_ci(command, "colormap.py")) {
        return false;
    }

    const std::string lower = to_ascii_lower(command);
    const size_t path_flag = lower.find("--path");
    if (path_flag == std::string::npos) {
        return false;
    }

    const std::vector<std::string> tokens = tokenize_shell_args(command.substr(path_flag));
    for (size_t i = 0; i < tokens.size(); ++i) {
        const std::string flag = to_ascii_lower(tokens[i]);
        if (flag == "--path") {
            if (i + 1 >= tokens.size() || tokens[i + 1].empty()) {
                return false;
            }
            out_args.path = tokens[++i];
        } else if (flag == "--dress") {
            if (i + 1 >= tokens.size() || !parse_rgb_triplet(tokens[i + 1], out_args.dress_rgb)) {
                return false;
            }
            out_args.has_dress = true;
            ++i;
        } else if (flag == "--hair") {
            if (i + 1 >= tokens.size() || !parse_rgb_triplet(tokens[i + 1], out_args.hair_rgb)) {
                return false;
            }
            out_args.has_hair = true;
            ++i;
        } else if (flag == "--base") {
            if (i + 1 >= tokens.size() || !is_safe_base_name(tokens[i + 1])) {
                return false;
            }
            out_args.base_name = tokens[++i];
        } else if (flag == "--arm") {
            double hue_val = 0.0;
            if (i + 1 >= tokens.size() || !parse_number(tokens[i + 1], hue_val)) {
                return false;
            }
            const long rounded = std::lround(hue_val);
            out_args.arm_hue = static_cast<int>(((rounded % 360) + 360) % 360);
            out_args.has_arm = true;
            ++i;
        } else if (flag == "--bright") {
            out_args.bright = true;
        }
    }

    return !out_args.path.empty();
}

bool is_path_within_directory(const std::filesystem::path& candidate,
                              const std::filesystem::path& root) {
    std::error_code ec;
    const auto canon_root = std::filesystem::weakly_canonical(root, ec).lexically_normal();
    if (ec || canon_root.empty()) {
        return false;
    }
    const auto canon_cand = std::filesystem::weakly_canonical(candidate, ec).lexically_normal();
    if (ec || canon_cand.empty()) {
        return false;
    }

    auto root_it = canon_root.begin();
    auto cand_it = canon_cand.begin();
    for (; root_it != canon_root.end(); ++root_it, ++cand_it) {
        if (cand_it == canon_cand.end() || *root_it != *cand_it) {
            return false;
        }
    }
    return true;
}

void encode_bc7_mode6_block(const uint8_t rgba_4x4[64], uint8_t out_block[16]) {
    float e0_f[4] = {};
    float e1_f[4] = {};
    compute_initial_endpoints_rgba(rgba_4x4, e0_f, e1_f);

    uint64_t best_err = std::numeric_limits<uint64_t>::max();
    uint8_t best_c0[4] = {};
    uint8_t best_c1[4] = {};
    uint8_t best_p0 = 0;
    uint8_t best_p1 = 0;
    uint8_t best_idx[16] = {};

    for (uint8_t p0 = 0; p0 <= 1; ++p0) {
        uint8_t c0[4];
        uint8_t q0[4];
        for (int c = 0; c < 4; ++c) {
            const long v7 = std::clamp<long>(std::lround((e0_f[c] - p0) / 2.0f), 0, 127);
            c0[c] = static_cast<uint8_t>(v7);
            q0[c] = static_cast<uint8_t>((v7 << 1) | p0);
        }

        for (uint8_t p1 = 0; p1 <= 1; ++p1) {
            uint8_t c1[4];
            uint8_t q1[4];
            for (int c = 0; c < 4; ++c) {
                const long v7 = std::clamp<long>(std::lround((e1_f[c] - p1) / 2.0f), 0, 127);
                c1[c] = static_cast<uint8_t>(v7);
                q1[c] = static_cast<uint8_t>((v7 << 1) | p1);
            }

            uint8_t palette[16][4];
            for (int k = 0; k < 16; ++k) {
                const int w = kBC7Weights4[k];
                for (int c = 0; c < 4; ++c) {
                    palette[k][c] = static_cast<uint8_t>(((64 - w) * q0[c] + w * q1[c] + 32) >> 6);
                }
            }

            uint64_t total_err = 0;
            uint8_t idx[16];
            for (int p = 0; p < 16; ++p) {
                const uint8_t* src = &rgba_4x4[p * 4];
                uint32_t min_px_err = std::numeric_limits<uint32_t>::max();
                uint8_t min_k = 0;
                for (uint8_t k = 0; k < 16; ++k) {
                    const int dr = static_cast<int>(src[0]) - palette[k][0];
                    const int dg = static_cast<int>(src[1]) - palette[k][1];
                    const int db = static_cast<int>(src[2]) - palette[k][2];
                    const int da = static_cast<int>(src[3]) - palette[k][3];
                    const uint32_t err = static_cast<uint32_t>(dr * dr + dg * dg + db * db + da * da);
                    if (err < min_px_err) {
                        min_px_err = err;
                        min_k = k;
                        if (err == 0) {
                            break;
                        }
                    }
                }
                idx[p] = min_k;
                total_err += min_px_err;
            }

            if (total_err < best_err) {
                best_err = total_err;
                std::memcpy(best_c0, c0, 4);
                std::memcpy(best_c1, c1, 4);
                best_p0 = p0;
                best_p1 = p1;
                std::memcpy(best_idx, idx, 16);
            }
        }
    }

    if (best_idx[0] >= 8) {
        for (int c = 0; c < 4; ++c) {
            std::swap(best_c0[c], best_c1[c]);
        }
        std::swap(best_p0, best_p1);
        for (int p = 0; p < 16; ++p) {
            best_idx[p] = static_cast<uint8_t>(15 - best_idx[p]);
        }
    }

    BitWriter writer(out_block);
    writer.write(0x40, 7);  // Mode 6: bit 6 set, bits 0..5 zero
    for (int c = 0; c < 4; ++c) {
        writer.write(best_c0[c], 7);
        writer.write(best_c1[c], 7);
    }
    writer.write(best_p0, 1);
    writer.write(best_p1, 1);
    writer.write(best_idx[0], 3);
    for (int p = 1; p < 16; ++p) {
        writer.write(best_idx[p], 4);
    }
}

bool generate_custom_pkg(const ColormapArgs& args, std::string& out_error) {
    const std::filesystem::path input_folder(args.path);
    const std::string base_filename = args.base_name.empty() ? "None.png" : (args.base_name + ".png");

    ImageRGBA composite_img;
    if (!load_png_rgba(input_folder / base_filename, composite_img, out_error)) {
        return false;
    }

    if (args.has_dress) {
        ImageRGBA dress_layer;
        const char* dress_file = args.bright ? "dress-bright.png" : "dress.png";
        if (!load_png_rgba(input_folder / dress_file, dress_layer, out_error)) {
            return false;
        }
        apply_gradient(dress_layer, build_gradient_lut(args.bright ? 130 : 110, args.dress_rgb));
        alpha_composite(composite_img, dress_layer);
    }

    if (args.has_hair) {
        ImageRGBA hair_layer;
        if (!load_png_rgba(input_folder / "hair.png", hair_layer, out_error)) {
            return false;
        }
        apply_gradient(hair_layer, build_gradient_lut(166, args.hair_rgb));
        alpha_composite(composite_img, hair_layer);
    }

    if (args.has_arm) {
        ImageRGBA arm_layer;
        if (!load_png_rgba(input_folder / "arm.png", arm_layer, out_error)) {
            return false;
        }
        apply_hue_shift(arm_layer, args.arm_hue);
        alpha_composite(composite_img, arm_layer);
    }

    const std::filesystem::path custom_dir = input_folder / "Custom";
    const std::filesystem::path custom_png = custom_dir / "custom.png";
    if (!save_png_rgba(custom_png, composite_img, out_error)) {
        return false;
    }

    std::error_code ec;
    std::vector<std::filesystem::path> custom_pngs;
    for (const auto& entry : std::filesystem::directory_iterator(custom_dir, ec)) {
        if (!entry.is_regular_file(ec)) {
            continue;
        }
        if (to_ascii_lower(entry.path().extension().string()) == ".png") {
            custom_pngs.push_back(entry.path());
        }
    }
    if (ec) {
        out_error = "Failed to enumerate Custom directory: " + ec.message();
        return false;
    }
    if (custom_pngs.empty()) {
        out_error = "No PNG files found in Custom directory";
        return false;
    }
    std::sort(custom_pngs.begin(), custom_pngs.end());

    std::vector<uint8_t> chunk;
    chunk.reserve(400 * 1024);

    for (const auto& png_path : custom_pngs) {
        ImageRGBA tex_img;
        if (!load_png_rgba(png_path, tex_img, out_error)) {
            return false;
        }
        if (tex_img.width != 512 || tex_img.height != 512) {
            tex_img = resize_bilinear(tex_img, 512, 512);
        }

        std::vector<uint8_t> pixel_data;
        pixel_data.reserve(349440);
        ImageRGBA mip = std::move(tex_img);
        for (int level = 0; level < 6; ++level) {
            if (mip.width < 4 || mip.height < 4) {
                break;
            }
            encode_bc7_mip_image(mip, pixel_data);
            if (level + 1 < 6) {
                mip = downsample_2x2(mip);
            }
        }

        const std::string entry_name = "zerp-MelSkinCustom\\" + png_path.stem().string();
        const uint32_t xnb_content_size = 20u + static_cast<uint32_t>(pixel_data.size());
        const uint32_t xnb_total = 10u + xnb_content_size;

        chunk.push_back(0xAD);
        append_cs_string(chunk, entry_name);
        append_be32(chunk, xnb_total);

        chunk.insert(chunk.end(), {'X', 'N', 'B', 'w', 0x06, 0x00});
        append_le32(chunk, xnb_total);

        append_le32(chunk, 0x1Cu);  // BC7
        append_le32(chunk, 512u);
        append_le32(chunk, 512u);
        append_le32(chunk, 6u);
        append_le32(chunk, static_cast<uint32_t>(pixel_data.size()));

        chunk.insert(chunk.end(), pixel_data.begin(), pixel_data.end());
    }
    chunk.push_back(0xFF);

    std::vector<uint8_t> compressed(chunk.size() + chunk.size() / 16 + 4096);
    const size_t comp_size = compression_encode_buffer(
        compressed.data(),
        compressed.size(),
        chunk.data(),
        chunk.size(),
        nullptr,
        COMPRESSION_LZ4_RAW);
    if (comp_size == 0) {
        out_error = "Failed to compress custom texture .pkg";
        return false;
    }
    compressed.resize(comp_size);

    std::vector<uint8_t> pkg;
    pkg.reserve(9 + compressed.size());
    append_be32(pkg, 0x20000007u);
    pkg.push_back(0x01);
    append_be32(pkg, static_cast<uint32_t>(compressed.size()));
    pkg.insert(pkg.end(), compressed.begin(), compressed.end());

    const std::filesystem::path target_pkg = input_folder / "zerp-MelSkinCustom.pkg";
    const std::filesystem::path temp_pkg = input_folder / "zerp-MelSkinCustom.pkg.tmp";
    {
        std::ofstream out(temp_pkg, std::ios::binary | std::ios::trunc);
        if (!out) {
            out_error = "Failed to open temporary .pkg for writing";
            return false;
        }
        out.write(reinterpret_cast<const char*>(pkg.data()), static_cast<std::streamsize>(pkg.size()));
        if (!out) {
            out_error = "Failed to write temporary .pkg";
            std::filesystem::remove(temp_pkg, ec);
            return false;
        }
    }
    std::filesystem::rename(temp_pkg, target_pkg, ec);
    if (ec) {
        std::filesystem::remove(temp_pkg, ec);
        out_error = "Failed to finalize zerp-MelSkinCustom.pkg: " + ec.message();
        return false;
    }
    return true;
}

}  // namespace hell2modding::rom::melskin
