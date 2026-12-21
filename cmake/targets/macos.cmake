# macos specific target definitions

# Input-only CoreAudio HAL AudioServerPlugIn bundle (`SideLanternMic.driver`)
set(SIDELANTERN_MIC_PLIST_TEMPLATE "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_mic/Info.plist.in")
set(SIDELANTERN_MIC_PLIST_FILE "${CMAKE_BINARY_DIR}/SideLanternMic-Info.plist")
configure_file("${SIDELANTERN_MIC_PLIST_TEMPLATE}" "${SIDELANTERN_MIC_PLIST_FILE}" @ONLY)

add_library(SideLanternMic MODULE
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_mic/protocol.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_mic/ring_buffer.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_mic/SideLanternMicPlugIn.cpp")
set_target_properties(SideLanternMic PROPERTIES
        BUNDLE TRUE
        BUNDLE_EXTENSION "driver"
        OUTPUT_NAME "SideLanternMic"
        MACOSX_BUNDLE_INFO_PLIST "${SIDELANTERN_MIC_PLIST_FILE}"
        CXX_VISIBILITY_PRESET hidden)
target_link_libraries(SideLanternMic PRIVATE
        ${CORE_AUDIO_LIBRARY}
        ${CORE_FOUNDATION_LIBRARY}
        "-framework CoreFoundation")

if (SUNSHINE_BUILD_HOMEBREW)
    target_link_options(sunshine PRIVATE LINKER:-sectcreate,__TEXT,__info_plist,${APPLE_PLIST_FILE})
else()
    # .app build
    set_target_properties(sunshine PROPERTIES
            OUTPUT_NAME "${CMAKE_PROJECT_NAME}"
            MACOSX_BUNDLE_BUNDLE_NAME "${CMAKE_PROJECT_NAME}"
            MACOSX_BUNDLE_GUI_IDENTIFIER "${PROJECT_FQDN}"
            MACOSX_BUNDLE_INFO_PLIST "${APPLE_PLIST_FILE}"
            MACOSX_BUNDLE_ICON_FILE "sunshine.icns"
            MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}"
            MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}")

    # Sync non-web common assets into the build tree on every build so edits
    # (such as replacing desktop.png) are picked up without a manual reconfigure.
    file(GLOB _common_asset_files CONFIGURE_DEPENDS "${SUNSHINE_SOURCE_ASSETS_DIR}/common/assets/*")
    set(_copy_common_assets_commands)
    foreach(_asset_file IN LISTS _common_asset_files)
        if(NOT IS_DIRECTORY "${_asset_file}")
            list(APPEND _copy_common_assets_commands
                    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${_asset_file}" "${CMAKE_BINARY_DIR}/assets")
        endif()
    endforeach()

    # Populate bundle resources in the build tree for local runs.
    add_dependencies(sunshine SideLanternMic)
    set(_bundle_resources_dir "$<TARGET_FILE_DIR:sunshine>/../Resources")
    add_custom_command(TARGET sunshine POST_BUILD
            COMMENT "Copying bundle resources to build tree"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_BINARY_DIR}/assets"
            ${_copy_common_assets_commands}
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${_bundle_resources_dir}"
            COMMAND "${CMAKE_COMMAND}" -E make_directory "${_bundle_resources_dir}/drivers"
            COMMAND "${CMAKE_COMMAND}" -E copy_directory "${CMAKE_BINARY_DIR}/assets" "${_bundle_resources_dir}/assets"
            COMMAND "${CMAKE_COMMAND}" -E copy_directory "${SUNSHINE_SOURCE_ASSETS_DIR}/macos/assets" "${_bundle_resources_dir}/assets"
            COMMAND "${CMAKE_COMMAND}" -E copy_directory "$<TARGET_BUNDLE_DIR:SideLanternMic>" "${_bundle_resources_dir}/drivers/SideLanternMic.driver"
            COMMAND "${CMAKE_COMMAND}" -E copy_if_different
                    "${PROJECT_SOURCE_DIR}/src_assets/macos/build/sunshine.icns"
                    "${_bundle_resources_dir}/sunshine.icns"
            VERBATIM)
endif()

# Tell linker to dynamically load these symbols at runtime, in case they're unavailable:
target_link_options(sunshine PRIVATE -Wl,-U,_CGPreflightScreenCaptureAccess -Wl,-U,_CGRequestScreenCaptureAccess)
