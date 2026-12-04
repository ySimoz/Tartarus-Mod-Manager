#pragma once

struct lua_State;

namespace hell2modding::hooks {

/// Installs macOS Metal / AppKit swizzles and the NSEvent monitor for the ImGui overlay.
bool install_metal_hooks();

/// Returns true when the interactive ImGui overlay is visible.
bool is_overlay_open();

/// Sets overlay visibility explicitly.
void set_overlay_open(bool open);

/// Toggles overlay visibility and logs the transition.
void toggle_overlay();

/// Drives queued `rom.inputs` and builds an ImGui frame snapshot safely on the Lua thread.
void tick_overlay_on_lua_thread(lua_State* L);

/// Renders the persistent overlay theme selector inside the active ImGui main menu bar.
void draw_theme_menu();

}  // namespace hell2modding::hooks
