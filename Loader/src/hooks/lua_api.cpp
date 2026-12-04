#include "lua_api.hpp"

#include "../mach_o/macho_scanner.hpp"

namespace hell2modding::lua {

LuaAPI g_lua{};

namespace {

template <typename Fn>
void bind_symbol(Fn& target, const char* name) {
    target = reinterpret_cast<Fn>(macho::resolve_symbol(name));
}

}  // namespace

bool load_lua_api() {
    g_lua = LuaAPI{};

    bind_symbol(g_lua.loadbufferx, "luaL_loadbufferx");
    bind_symbol(g_lua.pcallk, "lua_pcallk");
    bind_symbol(g_lua.close, "lua_close");
    bind_symbol(g_lua.gc, "lua_gc");
    bind_symbol(g_lua.error, "lua_error");

    bind_symbol(g_lua.gettop, "lua_gettop");
    bind_symbol(g_lua.settop, "lua_settop");
    bind_symbol(g_lua.absindex, "lua_absindex");
    bind_symbol(g_lua.pushvalue, "lua_pushvalue");
    bind_symbol(g_lua.remove, "lua_remove");
    bind_symbol(g_lua.type, "lua_type");
    bind_symbol(g_lua.isnumber, "lua_isnumber");
    bind_symbol(g_lua.isstring, "lua_isstring");

    bind_symbol(g_lua.pushnil, "lua_pushnil");
    bind_symbol(g_lua.pushboolean, "lua_pushboolean");
    bind_symbol(g_lua.pushinteger, "lua_pushinteger");
    bind_symbol(g_lua.pushnumber, "lua_pushnumber");
    bind_symbol(g_lua.pushlstring, "lua_pushlstring");
    bind_symbol(g_lua.pushstring, "lua_pushstring");
    bind_symbol(g_lua.pushcclosure, "lua_pushcclosure");
    bind_symbol(g_lua.pushlightuserdata, "lua_pushlightuserdata");

    bind_symbol(g_lua.tolstring, "lua_tolstring");
    bind_symbol(g_lua.toboolean, "lua_toboolean");
    bind_symbol(g_lua.tonumberx, "lua_tonumberx");
    bind_symbol(g_lua.tointegerx, "lua_tointegerx");
    bind_symbol(g_lua.touserdata, "lua_touserdata");
    bind_symbol(g_lua.newuserdata, "lua_newuserdata");

    bind_symbol(g_lua.createtable, "lua_createtable");
    bind_symbol(g_lua.getglobal, "lua_getglobal");
    bind_symbol(g_lua.setglobal, "lua_setglobal");
    bind_symbol(g_lua.getfield, "lua_getfield");
    bind_symbol(g_lua.setfield, "lua_setfield");
    bind_symbol(g_lua.gettable, "lua_gettable");
    bind_symbol(g_lua.settable, "lua_settable");
    bind_symbol(g_lua.rawget, "lua_rawget");
    bind_symbol(g_lua.rawset, "lua_rawset");
    bind_symbol(g_lua.rawgeti, "lua_rawgeti");
    bind_symbol(g_lua.rawseti, "lua_rawseti");
    bind_symbol(g_lua.rawlen, "lua_rawlen");
    bind_symbol(g_lua.next, "lua_next");
    bind_symbol(g_lua.getmetatable, "lua_getmetatable");
    bind_symbol(g_lua.setmetatable, "lua_setmetatable");
    bind_symbol(g_lua.setupvalue, "lua_setupvalue");

    bind_symbol(g_lua.ref, "luaL_ref");
    bind_symbol(g_lua.unref, "luaL_unref");

    return g_lua.loadbufferx != nullptr;
}

}  // namespace hell2modding::lua
