#import "metal_hooks.hpp"

#import "../logging.hpp"
#import "../rom/rom_env.hpp"

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

#include "imgui.h"
#include "backends/imgui_impl_metal.h"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <filesystem>
#include <mutex>
#include <string>
#include <system_error>
#include <unistd.h>
#include <vector>

namespace hell2modding::hooks {
namespace {

struct QueuedInput {
    enum class Type {
        MousePos,
        MouseButton,
        MouseWheel,
        Key,
        Char,
        Modifiers,
    };
    Type type{};
    float x = 0.0f;
    float y = 0.0f;
    int button = 0;
    bool down = false;
    ImGuiKey imgui_key = ImGuiKey_None;
    unsigned int ch = 0;
    bool shift = false;
    bool ctrl = false;
    bool alt = false;
    bool cmd = false;
};

struct DrawDataSnapshot {
    ImDrawData data;
    std::vector<ImDrawList*> owned_lists;

    ~DrawDataSnapshot() { clear(); }

    void clear() {
        for (ImDrawList* dl : owned_lists) {
            IM_DELETE(dl);
        }
        owned_lists.clear();
        data.Clear();
    }

    void capture_from(const ImDrawData* src) {
        clear();
        if (!src || !src->Valid) return;
        data.Valid = true;
        data.CmdListsCount = 0;
        data.TotalIdxCount = 0;
        data.TotalVtxCount = 0;
        data.DisplayPos = src->DisplayPos;
        data.DisplaySize = src->DisplaySize;
        data.FramebufferScale = src->FramebufferScale;
        data.OwnerViewport = src->OwnerViewport;
        for (int i = 0; i < src->CmdLists.Size; ++i) {
            if (!src->CmdLists[i]) continue;
            ImDrawList* cloned = src->CmdLists[i]->CloneOutput();
            owned_lists.push_back(cloned);
            data.CmdLists.push_back(cloned);
            data.CmdListsCount = data.CmdLists.Size;
            data.TotalIdxCount += cloned->IdxBuffer.Size;
            data.TotalVtxCount += cloned->VtxBuffer.Size;
        }
    }
};

std::atomic<bool> g_overlay_open{false};
std::atomic<bool> g_installed{false};
std::atomic<bool> g_metal_ready{false};

std::mutex g_input_mutex;
std::vector<QueuedInput> g_input_queue;

std::mutex g_imgui_mutex;
ImGuiContext* g_imgui_ctx = nullptr;
std::atomic<bool> g_imgui_metal_initialized{false};
id<MTLDevice> g_metal_device = nil;
std::atomic<float> g_display_w{1280.0f};
std::atomic<float> g_display_h{720.0f};
std::atomic<float> g_fb_scale_x{1.0f};
std::atomic<float> g_fb_scale_y{1.0f};
std::atomic<void*> g_metal_layer_ptr{nullptr};
std::chrono::steady_clock::time_point g_last_lua_tick{};
bool g_has_lua_tick = false;

std::mutex g_snapshot_mutex;
DrawDataSnapshot g_latest_snapshot;

IMP g_orig_nextDrawable = nullptr;
IMP g_orig_presentDrawable = nullptr;
IMP g_orig_presentDrawableAtTime = nullptr;
IMP g_orig_presentDrawableAfterMin = nullptr;
id g_event_monitor = nil;

// macOS hardware virtual key codes (HIToolbox/Events.h) so we don't need to link Carbon.
enum : unsigned short {
    kVK_Return = 0x24,
    kVK_ANSI_M = 0x2E,
    kVK_Tab = 0x30,
    kVK_Space = 0x31,
    kVK_Delete = 0x33,
    kVK_Escape = 0x35,
    kVK_ANSI_KeypadEnter = 0x4C,
    kVK_ANSI_Keypad0 = 0x52,
    kVK_ANSI_Keypad1 = 0x53,
    kVK_ANSI_Keypad2 = 0x54,
    kVK_ANSI_Keypad3 = 0x55,
    kVK_ANSI_Keypad4 = 0x56,
    kVK_ANSI_Keypad5 = 0x57,
    kVK_ANSI_Keypad6 = 0x58,
    kVK_ANSI_Keypad7 = 0x59,
    kVK_ANSI_Keypad8 = 0x5B,
    kVK_ANSI_Keypad9 = 0x5C,
    kVK_F5 = 0x60,
    kVK_F6 = 0x61,
    kVK_F7 = 0x62,
    kVK_F3 = 0x63,
    kVK_F8 = 0x64,
    kVK_F9 = 0x65,
    kVK_F11 = 0x67,
    kVK_F10 = 0x6D,
    kVK_F12 = 0x6F,
    kVK_Help = 0x72,
    kVK_Home = 0x73,
    kVK_PageUp = 0x74,
    kVK_ForwardDelete = 0x75,
    kVK_F4 = 0x76,
    kVK_End = 0x77,
    kVK_F2 = 0x78,
    kVK_PageDown = 0x79,
    kVK_F1 = 0x7A,
    kVK_LeftArrow = 0x7B,
    kVK_RightArrow = 0x7C,
    kVK_DownArrow = 0x7D,
    kVK_UpArrow = 0x7E,
};

ImGuiKey map_macos_key(unsigned short keyCode, NSString* chars) {
    switch (keyCode) {
        case kVK_Tab: return ImGuiKey_Tab;
        case kVK_LeftArrow: return ImGuiKey_LeftArrow;
        case kVK_RightArrow: return ImGuiKey_RightArrow;
        case kVK_UpArrow: return ImGuiKey_UpArrow;
        case kVK_DownArrow: return ImGuiKey_DownArrow;
        case kVK_PageUp: return ImGuiKey_PageUp;
        case kVK_PageDown: return ImGuiKey_PageDown;
        case kVK_Home: return ImGuiKey_Home;
        case kVK_End: return ImGuiKey_End;
        case kVK_Help: return ImGuiKey_Insert;
        case kVK_ForwardDelete: return ImGuiKey_Delete;
        case kVK_Delete: return ImGuiKey_Backspace;
        case kVK_Space: return ImGuiKey_Space;
        case kVK_Return: return ImGuiKey_Enter;
        case kVK_ANSI_KeypadEnter: return ImGuiKey_KeypadEnter;
        case kVK_Escape: return ImGuiKey_Escape;
        case kVK_F1: return ImGuiKey_F1;
        case kVK_F2: return ImGuiKey_F2;
        case kVK_F3: return ImGuiKey_F3;
        case kVK_F4: return ImGuiKey_F4;
        case kVK_F5: return ImGuiKey_F5;
        case kVK_F6: return ImGuiKey_F6;
        case kVK_F7: return ImGuiKey_F7;
        case kVK_F8: return ImGuiKey_F8;
        case kVK_F9: return ImGuiKey_F9;
        case kVK_F10: return ImGuiKey_F10;
        case kVK_F11: return ImGuiKey_F11;
        case kVK_F12: return ImGuiKey_F12;
        case kVK_ANSI_Keypad0: return ImGuiKey_Keypad0;
        case kVK_ANSI_Keypad1: return ImGuiKey_Keypad1;
        case kVK_ANSI_Keypad2: return ImGuiKey_Keypad2;
        case kVK_ANSI_Keypad3: return ImGuiKey_Keypad3;
        case kVK_ANSI_Keypad4: return ImGuiKey_Keypad4;
        case kVK_ANSI_Keypad5: return ImGuiKey_Keypad5;
        case kVK_ANSI_Keypad6: return ImGuiKey_Keypad6;
        case kVK_ANSI_Keypad7: return ImGuiKey_Keypad7;
        case kVK_ANSI_Keypad8: return ImGuiKey_Keypad8;
        case kVK_ANSI_Keypad9: return ImGuiKey_Keypad9;
        default: break;
    }

    if (chars.length > 0) {
        const unichar uc = [[chars uppercaseString] characterAtIndex:0];
        if (uc >= 'A' && uc <= 'Z') {
            return static_cast<ImGuiKey>(ImGuiKey_A + (uc - 'A'));
        }
        if (uc >= '0' && uc <= '9') {
            return static_cast<ImGuiKey>(ImGuiKey_0 + (uc - '0'));
        }
        switch (uc) {
            case ';': return ImGuiKey_Semicolon;
            case '=': return ImGuiKey_Equal;
            case ',': return ImGuiKey_Comma;
            case '-': return ImGuiKey_Minus;
            case '.': return ImGuiKey_Period;
            case '/': return ImGuiKey_Slash;
            case '`': return ImGuiKey_GraveAccent;
            case '[': return ImGuiKey_LeftBracket;
            case '\\': return ImGuiKey_Backslash;
            case ']': return ImGuiKey_RightBracket;
            case '\'': return ImGuiKey_Apostrophe;
            default: break;
        }
    }
    return ImGuiKey_None;
}

std::string map_rom_key_name(unsigned short keyCode, NSString* chars) {
    switch (keyCode) {
        case kVK_Escape: return "ESCAPE";
        case kVK_Tab: return "TAB";
        case kVK_Return:
        case kVK_ANSI_KeypadEnter: return "ENTER";
        case kVK_Delete: return "BACK";
        case kVK_ForwardDelete: return "DELETE";
        case kVK_Help: return "INSERT";
        case kVK_Home: return "HOME";
        case kVK_End: return "END";
        case kVK_PageUp: return "PAGEUP";
        case kVK_PageDown: return "PAGEDOWN";
        case kVK_LeftArrow: return "LEFT";
        case kVK_RightArrow: return "RIGHT";
        case kVK_UpArrow: return "UP";
        case kVK_DownArrow: return "DOWN";
        case kVK_ANSI_Keypad0: return "NUMPAD0";
        case kVK_ANSI_Keypad1: return "NUMPAD1";
        case kVK_ANSI_Keypad2: return "NUMPAD2";
        case kVK_ANSI_Keypad3: return "NUMPAD3";
        case kVK_ANSI_Keypad4: return "NUMPAD4";
        case kVK_ANSI_Keypad5: return "NUMPAD5";
        case kVK_ANSI_Keypad6: return "NUMPAD6";
        case kVK_ANSI_Keypad7: return "NUMPAD7";
        case kVK_ANSI_Keypad8: return "NUMPAD8";
        case kVK_ANSI_Keypad9: return "NUMPAD9";
        case kVK_F1: return "F1";
        case kVK_F2: return "F2";
        case kVK_F3: return "F3";
        case kVK_F4: return "F4";
        case kVK_F5: return "F5";
        case kVK_F6: return "F6";
        case kVK_F7: return "F7";
        case kVK_F8: return "F8";
        case kVK_F9: return "F9";
        case kVK_F10: return "F10";
        case kVK_F11: return "F11";
        case kVK_F12: return "F12";
        case kVK_Space: return "SPACE";
        default: break;
    }
    if (chars.length > 0) {
        NSString* up = [chars uppercaseString];
        const unichar uc = [up characterAtIndex:0];
        if (uc >= 'A' && uc <= 'Z') {
            return std::string(1, static_cast<char>(uc));
        }
        if (uc >= '0' && uc <= '9') {
            return "D" + std::string(1, static_cast<char>(uc));
        }
    }
    return {};
}

void push_input_event(const QueuedInput& ev) {
    std::lock_guard<std::mutex> lock(g_input_mutex);
    if (g_input_queue.size() < 512) {
        g_input_queue.push_back(ev);
    }
}

enum class OverlayTheme : int {
    Dark = 0,
    TartarusGold = 1,
    Underworld = 2,
    Light = 3,
};

OverlayTheme g_current_theme = OverlayTheme::Dark;

struct ThemeEntry {
    OverlayTheme theme;
    const char* key;
    const char* label;
};

constexpr ThemeEntry kThemes[] = {
    {OverlayTheme::Dark, "dark", "Dark"},
    {OverlayTheme::TartarusGold, "gold", "Tartarus Gold"},
    {OverlayTheme::Underworld, "underworld", "Underworld"},
    {OverlayTheme::Light, "light", "Light"},
};

std::filesystem::path theme_config_path() {
    return rom::resolve_profile_paths().config / "tartarus_overlay_theme.txt";
}

OverlayTheme load_saved_theme() {
    std::ifstream in(theme_config_path());
    if (!in.is_open()) {
        in.open(rom::resolve_profile_paths().config / "olympus_overlay_theme.txt");
    }
    std::string key;
    if (!(in >> key)) {
        return OverlayTheme::Dark;
    }
    for (const auto& entry : kThemes) {
        if (key == entry.key) {
            return entry.theme;
        }
    }
    return OverlayTheme::Dark;
}

void save_theme(OverlayTheme theme) {
    const std::filesystem::path path = theme_config_path();
    std::error_code ec;
    std::filesystem::create_directories(path.parent_path(), ec);
    std::ofstream out(path, std::ios::trunc);
    if (!out.is_open()) {
        return;
    }
    for (const auto& entry : kThemes) {
        if (entry.theme == theme) {
            out << entry.key << '\n';
            return;
        }
    }
}

void apply_overlay_theme(OverlayTheme theme) {
    g_current_theme = theme;
    ImGuiStyle& style = ImGui::GetStyle();
    if (theme == OverlayTheme::Light) {
        ImGui::StyleColorsLight();
    } else {
        ImGui::StyleColorsDark();
    }

    style.WindowRounding = 6.0f;
    style.FrameRounding = 4.0f;
    style.GrabRounding = 4.0f;
    style.PopupRounding = 6.0f;
    style.WindowBorderSize = 1.0f;
    style.FrameBorderSize = 0.0f;

    ImVec4* c = style.Colors;
    ImVec4 accent{};
    if (theme == OverlayTheme::Light) {
        c[ImGuiCol_WindowBg] = ImVec4(0.96f, 0.96f, 0.97f, 0.97f);
        c[ImGuiCol_MenuBarBg] = ImVec4(0.92f, 0.93f, 0.95f, 0.98f);
        c[ImGuiCol_TitleBg] = ImVec4(0.90f, 0.91f, 0.93f, 1.0f);
        c[ImGuiCol_TitleBgActive] = ImVec4(0.84f, 0.86f, 0.90f, 1.0f);
        c[ImGuiCol_PopupBg] = ImVec4(0.98f, 0.98f, 0.99f, 0.98f);
        c[ImGuiCol_Border] = ImVec4(0.0f, 0.0f, 0.0f, 0.10f);
        c[ImGuiCol_FrameBg] = ImVec4(0.88f, 0.89f, 0.92f, 1.0f);
        c[ImGuiCol_FrameBgHovered] = ImVec4(0.83f, 0.85f, 0.89f, 1.0f);
        c[ImGuiCol_Button] = ImVec4(0.86f, 0.88f, 0.91f, 1.0f);
        accent = ImVec4(0.20f, 0.45f, 0.82f, 1.0f);
    } else {
        if (theme == OverlayTheme::Underworld) {
            c[ImGuiCol_WindowBg] = ImVec4(0.07f, 0.09f, 0.10f, 0.95f);
            c[ImGuiCol_MenuBarBg] = ImVec4(0.09f, 0.11f, 0.12f, 0.97f);
            c[ImGuiCol_TitleBg] = ImVec4(0.09f, 0.12f, 0.13f, 1.0f);
            accent = ImVec4(0.20f, 0.68f, 0.56f, 1.0f);
        } else if (theme == OverlayTheme::TartarusGold) {
            c[ImGuiCol_WindowBg] = ImVec4(0.09f, 0.09f, 0.11f, 0.95f);
            c[ImGuiCol_MenuBarBg] = ImVec4(0.11f, 0.11f, 0.13f, 0.97f);
            c[ImGuiCol_TitleBg] = ImVec4(0.12f, 0.12f, 0.14f, 1.0f);
            accent = ImVec4(0.78f, 0.60f, 0.25f, 1.0f);
        } else {
            c[ImGuiCol_WindowBg] = ImVec4(0.09f, 0.10f, 0.12f, 0.95f);
            c[ImGuiCol_MenuBarBg] = ImVec4(0.11f, 0.12f, 0.14f, 0.97f);
            c[ImGuiCol_TitleBg] = ImVec4(0.11f, 0.12f, 0.15f, 1.0f);
            accent = ImVec4(0.24f, 0.52f, 0.88f, 1.0f);
        }
        c[ImGuiCol_PopupBg] = c[ImGuiCol_WindowBg];
        c[ImGuiCol_Border] = ImVec4(1.0f, 1.0f, 1.0f, 0.08f);
        c[ImGuiCol_FrameBg] = ImVec4(0.16f, 0.17f, 0.20f, 1.0f);
        c[ImGuiCol_FrameBgHovered] = ImVec4(0.21f, 0.23f, 0.27f, 1.0f);
        c[ImGuiCol_Button] = ImVec4(0.18f, 0.19f, 0.23f, 1.0f);
    }

    c[ImGuiCol_TitleBgActive] =
        ImVec4(accent.x * 0.45f + (theme == OverlayTheme::Light ? 0.50f : 0.06f),
               accent.y * 0.45f + (theme == OverlayTheme::Light ? 0.50f : 0.06f),
               accent.z * 0.45f + (theme == OverlayTheme::Light ? 0.50f : 0.07f), 1.0f);
    c[ImGuiCol_Header] = ImVec4(accent.x, accent.y, accent.z, theme == OverlayTheme::Light ? 0.22f : 0.30f);
    c[ImGuiCol_HeaderHovered] = ImVec4(accent.x, accent.y, accent.z, theme == OverlayTheme::Light ? 0.34f : 0.48f);
    c[ImGuiCol_HeaderActive] = ImVec4(accent.x, accent.y, accent.z, 0.72f);
    c[ImGuiCol_ButtonHovered] = ImVec4(accent.x, accent.y, accent.z, 0.82f);
    c[ImGuiCol_ButtonActive] = accent;
    c[ImGuiCol_CheckMark] = accent;
    c[ImGuiCol_SliderGrab] = accent;
    c[ImGuiCol_SliderGrabActive] = accent;
    c[ImGuiCol_FrameBgActive] = ImVec4(accent.x, accent.y, accent.z, 0.35f);
    c[ImGuiCol_Tab] = ImVec4(accent.x, accent.y, accent.z, 0.25f);
    c[ImGuiCol_TabHovered] = ImVec4(accent.x, accent.y, accent.z, 0.65f);
    c[ImGuiCol_TabSelected] = ImVec4(accent.x, accent.y, accent.z, 0.85f);
}

void ensure_imgui_context_locked() {
    if (g_imgui_ctx) {
        ImGui::SetCurrentContext(g_imgui_ctx);
        return;
    }
    IMGUI_CHECKVERSION();
    g_imgui_ctx = ImGui::CreateContext();
    ImGui::SetCurrentContext(g_imgui_ctx);
    ImGuiIO& io = ImGui::GetIO();
    // Store ImGui layout in Tartarus profile config to avoid polluting game working directory.
    static std::string s_ini_path;
    const std::filesystem::path ini_path = rom::resolve_profile_paths().config / "tartarus_imgui.ini";
    std::error_code ini_ec;
    std::filesystem::create_directories(ini_path.parent_path(), ini_ec);
    s_ini_path = ini_path.string();
    io.IniFilename = s_ini_path.c_str();
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard;
    static const char* kFontCandidates[] = {
        "/System/Library/Fonts/HelveticaNeue.ttc",
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/Supplemental/Arial.ttf",
    };
    bool loaded_ttf = false;
    for (const char* path : kFontCandidates) {
        if (access(path, R_OK) != 0) continue;
        ImFontConfig font_cfg;
        font_cfg.FontNo = 0;
        font_cfg.OversampleH = 2;
        font_cfg.OversampleV = 2;
        font_cfg.PixelSnapH = true;
        font_cfg.RasterizerDensity = 2.0f;
        if (io.Fonts->AddFontFromFileTTF(path, 16.0f, &font_cfg) != nullptr) {
            log_fmt("Loaded ImGui font: %s (16pt @ 2x density)", path);
            loaded_ttf = true;
            break;
        }
    }
    if (!loaded_ttf) {
        ImFontConfig fallback_cfg;
        fallback_cfg.SizePixels = 13.0f;
        fallback_cfg.RasterizerDensity = 2.0f;
        io.Fonts->AddFontDefault(&fallback_cfg);
        log_fmt("Loaded default ImGui font (13pt @ 2x density)");
    }
    apply_overlay_theme(load_saved_theme());
}

void drain_queued_inputs_to_imgui_locked() {
    std::vector<QueuedInput> events;
    {
        std::lock_guard<std::mutex> lock(g_input_mutex);
        events.swap(g_input_queue);
    }

    ImGuiIO& io = ImGui::GetIO();
    for (const auto& ev : events) {
        switch (ev.type) {
            case QueuedInput::Type::MousePos:
                io.AddMousePosEvent(ev.x, ev.y);
                break;
            case QueuedInput::Type::MouseButton:
                io.AddMouseButtonEvent(ev.button, ev.down);
                break;
            case QueuedInput::Type::MouseWheel:
                io.AddMouseWheelEvent(ev.x, ev.y);
                break;
            case QueuedInput::Type::Key:
                if (ev.imgui_key != ImGuiKey_None) {
                    io.AddKeyEvent(ev.imgui_key, ev.down);
                }
                break;
            case QueuedInput::Type::Char:
                io.AddInputCharacter(ev.ch);
                break;
            case QueuedInput::Type::Modifiers:
                io.AddKeyEvent(ImGuiMod_Shift, ev.shift);
                io.AddKeyEvent(ImGuiMod_Ctrl, ev.ctrl);
                io.AddKeyEvent(ImGuiMod_Alt, ev.alt);
                io.AddKeyEvent(ImGuiMod_Super, ev.cmd);
                break;
        }
    }
}

void update_imgui_io_metrics_locked(float dt_sec) {
    ImGuiIO& io = ImGui::GetIO();
    const float w = g_display_w.load();
    const float h = g_display_h.load();
    const float sx = g_fb_scale_x.load();
    const float sy = g_fb_scale_y.load();
    io.DisplaySize = ImVec2(w > 0.0f ? w : 1280.0f, h > 0.0f ? h : 720.0f);
    io.DisplayFramebufferScale = ImVec2(sx > 0.0f ? sx : 1.0f, sy > 0.0f ? sy : 1.0f);
    io.DeltaTime = dt_sec > 0.0001f && dt_sec < 0.5f ? dt_sec : (1.0f / 60.0f);
}

bool ensure_metal_backend_initialized_locked() {
    ensure_imgui_context_locked();
    if (!g_imgui_metal_initialized.load() && g_metal_device) {
        if (ImGui_ImplMetal_Init(g_metal_device)) {
            ImGui_ImplMetal_CreateFontsTexture(g_metal_device);
            g_imgui_metal_initialized.store(true);
        }
    }
    return g_imgui_metal_initialized.load();
}

void render_snapshot_on_command_buffer(id<MTLCommandBuffer> cmdBuf, id<MTLDrawable> drawable) {
    if (!cmdBuf || !drawable || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
        return;
    }
    id<CAMetalDrawable> metalDrawable = static_cast<id<CAMetalDrawable>>(drawable);
    id<MTLTexture> targetTex = metalDrawable.texture;
    if (!targetTex) return;

    // Initialize ImGui Metal backend + font atlas on the RenderThread before any Lua ImGui frame runs.
    if (!g_imgui_metal_initialized.load() && g_metal_device) {
        std::lock_guard<std::mutex> lock(g_imgui_mutex);
        ensure_metal_backend_initialized_locked();
    }

    // Fallback overlay frame during early splash/loading before Lua starts ticking.
    const bool open = g_overlay_open.load();
    if (open) {
        std::unique_lock<std::mutex> lock(g_imgui_mutex, std::try_to_lock);
        const auto now = std::chrono::steady_clock::now();
        if (lock.owns_lock() &&
            (!g_has_lua_tick ||
             std::chrono::duration_cast<std::chrono::milliseconds>(now - g_last_lua_tick).count() > 150) &&
            ensure_metal_backend_initialized_locked()) {
            update_imgui_io_metrics_locked(1.0f / 60.0f);
            drain_queued_inputs_to_imgui_locked();
            ImGui::NewFrame();
            if (ImGui::BeginMainMenuBar()) {
                ImGui::TextUnformatted("Tartarus — waiting for game scripts...");
                ImGui::SameLine(ImGui::GetWindowWidth() - 220.0f);
                ImGui::TextDisabled("Cmd+M / Option+M: Close");
                ImGui::EndMainMenuBar();
            }
            ImGui::Render();
            std::lock_guard<std::mutex> snap_lock(g_snapshot_mutex);
            g_latest_snapshot.capture_from(ImGui::GetDrawData());
        }
    }

    DrawDataSnapshot frame_to_draw;
    {
        std::lock_guard<std::mutex> snap_lock(g_snapshot_mutex);
        if (!g_latest_snapshot.data.Valid || g_latest_snapshot.data.CmdListsCount == 0) {
            return;
        }
        frame_to_draw.capture_from(&g_latest_snapshot.data);
        if (!open) {
            // Clear stale closed-state snapshot once consumed.
            g_latest_snapshot.clear();
        }
    }

    std::unique_lock<std::mutex> lock(g_imgui_mutex, std::try_to_lock);
    if (!lock.owns_lock() || !ensure_metal_backend_initialized_locked()) {
        return;
    }

    MTLRenderPassDescriptor* passDesc = [MTLRenderPassDescriptor renderPassDescriptor];
    passDesc.colorAttachments[0].texture = targetTex;
    passDesc.colorAttachments[0].loadAction = MTLLoadActionLoad;
    passDesc.colorAttachments[0].storeAction = MTLStoreActionStore;

    if (frame_to_draw.data.DisplaySize.x > 0.0f && frame_to_draw.data.DisplaySize.y > 0.0f) {
        frame_to_draw.data.FramebufferScale.x = static_cast<float>(targetTex.width) / frame_to_draw.data.DisplaySize.x;
        frame_to_draw.data.FramebufferScale.y = static_cast<float>(targetTex.height) / frame_to_draw.data.DisplaySize.y;
    }

    ImGui_ImplMetal_NewFrame(passDesc);
    id<MTLRenderCommandEncoder> encoder = [cmdBuf renderCommandEncoderWithDescriptor:passDesc];
    if (encoder) {
        ImGui_ImplMetal_RenderDrawData(&frame_to_draw.data, cmdBuf, encoder);
        [encoder endEncoding];
    }
}

id swizzled_nextDrawable(id self, SEL _cmd) {
    using Fn = id (*)(id, SEL);
    id drawable = reinterpret_cast<Fn>(g_orig_nextDrawable)(self, _cmd);
    if (drawable && [self isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer* layer = static_cast<CAMetalLayer*>(self);
        g_metal_layer_ptr.store((__bridge void*)layer);
        if (!g_metal_device && layer.device) {
            g_metal_device = static_cast<id<MTLDevice>>(CFRetain((__bridge CFTypeRef)layer.device));
            g_metal_ready.store(true);
            log_fmt("Captured Metal device=%p", (__bridge void*)g_metal_device);
        }
        if ([drawable conformsToProtocol:@protocol(CAMetalDrawable)]) {
            id<MTLTexture> tex = [static_cast<id<CAMetalDrawable>>(drawable) texture];
            if (tex && tex.width > 0 && tex.height > 0) {
                const float tex_w = static_cast<float>(tex.width);
                const float tex_h = static_cast<float>(tex.height);
                const CGRect lbounds = layer.bounds;
                const float cs = layer.contentsScale > 0.0 ? static_cast<float>(layer.contentsScale) : 1.0f;
                float disp_w = static_cast<float>(lbounds.size.width);
                float disp_h = static_cast<float>(lbounds.size.height);
                if (disp_w <= 0.0f || disp_h <= 0.0f) {
                    disp_w = tex_w / cs;
                    disp_h = tex_h / cs;
                }
                const float fb_sx = tex_w / disp_w;
                const float fb_sy = tex_h / disp_h;
                g_display_w.store(disp_w);
                g_display_h.store(disp_h);
                g_fb_scale_x.store(fb_sx);
                g_fb_scale_y.store(fb_sy);

                static std::atomic<NSUInteger> s_last_tw{0};
                static std::atomic<NSUInteger> s_last_th{0};
                static std::atomic<int> s_last_dw{0};
                static std::atomic<int> s_last_dh{0};
                const int dw_i = static_cast<int>(disp_w);
                const int dh_i = static_cast<int>(disp_h);
                if (s_last_tw.exchange(tex.width) != tex.width ||
                    s_last_th.exchange(tex.height) != tex.height ||
                    s_last_dw.exchange(dw_i) != dw_i ||
                    s_last_dh.exchange(dh_i) != dh_i) {
                    log_fmt("Metal surface: tex=%lux%lu layer=%.0fx%.0f contentsScale=%.2f -> display=%.0fx%.0f fb_scale=%.2fx%.2f",
                            static_cast<unsigned long>(tex.width),
                            static_cast<unsigned long>(tex.height),
                            static_cast<double>(lbounds.size.width),
                            static_cast<double>(lbounds.size.height),
                            cs, disp_w, disp_h, fb_sx, fb_sy);
                }
            }
        }
    }
    return drawable;
}

void swizzled_presentDrawable(id self, SEL _cmd, id<MTLDrawable> drawable) {
    render_snapshot_on_command_buffer(static_cast<id<MTLCommandBuffer>>(self), drawable);
    using Fn = void (*)(id, SEL, id<MTLDrawable>);
    reinterpret_cast<Fn>(g_orig_presentDrawable)(self, _cmd, drawable);
}

void swizzled_presentDrawableAtTime(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval time) {
    render_snapshot_on_command_buffer(static_cast<id<MTLCommandBuffer>>(self), drawable);
    using Fn = void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval);
    reinterpret_cast<Fn>(g_orig_presentDrawableAtTime)(self, _cmd, drawable, time);
}

void swizzled_presentDrawableAfterMin(id self, SEL _cmd, id<MTLDrawable> drawable, CFTimeInterval duration) {
    render_snapshot_on_command_buffer(static_cast<id<MTLCommandBuffer>>(self), drawable);
    using Fn = void (*)(id, SEL, id<MTLDrawable>, CFTimeInterval);
    reinterpret_cast<Fn>(g_orig_presentDrawableAfterMin)(self, _cmd, drawable, duration);
}

bool swizzle_method(Class cls, SEL sel, IMP replacement, IMP* out_orig) {
    if (!cls) return false;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return false;
    *out_orig = method_setImplementation(m, replacement);
    return *out_orig != nullptr;
}

NSView* find_view_for_layer(NSView* root, void* target_layer) {
    if (!root || !target_layer) return nil;
    if ((__bridge void*)root.layer == target_layer) {
        return root;
    }
    for (NSView* sub in root.subviews) {
        if (NSView* match = find_view_for_layer(sub, target_layer)) {
            return match;
        }
    }
    return nil;
}

void install_event_monitor_on_main_thread() {
    if (g_event_monitor) return;
    const NSEventMask mask =
        NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged |
        NSEventMaskMouseMoved | NSEventMaskLeftMouseDragged | NSEventMaskRightMouseDragged |
        NSEventMaskOtherMouseDragged | NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp |
        NSEventMaskRightMouseDown | NSEventMaskRightMouseUp | NSEventMaskOtherMouseDown |
        NSEventMaskOtherMouseUp | NSEventMaskScrollWheel;

    g_event_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent*(NSEvent* event) {
        const NSEventType type = event.type;
        const NSEventModifierFlags flags = event.modifierFlags;
        const bool shift = (flags & NSEventModifierFlagShift) != 0;
        const bool ctrl = (flags & NSEventModifierFlagControl) != 0;
        const bool alt = (flags & NSEventModifierFlagOption) != 0;
        const bool cmd = (flags & NSEventModifierFlagCommand) != 0;

        if (type == NSEventTypeKeyDown || type == NSEventTypeKeyUp) {
            const bool is_down = (type == NSEventTypeKeyDown);
            const unsigned short kc = event.keyCode;
            NSString* charsNoMod = event.charactersIgnoringModifiers;

            if (is_down && !event.isARepeat) {
                const bool is_f1 = (kc == kVK_F1);
                const bool is_f2 = (kc == kVK_F2);
                const bool is_insert = (kc == kVK_Help);
                const bool is_m = (kc == kVK_ANSI_M || [[charsNoMod lowercaseString] isEqualToString:@"m"]);
                const bool is_cmd_m = cmd && is_m;
                const bool is_opt_m = alt && is_m;
                if (is_f1 || is_f2 || is_insert || is_cmd_m || is_opt_m) {
                    toggle_overlay();
                    return nil;
                }

                if (!g_overlay_open.load()) {
                    const std::string rom_key = map_rom_key_name(kc, charsNoMod);
                    if (!rom_key.empty()) {
                        rom::dispatch_key_event(rom_key, shift, ctrl, alt, cmd);
                    }
                }
            }

            if (g_overlay_open.load()) {
                QueuedInput mod_ev;
                mod_ev.type = QueuedInput::Type::Modifiers;
                mod_ev.shift = shift;
                mod_ev.ctrl = ctrl;
                mod_ev.alt = alt;
                mod_ev.cmd = cmd;
                push_input_event(mod_ev);

                QueuedInput kev;
                kev.type = QueuedInput::Type::Key;
                kev.down = is_down;
                kev.imgui_key = map_macos_key(kc, charsNoMod);
                push_input_event(kev);

                if (is_down && event.characters.length > 0 && !cmd && !ctrl) {
                    for (NSUInteger i = 0; i < event.characters.length; ++i) {
                        const unichar uc = [event.characters characterAtIndex:i];
                        if (uc >= 0x20 && uc != 0x7F && (uc < 0xF700 || uc > 0xF8FF)) {
                            QueuedInput cev;
                            cev.type = QueuedInput::Type::Char;
                            cev.ch = static_cast<unsigned int>(uc);
                            push_input_event(cev);
                        }
                    }
                }
                return nil;
            }
            return event;
        }

        if (type == NSEventTypeFlagsChanged) {
            if (g_overlay_open.load()) {
                QueuedInput mod_ev;
                mod_ev.type = QueuedInput::Type::Modifiers;
                mod_ev.shift = shift;
                mod_ev.ctrl = ctrl;
                mod_ev.alt = alt;
                mod_ev.cmd = cmd;
                push_input_event(mod_ev);
            }
            return event;
        }

        if (!g_overlay_open.load()) {
            return event;
        }

        // Convert AppKit bottom-left window coordinates to top-left ImGui coordinates.
        NSWindow* win = event.window ? event.window : ([NSApp keyWindow] ? [NSApp keyWindow] : [NSApp mainWindow]);
        NSView* view = win ? find_view_for_layer(win.contentView, g_metal_layer_ptr.load()) : nil;
        if (!view && win) {
            view = win.contentView;
        }
        if (view && view.window) {
            const NSPoint winPt = (event.window == view.window)
                                      ? event.locationInWindow
                                      : [view.window convertPointFromScreen:[NSEvent mouseLocation]];
            const NSPoint pt = [view convertPoint:winPt fromView:nil];
            const NSRect bounds = view.bounds;
            const float bw = static_cast<float>(bounds.size.width);
            const float bh = static_cast<float>(bounds.size.height);
            const float dw = g_display_w.load();
            const float dh = g_display_h.load();
            if (bw > 0.0f && bh > 0.0f && dw > 0.0f && dh > 0.0f) {
                const float y_top = view.isFlipped ? static_cast<float>(pt.y)
                                                   : static_cast<float>(bounds.size.height - pt.y);
                QueuedInput mev;
                mev.type = QueuedInput::Type::MousePos;
                mev.x = (static_cast<float>(pt.x) / bw) * dw;
                mev.y = (y_top / bh) * dh;
                push_input_event(mev);
            }
        }

        switch (type) {
            case NSEventTypeLeftMouseDown:
            case NSEventTypeLeftMouseUp:
                push_input_event(QueuedInput{QueuedInput::Type::MouseButton, 0, 0, 0, type == NSEventTypeLeftMouseDown});
                return nil;
            case NSEventTypeRightMouseDown:
            case NSEventTypeRightMouseUp:
                push_input_event(QueuedInput{QueuedInput::Type::MouseButton, 0, 0, 1, type == NSEventTypeRightMouseDown});
                return nil;
            case NSEventTypeOtherMouseDown:
            case NSEventTypeOtherMouseUp:
                push_input_event(QueuedInput{QueuedInput::Type::MouseButton, 0, 0, 2, type == NSEventTypeOtherMouseDown});
                return nil;
            case NSEventTypeScrollWheel: {
                QueuedInput wev;
                wev.type = QueuedInput::Type::MouseWheel;
                wev.x = static_cast<float>(event.scrollingDeltaX) * (event.hasPreciseScrollingDeltas ? 0.05f : 0.25f);
                wev.y = static_cast<float>(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.05f : 0.25f);
                push_input_event(wev);
                return nil;
            }
            case NSEventTypeMouseMoved:
            case NSEventTypeLeftMouseDragged:
            case NSEventTypeRightMouseDragged:
            case NSEventTypeOtherMouseDragged:
                return nil;
            default:
                return event;
        }
    }];
}

}  // namespace

bool is_overlay_open() {
    return g_overlay_open.load();
}

void set_overlay_open(bool open) {
    const bool prev = g_overlay_open.exchange(open);
    if (prev != open) {
        log_fmt("Overlay toggled: %s", open ? "OPEN" : "CLOSED");
        dispatch_async(dispatch_get_main_queue(), ^{
            if (open) {
                [NSCursor unhide];
                [[NSCursor arrowCursor] set];
            }
        });
    }
}

void toggle_overlay() {
    set_overlay_open(!g_overlay_open.load());
}

void tick_overlay_on_lua_thread(lua_State* L) {
    if (!L || !g_installed.load()) {
        return;
    }

    // Drain any hotkey presses queued from NSEvent monitor even while overlay is closed.
    rom::drain_pending_inputs(L);

    if (!g_metal_ready.load() || !g_imgui_metal_initialized.load()) {
        return;
    }

    const bool open = g_overlay_open.load();
    static thread_local auto s_prev_time = std::chrono::steady_clock::now();
    const auto now = std::chrono::steady_clock::now();
    const float dt = std::chrono::duration<float>(now - s_prev_time).count();
    s_prev_time = now;

    {
        std::lock_guard<std::mutex> lock(g_imgui_mutex);
        ensure_imgui_context_locked();
        if (!g_imgui_metal_initialized.load()) {
            return;
        }

        g_last_lua_tick = now;
        g_has_lua_tick = true;

        update_imgui_io_metrics_locked(dt);
        drain_queued_inputs_to_imgui_locked();

        ImGui::NewFrame();
        rom::run_gui_callbacks(L, open);
        ImGui::Render();

        std::lock_guard<std::mutex> snap_lock(g_snapshot_mutex);
        g_latest_snapshot.capture_from(ImGui::GetDrawData());
    }
}

bool install_metal_hooks() {
    if (const char* disabled = std::getenv("HELL2MODDING_DISABLE_METAL"); disabled && disabled[0] == '1') {
        log_fmt("Metal overlay hooks disabled via HELL2MODDING_DISABLE_METAL=1");
        return false;
    }

    Class metalLayerCls = NSClassFromString(@"CAMetalLayer");
    if (!metalLayerCls) {
        log_fmt("CAMetalLayer unavailable; skipping Metal overlay hooks");
        return false;
    }

    id<MTLDevice> probeDevice = MTLCreateSystemDefaultDevice();
    if (!probeDevice) {
        log_fmt("MTLCreateSystemDefaultDevice returned nil; skipping Metal overlay hooks");
        return false;
    }

    @autoreleasepool {
        id<MTLCommandQueue> queue = [probeDevice newCommandQueue];
        id<MTLCommandBuffer> probeCmdBuf = queue ? [queue commandBuffer] : nil;
        Class cmdBufCls = probeCmdBuf ? [probeCmdBuf class] : Nil;

        const bool layer_ok = swizzle_method(metalLayerCls, @selector(nextDrawable),
                                             reinterpret_cast<IMP>(swizzled_nextDrawable), &g_orig_nextDrawable);
        const bool present_ok = cmdBufCls && swizzle_method(cmdBufCls, @selector(presentDrawable:),
                                                            reinterpret_cast<IMP>(swizzled_presentDrawable),
                                                            &g_orig_presentDrawable);
        if (cmdBufCls) {
            swizzle_method(cmdBufCls, @selector(presentDrawable:atTime:),
                           reinterpret_cast<IMP>(swizzled_presentDrawableAtTime), &g_orig_presentDrawableAtTime);
            swizzle_method(cmdBufCls, @selector(presentDrawable:afterMinimumDuration:),
                           reinterpret_cast<IMP>(swizzled_presentDrawableAfterMin), &g_orig_presentDrawableAfterMin);
        }

        if (!layer_ok || !present_ok) {
            log_fmt("warning: Metal swizzle incomplete (layer=%d present=%d cmdBufCls=%s)",
                    layer_ok ? 1 : 0, present_ok ? 1 : 0,
                    cmdBufCls ? class_getName(cmdBufCls) : "<nil>");
            return false;
        }

        g_metal_device = static_cast<id<MTLDevice>>(CFRetain((__bridge CFTypeRef)probeDevice));
        g_metal_ready.store(true);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        install_event_monitor_on_main_thread();
    });

    g_installed.store(true);
    log_fmt("Overlay ready (press Cmd+M, Option+M, F2, or Fn+F1)");
    return true;
}

void draw_theme_menu() {
    if (ImGui::BeginMenu("Theme")) {
        for (const auto& entry : kThemes) {
            if (ImGui::MenuItem(entry.label, nullptr, g_current_theme == entry.theme)) {
                apply_overlay_theme(entry.theme);
                save_theme(entry.theme);
            }
        }
        ImGui::EndMenu();
    }
}

}  // namespace hell2modding::hooks
