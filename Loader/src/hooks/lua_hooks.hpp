#pragma once

namespace hell2modding::hooks {

/// Resolves Lua symbols, initializes lovely-lib, and installs Dobby hooks on Lua VM entry points.
bool install_lua_hooks();

}  // namespace hell2modding::hooks
