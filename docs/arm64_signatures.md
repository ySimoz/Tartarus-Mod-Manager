# Hades II macOS ARM64 Signatures & Binary Metadata

## Target Binary
- **App Bundle:** `Hades II.app` (`com.supergiantgames.macos.hades2`)
- **Executable:** `Hades II.app/Contents/MacOS/Hades II`
- **Version:** `1.143476` (`CFBundleVersion: 143476`)
- **Architecture:** `arm64` (Mach-O thin)
- **LC_UUID:** `35CD2E50-2D78-3A63-835B-3EB1224C6D65`
- **SHA-256:** `933a2db2251a3fddd70900016f323338690235c7b3aae63edd4a78ca18c3bfe3`
- **__TEXT Segment:** `vmaddr 0x0000000100000000`, `vmsize 0x0000000000488000`
- **Embedded Lua Version:** `Lua 5.2`

## Code Signature & Entitlements
- **Flags:** `0x10002(adhoc,runtime)` (ad-hoc signed with Hardened Runtime)
- **Embedded Entitlements:**
  - `com.apple.security.cs.allow-dyld-environment-variables` (`true`)
  - `com.apple.security.cs.allow-unsigned-executable-memory` (`true`)
  - `com.apple.security.cs.disable-library-validation` (`true`)
- **Implication:** Because this Steam build ships with `allow-dyld-environment-variables` and `disable-library-validation` enabled, `DYLD_INSERT_LIBRARIES` works without stripping or re-signing the game binary. `Loader/scripts/patch_hades2.sh` detects these entitlements and only patches builds that lack them.

## Exported Lua 5.2 C Symbols (Unslid Virtual Addresses)
The Mach-O binary is unstripped; `dlsym(RTLD_MAIN_ONLY, "<name>")` resolves these directly at runtime (omit the leading `_`):

| Symbol | `dlsym` Name | Unslid Address |
| --- | --- | --- |
| `_luaL_loadbufferx` | `luaL_loadbufferx` | `0x000000010002c478` |
| `_luaL_loadfilex` | `luaL_loadfilex` | `0x000000010002c0dc` |
| `_luaL_openlibs` | `luaL_openlibs` | `0x000000010002cb50` |
| `_lua_newstate` | `lua_newstate` | `0x0000000100022144` |
| `_lua_close` | `lua_close` | `0x0000000100022464` |
| `_lua_pcallk` | `lua_pcallk` | `0x00000001000155b4` |
| `_lua_getglobal` | `lua_getglobal` | `0x0000000100014e38` |
| `_lua_setglobal` | `lua_setglobal` | `0x0000000100015148` |
| `_lua_tolstring` | `lua_tolstring` | `0x00000001000148dc` |

## Internal `sgg::ScriptManager` Symbols (Local Symbol Table)
- `sgg::ScriptManager::Init()`: `0x000000010034658c`
- `sgg::ScriptManager::InitLua()`: `0x000000010033f1e0`
- `sgg::ScriptManager::Load(const char*)`: `0x00000001003459e4`
  - `0x100345e78`: `bl _lua_gettop`
  - `0x100345e98`: `bl _luaL_loadbufferx`
  - `0x100345eb8`: `bl _lua_pcallk`

## Fallback ARM64 Prologue Reference (First 6 Instructions)
Byte patterns are little-endian representations of the 32-bit ARM64 instructions (`??` masks PC-relative `adrp`/`add` immediates).

### `_luaL_loadbufferx` (`0x10002c478`)
```text
10002c478: d10083ff  sub  sp, sp, #0x20
10002c47c: a9017bfd  stp  x29, x30, [sp, #0x10]
10002c480: 910043fd  add  x29, sp, #0x10
10002c484: a9000be1  stp  x1, x2, [sp]
10002c488: 90000001  adrp x1, 0x10002c000
10002c48c: 91129021  add  x1, x1, #0x4a4
```
Byte pattern: `ff 83 00 d1 fd 7b 01 a9 fd 43 00 91 e1 0b 00 a9 ?? ?? ?? 90 ?? ?? ?? 91`

### `_luaL_loadfilex` (`0x10002c0dc`)
```text
10002c0dc: a9bb6ffc  stp  x28, x27, [sp, #-0x50]!
10002c0e0: a9015ff8  stp  x24, x23, [sp, #0x10]
10002c0e4: a90257f6  stp  x22, x21, [sp, #0x20]
10002c0e8: a9034ff4  stp  x20, x19, [sp, #0x30]
10002c0ec: a9047bfd  stp  x29, x30, [sp, #0x40]
10002c0f0: 910103fd  add  x29, sp, #0x40
```
Byte pattern: `fc 6f bb a9 f8 5f 01 a9 f6 57 02 a9 f4 4f 03 a9 fd 7b 04 a9 fd 03 01 91`

### `_lua_pcallk` (`0x1000155b4`)
```text
1000155b4: d10143ff  sub  sp, sp, #0x50
1000155b8: a9015ff8  stp  x24, x23, [sp, #0x10]
1000155bc: a90257f6  stp  x22, x21, [sp, #0x20]
1000155c0: a9034ff4  stp  x20, x19, [sp, #0x30]
1000155c4: a9047bfd  stp  x29, x30, [sp, #0x40]
1000155c8: 910103fd  add  x29, sp, #0x40
```
Byte pattern: `ff 43 01 d1 f8 5f 01 a9 f6 57 02 a9 f4 4f 03 a9 fd 7b 04 a9 fd 03 01 91`

### `_lua_newstate` (`0x100022144`)
```text
100022144: d10183ff  sub  sp, sp, #0x60
100022148: a90357f6  stp  x22, x21, [sp, #0x30]
10002214c: a9044ff4  stp  x20, x19, [sp, #0x40]
100022150: a9057bfd  stp  x29, x30, [sp, #0x50]
100022154: 910143fd  add  x29, sp, #0x50
100022158: aa0103f4  mov  x20, x1
```
Byte pattern: `ff 83 01 d1 f6 57 03 a9 f4 4f 04 a9 fd 7b 05 a9 fd 43 01 91 f4 03 01 aa`
