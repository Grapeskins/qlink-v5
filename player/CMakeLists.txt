cmake_minimum_required(VERSION 3.20)
project(sidelantern-player LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

option(SIDELANTERN_PLAYER_BUILD_TESTS "Build sidelantern-player C++ unit tests" ON)

set(SUNSHINE_FFMPEG_DIR "" CACHE PATH "Path to Sunshine prebuilt FFmpeg directory (containing include/ and lib/)")
set(NLOHMANN_JSON_INCLUDE_DIR "" CACHE PATH "Optional path to directory containing nlohmann/json.hpp")

if(APPLE)
    enable_language(OBJCXX)
    set(CMAKE_OBJCXX_STANDARD 17)
    set(CMAKE_OBJCXX_STANDARD_REQUIRED ON)
    set(CMAKE_OBJCXX_EXTENSIONS OFF)
    foreach(_brew_prefix /opt/homebrew /usr/local)
        if(EXISTS "${_brew_prefix}")
            list(APPEND CMAKE_PREFIX_PATH
                "${_brew_prefix}"
                "${_brew_prefix}/opt/openssl@3"
                "${_brew_prefix}/opt/sdl3"
                "${_brew_prefix}/opt/opus"
                "${_brew_prefix}/opt/nlohmann-json"
            )
        endif()
    endforeach()
endif()

find_package(Threads REQUIRED)
find_package(PkgConfig REQUIRED)
find_package(OpenSSL REQUIRED)

# Build moonlight-common-c statically from the repo submodule.
set(MOONLIGHT_COMMON_C_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../third-party/moonlight-common-c")
if(NOT EXISTS "${MOONLIGHT_COMMON_C_DIR}/CMakeLists.txt")
    message(FATAL_ERROR "Missing third-party/moonlight-common-c submodule at ${MOONLIGHT_COMMON_C_DIR}")
endif()

set(_saved_build_shared_libs "${BUILD_SHARED_LIBS}")
set(BUILD_SHARED_LIBS OFF)
set(ENET_NO_INSTALL ON CACHE BOOL "Disable enet install rules" FORCE)
add_subdirectory("${MOONLIGHT_COMMON_C_DIR}" "${CMAKE_BINARY_DIR}/moonlight-common-c" EXCLUDE_FROM_ALL)
if(DEFINED _saved_build_shared_libs AND NOT _saved_build_shared_libs STREQUAL "")
    set(BUILD_SHARED_LIBS "${_saved_build_shared_libs}")
else()
    unset(BUILD_SHARED_LIBS)
endif()

# SDL3
find_package(SDL3 CONFIG QUIET)
if(TARGET SDL3::SDL3)
    set(PLAYER_SDL3_TARGET SDL3::SDL3)
elseif(TARGET SDL3::SDL3-shared)
    set(PLAYER_SDL3_TARGET SDL3::SDL3-shared)
else()
    pkg_check_modules(SDL3_PKG REQUIRED IMPORTED_TARGET sdl3)
    set(PLAYER_SDL3_TARGET PkgConfig::SDL3_PKG)
endif()

# Auto-detect Sunshine prebuilt FFmpeg if SUNSHINE_FFMPEG_DIR was not provided explicitly.
if(NOT SUNSHINE_FFMPEG_DIR AND DEFINED ENV{SUNSHINE_FFMPEG_DIR} AND NOT "$ENV{SUNSHINE_FFMPEG_DIR}" STREQUAL "")
    set(SUNSHINE_FFMPEG_DIR "$ENV{SUNSHINE_FFMPEG_DIR}")
endif()
if(NOT SUNSHINE_FFMPEG_DIR)
    file(GLOB _candidate_ffmpeg_dirs
        "${CMAKE_CURRENT_SOURCE_DIR}/../cmake-build-*/_deps/ffmpeg-*/ffmpeg"
        "${CMAKE_CURRENT_SOURCE_DIR}/../build/_deps/ffmpeg-*/ffmpeg"
    )
    foreach(_cand IN LISTS _candidate_ffmpeg_dirs)
        if(EXISTS "${_cand}/lib/pkgconfig/libavcodec.pc" OR EXISTS "${_cand}/lib/libavcodec.a")
            set(SUNSHINE_FFMPEG_DIR "${_cand}")
            break()
        endif()
    endforeach()
endif()

set(PLAYER_OPUS_TARGET "")
if(SUNSHINE_FFMPEG_DIR AND EXISTS "${SUNSHINE_FFMPEG_DIR}/lib/pkgconfig/libavcodec.pc")
    message(STATUS "Using Sunshine prebuilt FFmpeg at: ${SUNSHINE_FFMPEG_DIR}")
    foreach(_var PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR)
        if(DEFINED ENV{${_var}})
            set(_saved_${_var} "$ENV{${_var}}")
        else()
            unset(_saved_${_var})
        endif()
    endforeach()
    set(_saved_pkg_config_argn "${PKG_CONFIG_ARGN}")

    set(ENV{PKG_CONFIG_PATH} "${SUNSHINE_FFMPEG_DIR}/lib/pkgconfig")
    set(ENV{PKG_CONFIG_LIBDIR} "${SUNSHINE_FFMPEG_DIR}/lib/pkgconfig")
    unset(ENV{PKG_CONFIG_SYSROOT_DIR})
    set(PKG_CONFIG_ARGN --static)
    if(WIN32)
        set(_saved_lib_suffixes "${CMAKE_FIND_LIBRARY_SUFFIXES}")
        set(CMAKE_FIND_LIBRARY_SUFFIXES .a)
    endif()

    pkg_check_modules(PLAYER_FFMPEG REQUIRED IMPORTED_TARGET libavcodec libavutil libswscale)
    set(PLAYER_FFMPEG_TARGET PkgConfig::PLAYER_FFMPEG)
    if(APPLE AND TARGET PkgConfig::PLAYER_FFMPEG)
        # Prevent CMake from deduplicating separate `-framework;Name` tokens from FFmpeg .pc files;
        # all required Apple frameworks are linked explicitly below.
        set_target_properties(PkgConfig::PLAYER_FFMPEG PROPERTIES INTERFACE_LINK_OPTIONS "")
    endif()

    if(EXISTS "${SUNSHINE_FFMPEG_DIR}/lib/pkgconfig/opus.pc")
        pkg_check_modules(PLAYER_BUNDLED_OPUS REQUIRED IMPORTED_TARGET opus)
        set(PLAYER_OPUS_TARGET PkgConfig::PLAYER_BUNDLED_OPUS)
    endif()

    foreach(_var PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR)
        if(DEFINED _saved_${_var})
            set(ENV{${_var}} "${_saved_${_var}}")
        else()
            unset(ENV{${_var}})
        endif()
    endforeach()
    set(PKG_CONFIG_ARGN "${_saved_pkg_config_argn}")
    if(WIN32)
        set(CMAKE_FIND_LIBRARY_SUFFIXES "${_saved_lib_suffixes}")
    endif()
else()
    pkg_check_modules(PLAYER_FFMPEG REQUIRED IMPORTED_TARGET libavcodec libavutil libswscale)
    set(PLAYER_FFMPEG_TARGET PkgConfig::PLAYER_FFMPEG)
    if(APPLE AND TARGET PkgConfig::PLAYER_FFMPEG)
        # Prevent CMake from deduplicating separate `-framework;Name` tokens from FFmpeg .pc files;
        # all required Apple frameworks are linked explicitly below.
        set_target_properties(PkgConfig::PLAYER_FFMPEG PROPERTIES INTERFACE_LINK_OPTIONS "")
    endif()
endif()

if(NOT PLAYER_OPUS_TARGET)
    pkg_check_modules(PLAYER_OPUS REQUIRED IMPORTED_TARGET opus)
    set(PLAYER_OPUS_TARGET PkgConfig::PLAYER_OPUS)
endif()

# nlohmann/json (header-only)
find_package(nlohmann_json CONFIG QUIET)
if(TARGET nlohmann_json::nlohmann_json)
    set(PLAYER_JSON_TARGET nlohmann_json::nlohmann_json)
else()
    if(NOT NLOHMANN_JSON_INCLUDE_DIR)
        file(GLOB _candidate_json_dirs
            "${CMAKE_CURRENT_SOURCE_DIR}/../cmake-build-*/_deps/json-src/include"
            "${CMAKE_CURRENT_SOURCE_DIR}/../build/_deps/json-src/include"
        )
        foreach(_cand IN LISTS _candidate_json_dirs)
            if(EXISTS "${_cand}/nlohmann/json.hpp")
                set(NLOHMANN_JSON_INCLUDE_DIR "${_cand}")
                break()
            endif()
        endforeach()
    endif()

    if(NLOHMANN_JSON_INCLUDE_DIR AND EXISTS "${NLOHMANN_JSON_INCLUDE_DIR}/nlohmann/json.hpp")
        message(STATUS "Using nlohmann/json headers at: ${NLOHMANN_JSON_INCLUDE_DIR}")
        add_library(player_nlohmann_json INTERFACE)
        target_include_directories(player_nlohmann_json SYSTEM INTERFACE "${NLOHMANN_JSON_INCLUDE_DIR}")
        set(PLAYER_JSON_TARGET player_nlohmann_json)
    else()
        include(FetchContent)
        FetchContent_Declare(
            nlohmann_json
            URL https://github.com/nlohmann/json/releases/download/v3.11.3/json.tar.xz
            DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        )
        set(JSON_BuildTests OFF CACHE INTERNAL "")
        set(JSON_Install OFF CACHE INTERNAL "")
        FetchContent_MakeAvailable(nlohmann_json)
        set(PLAYER_JSON_TARGET nlohmann_json::nlohmann_json)
    endif()
endif()

add_library(sidelantern_player_core STATIC
    src/ipc.cpp
    src/stream_config.cpp
    src/input_map.cpp
    src/macos_key_capture_logic.cpp
    src/stats_overlay.cpp
    src/video_decoder.cpp
    src/audio_player.cpp
    src/mic_forwarder.cpp
    src/player_app.cpp
    $<$<BOOL:${WIN32}>:src/win_drop_target.cpp>
)

if(APPLE)
    target_sources(sidelantern_player_core PRIVATE src/macos_key_capture.mm)
endif()

target_include_directories(sidelantern_player_core
    PUBLIC
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
)

# Link FFmpeg/Opus before SDL3/OpenSSL so SUNSHINE_FFMPEG_DIR's -isystem include path
# precedes /opt/homebrew/include (otherwise Clang demotes duplicate -I/-isystem dirs
# behind /opt/homebrew/include and mixes Homebrew FFmpeg headers with Sunshine static libs).
target_link_libraries(sidelantern_player_core
    PUBLIC
        moonlight-common-c
        ${PLAYER_FFMPEG_TARGET}
        ${PLAYER_OPUS_TARGET}
        ${PLAYER_SDL3_TARGET}
        ${PLAYER_JSON_TARGET}
        OpenSSL::SSL
        OpenSSL::Crypto
        Threads::Threads
)

if(APPLE)
    target_link_libraries(sidelantern_player_core PUBLIC
        "-framework VideoToolbox"
        "-framework CoreMedia"
        "-framework CoreVideo"
        "-framework CoreFoundation"
        "-framework CoreGraphics"
        "-framework CoreServices"
    )
elseif(WIN32)
    target_compile_definitions(sidelantern_player_core PUBLIC
        WIN32_LEAN_AND_MEAN
        NOMINMAX
        _WIN32_WINNT=0x0A00
        WINVER=0x0A00
        NTDDI_VERSION=0x0A000000
    )
    target_link_libraries(sidelantern_player_core PUBLIC
        ws2_32
        winmm
        bcrypt
        d3d11
        dxgi
        mfplat
        ole32
        shell32
        uuid
        strmiids
        mfuuid
    )
endif()

if(CMAKE_CXX_COMPILER_ID MATCHES "GNU|Clang")
    target_compile_options(sidelantern_player_core PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()

add_executable(sidelantern-player src/main.cpp)
target_link_libraries(sidelantern-player PRIVATE sidelantern_player_core)

if(MINGW)
    target_link_options(sidelantern-player PRIVATE -static-libgcc -static-libstdc++)
endif()

if(SIDELANTERN_PLAYER_BUILD_TESTS)
    enable_testing()
    add_executable(test_sidelantern_player tests/test_player.cpp)
    target_link_libraries(test_sidelantern_player PRIVATE sidelantern_player_core)
    if(MINGW)
        target_link_options(test_sidelantern_player PRIVATE -static-libgcc -static-libstdc++)
    endif()
    add_test(NAME sidelantern_player_unit_tests COMMAND test_sidelantern_player)
endif()
