cmake_minimum_required(VERSION 3.24)
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING "Minimum macOS deployment target")
project(Hell2Modding LANGUAGES C CXX OBJCXX ASM)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OBJCXX_STANDARD 20)
set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_ARCHITECTURES "arm64" CACHE STRING "Target macOS architecture")

set(DOBBY_DEBUG OFF CACHE BOOL "" FORCE)
set(DOBBY_BUILD_EXAMPLE OFF CACHE BOOL "" FORCE)
set(DOBBY_BUILD_TEST OFF CACHE BOOL "" FORCE)
add_subdirectory(third_party/dobby EXCLUDE_FROM_ALL)

set(LOVELY_LIB_PATH "${CMAKE_CURRENT_SOURCE_DIR}/third_party/lovely-lib/target/release/liblovely_lib.a")

set(LPEG_SOURCES
    third_party/lpeg/lpcap.c
    third_party/lpeg/lpcode.c
    third_party/lpeg/lpcset.c
    third_party/lpeg/lpprint.c
    third_party/lpeg/lptree.c
    third_party/lpeg/lpvm.c
)

set(IMGUI_SOURCES
    third_party/imgui/imgui.cpp
    third_party/imgui/imgui_draw.cpp
    third_party/imgui/imgui_tables.cpp
    third_party/imgui/imgui_widgets.cpp
    third_party/imgui/backends/imgui_impl_metal.mm
)

set_source_files_properties(
    ${LPEG_SOURCES}
    ${IMGUI_SOURCES}
    PROPERTIES COMPILE_OPTIONS "-w"
)

add_library(Hell2Modding SHARED
    src/main.mm
    src/mach_o/macho_scanner.cpp
    src/hooks/lua_api.cpp
    src/hooks/lua_hooks.cpp
    src/hooks/metal_hooks.mm
    src/rom/lauxlib_shims.c
    src/rom/melskin_native.cpp
    src/rom/rom_env.cpp
    ${LPEG_SOURCES}
    ${IMGUI_SOURCES}
)

set_target_properties(Hell2Modding PROPERTIES
    OUTPUT_NAME "Hell2Modding"
    PREFIX "lib"
    SUFFIX ".dylib"
)

target_include_directories(Hell2Modding PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/dobby/include
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/lovely-lib/include
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/lua52
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/lpeg
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/imgui
    ${CMAKE_CURRENT_SOURCE_DIR}/third_party/imgui/backends
)

target_compile_options(Hell2Modding PRIVATE
    -Wall
    -Wextra
)

target_link_options(Hell2Modding PRIVATE
    -Wl,-undefined,dynamic_lookup
)

target_link_libraries(Hell2Modding PRIVATE
    dobby_static
    "${LOVELY_LIB_PATH}"
    "-framework Foundation"
    "-framework Metal"
    "-framework MetalKit"
    "-framework QuartzCore"
    "-framework AppKit"
    "-framework ImageIO"
    "-lcompression"
)
