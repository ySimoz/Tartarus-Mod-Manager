#pragma once

#include <cstddef>
#include <cstdint>

struct lua_State;

namespace hell2modding::lua {

constexpr int LUA_OK = 0;
constexpr int LUA_MULTRET = -1;
constexpr int LUA_REGISTRYINDEX = -1001000;

constexpr int LUA_TNIL = 0;
constexpr int LUA_TBOOLEAN = 1;
constexpr int LUA_TLIGHTUSERDATA = 2;
constexpr int LUA_TNUMBER = 3;
constexpr int LUA_TSTRING = 4;
constexpr int LUA_TTABLE = 5;
constexpr int LUA_TFUNCTION = 6;
constexpr int LUA_TUSERDATA = 7;
constexpr int LUA_TTHREAD = 8;

inline constexpr int lua_upvalueindex(int i) {
    return LUA_REGISTRYINDEX - i;
}

using lua_CFunction = int (*)(lua_State* L);
using lua_Integer = ptrdiff_t;
using lua_Number = double;

struct LuaAPI {
    int (*loadbufferx)(lua_State* L, const char* buff, size_t sz, const char* name, const char* mode) = nullptr;
    int (*pcallk)(lua_State* L, int nargs, int nresults, int errfunc, int ctx, lua_CFunction k) = nullptr;
    void (*close)(lua_State* L) = nullptr;
    int (*gc)(lua_State* L, int what, int data) = nullptr;
    int (*error)(lua_State* L) = nullptr;

    int (*gettop)(lua_State* L) = nullptr;
    void (*settop)(lua_State* L, int idx) = nullptr;
    int (*absindex)(lua_State* L, int idx) = nullptr;
    void (*pushvalue)(lua_State* L, int idx) = nullptr;
    void (*remove)(lua_State* L, int idx) = nullptr;
    int (*type)(lua_State* L, int idx) = nullptr;
    int (*isnumber)(lua_State* L, int idx) = nullptr;
    int (*isstring)(lua_State* L, int idx) = nullptr;

    void (*pushnil)(lua_State* L) = nullptr;
    void (*pushboolean)(lua_State* L, int b) = nullptr;
    void (*pushinteger)(lua_State* L, lua_Integer n) = nullptr;
    void (*pushnumber)(lua_State* L, lua_Number n) = nullptr;
    const char* (*pushlstring)(lua_State* L, const char* s, size_t l) = nullptr;
    const char* (*pushstring)(lua_State* L, const char* s) = nullptr;
    void (*pushcclosure)(lua_State* L, lua_CFunction fn, int n) = nullptr;
    void (*pushlightuserdata)(lua_State* L, void* p) = nullptr;

    const char* (*tolstring)(lua_State* L, int idx, size_t* len) = nullptr;
    int (*toboolean)(lua_State* L, int idx) = nullptr;
    lua_Number (*tonumberx)(lua_State* L, int idx, int* isnum) = nullptr;
    lua_Integer (*tointegerx)(lua_State* L, int idx, int* isnum) = nullptr;
    void* (*touserdata)(lua_State* L, int idx) = nullptr;
    void* (*newuserdata)(lua_State* L, size_t sz) = nullptr;

    void (*createtable)(lua_State* L, int narr, int nrec) = nullptr;
    void (*getglobal)(lua_State* L, const char* name) = nullptr;
    void (*setglobal)(lua_State* L, const char* name) = nullptr;
    void (*getfield)(lua_State* L, int idx, const char* k) = nullptr;
    void (*setfield)(lua_State* L, int idx, const char* k) = nullptr;
    void (*gettable)(lua_State* L, int idx) = nullptr;
    void (*settable)(lua_State* L, int idx) = nullptr;
    void (*rawget)(lua_State* L, int idx) = nullptr;
    void (*rawset)(lua_State* L, int idx) = nullptr;
    void (*rawgeti)(lua_State* L, int idx, int n) = nullptr;
    void (*rawseti)(lua_State* L, int idx, int n) = nullptr;
    size_t (*rawlen)(lua_State* L, int idx) = nullptr;
    int (*next)(lua_State* L, int idx) = nullptr;
    int (*getmetatable)(lua_State* L, int objindex) = nullptr;
    int (*setmetatable)(lua_State* L, int objindex) = nullptr;
    const char* (*setupvalue)(lua_State* L, int funcindex, int n) = nullptr;

    int (*ref)(lua_State* L, int t) = nullptr;
    void (*unref)(lua_State* L, int t, int ref) = nullptr;

    bool has_full_api() const {
        return loadbufferx && pcallk && gettop && settop && pushvalue && remove && type
            && pushnil && pushboolean && pushinteger && pushlstring && pushstring
            && pushcclosure && tolstring && toboolean && createtable && getglobal
            && setglobal && getfield && setfield && rawgeti && rawseti && rawlen
            && next && setmetatable && setupvalue && ref && unref;
    }
};

extern LuaAPI g_lua;

/// Resolves Lua 5.2 C symbols from the host executable. Returns true if loadbufferx is present.
bool load_lua_api();

inline void lua_pop(lua_State* L, int n) {
    g_lua.settop(L, -n - 1);
}

inline void lua_newtable(lua_State* L) {
    g_lua.createtable(L, 0, 0);
}

inline void lua_pushcfunction(lua_State* L, lua_CFunction fn) {
    g_lua.pushcclosure(L, fn, 0);
}

inline int lua_pcall(lua_State* L, int nargs, int nresults, int errfunc) {
    return g_lua.pcallk(L, nargs, nresults, errfunc, 0, nullptr);
}

inline const char* lua_tostring(lua_State* L, int idx) {
    return g_lua.tolstring(L, idx, nullptr);
}

inline lua_Number lua_tonumber(lua_State* L, int idx) {
    return g_lua.tonumberx ? g_lua.tonumberx(L, idx, nullptr) : 0.0;
}

inline lua_Integer lua_tointeger(lua_State* L, int idx) {
    return g_lua.tointegerx ? g_lua.tointegerx(L, idx, nullptr) : 0;
}

}  // namespace hell2modding::lua
