#include "lua.h"
#include "lauxlib.h"

/* Lua 5.2 auxiliary helpers used by LPeg that Hades II does not export directly.
 * All underlying lua_* / luaL_* calls resolve dynamically from the host binary.
 */

int luaL_newmetatable(lua_State *L, const char *tname) {
    luaL_getmetatable(L, tname);  /* try registry.tname */
    if (!lua_isnil(L, -1)) {
        return 0;
    }
    lua_pop(L, 1);
    lua_newtable(L);
    lua_pushvalue(L, -1);
    lua_setfield(L, LUA_REGISTRYINDEX, tname);
    return 1;
}

void luaL_setmetatable(lua_State *L, const char *tname) {
    luaL_getmetatable(L, tname);
    lua_setmetatable(L, -2);
}

void *luaL_testudata(lua_State *L, int ud, const char *tname) {
    void *p = lua_touserdata(L, ud);
    if (p != NULL) {
        if (lua_getmetatable(L, ud)) {
            luaL_getmetatable(L, tname);
            if (!lua_rawequal(L, -1, -2)) {
                p = NULL;
            }
            lua_pop(L, 2);
            return p;
        }
    }
    return NULL;
}

void *luaL_checkudata(lua_State *L, int ud, const char *tname) {
    void *p = luaL_testudata(L, ud, tname);
    if (p == NULL) {
        const char *msg = lua_pushfstring(L, "%s expected, got %s", tname, luaL_typename(L, ud));
        luaL_argerror(L, ud, msg);
    }
    return p;
}

lua_Number luaL_optnumber(lua_State *L, int nArg, lua_Number def) {
    return lua_isnoneornil(L, nArg) ? def : luaL_checknumber(L, nArg);
}

lua_Unsigned luaL_optunsigned(lua_State *L, int nArg, lua_Unsigned def) {
    return lua_isnoneornil(L, nArg) ? def : luaL_checkunsigned(L, nArg);
}
