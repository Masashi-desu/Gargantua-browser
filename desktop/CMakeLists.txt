cmake_minimum_required(VERSION 3.24)
project(Gargantua LANGUAGES C CXX)

if(NOT WIN32 AND NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
  message(FATAL_ERROR "Use the XcodeGen build for Apple devices.")
endif()
if(NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "CEF release distribution" FORCE)
endif()
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(USE_SANDBOX ON CACHE BOOL "CEF sandbox" FORCE)
set(USE_INSTALLER OFF CACHE BOOL "Bundle a verified CEF distribution" FORCE)
set(USE_ATL OFF CACHE BOOL "Disable unused Windows ATL support" FORCE)
set(CEF_TESTS_USE_X11 OFF CACHE BOOL "No CEF sample code" FORCE)
set(api_version 15800)
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64|ARM64)$" OR
   CMAKE_CXX_COMPILER_ARCHITECTURE_ID STREQUAL "ARM64")
  set(PROJECT_ARCH arm64)
  set(ARCH_SUFFIX arm64)
elseif(CMAKE_SIZEOF_VOID_P EQUAL 8 AND CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64|amd64|x64)$")
  set(PROJECT_ARCH x86_64)
  set(ARCH_SUFFIX 64)
else()
  message(FATAL_ERROR "A 64-bit ARM or x86 platform is required.")
endif()
if(WIN32)
  set(CEF_PLATFORM "windows${ARCH_SUFFIX}")
else()
  set(CEF_PLATFORM "linux${ARCH_SUFFIX}")
endif()
include(cmake/Distribution.cmake)
list(APPEND CMAKE_MODULE_PATH "${CEF_ROOT}/cmake")
find_package(CEF REQUIRED)
if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
  # Loading libcef from the caller's current directory would let a downloaded
  # folder shadow the verified library next to the executable.
  list(REMOVE_ITEM CEF_LINKER_FLAGS "-Wl,-rpath,.")
endif()
if(MINGW)
  # The Windows SDK ships MSVC-specific flags. LLVM-MinGW still uses the
  # published C ABI, the same version of the wrapper and the sandbox bootstrap.
  foreach(group COMPILER C_COMPILER CXX_COMPILER LINKER EXE_LINKER SHARED_LINKER)
    foreach(suffix "" "_DEBUG" "_RELEASE")
      set(CEF_${group}_FLAGS${suffix} "")
    endforeach()
  endforeach()
  set(CEF_CXX_COMPILER_FLAGS -fms-extensions -fno-exceptions -fno-rtti
      -Wno-nonportable-include-path -Wno-ignored-attributes)
  set(CEF_STANDARD_LIBS comctl32 crypt32 delayimp gdi32 rpcrt4 shlwapi wintrust ws2_32)
endif()
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)
ADD_LOGICAL_TARGET(libcef_lib "${CEF_LIB_RELEASE}" "${CEF_LIB_RELEASE}")

set(HOST_SOURCES
  host/entry.cc
  host/connection.cc
  host/common_ui.cc
  host/browser.cc
  host/cloud_home.cc
  host/static_view.cc
  host/management.cc
  host/agent_tab.cc
  host/agent_providers.cc
  host/agent_connections.cc
  host/agent_models.cc
  host/local_files.cc
  host/window.cc
  host/platform.cc
)
if(WIN32)
  add_library(gargantua-host SHARED ${HOST_SOURCES})
  SET_LIBRARY_TARGET_PROPERTIES(gargantua-host)
  set_target_properties(gargantua-host PROPERTIES PREFIX "")
  if(MSVC)
    target_compile_options(gargantua-host PRIVATE /utf-8)
  elseif(MINGW)
    target_link_options(gargantua-host PRIVATE -static -Wl,--dynamicbase,--nxcompat,--high-entropy-va)
  endif()
  target_link_libraries(gargantua-host PRIVATE bcrypt shell32 comctl32 gdi32 user32)
  install(PROGRAMS "${CEF_BINARY_DIR_RELEASE}/bootstrap.exe" DESTINATION . RENAME gargantua-host.exe)
else()
  add_executable(gargantua-host ${HOST_SOURCES})
  SET_EXECUTABLE_TARGET_PROPERTIES(gargantua-host)
  set_target_properties(gargantua-host PROPERTIES INSTALL_RPATH "$ORIGIN" BUILD_WITH_INSTALL_RPATH ON)
  target_link_options(gargantua-host PRIVATE "-Wl,-z,relro,-z,now")
endif()
# Both operating systems render the same local application artwork. Embed
# the PNGs so that no renderer can influence an icon via its current directory.
foreach(icon titlebar gargantua provider_codex provider_grok provider_opencode provider_groq provider_openrouter provider_chip)
  set(png "${CMAKE_CURRENT_SOURCE_DIR}/assets/${icon}.png")
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${png}")
  file(READ "${png}" bytes HEX)
  string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1," bytes "${bytes}")
  file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/${icon}.inc" "${bytes}")
endforeach()
target_include_directories(gargantua-host PRIVATE "${CMAKE_CURRENT_BINARY_DIR}")
if(NOT WIN32)
  install(FILES linux/gargantua.desktop DESTINATION share/applications)
  install(FILES assets/gargantua.svg DESTINATION share/icons/hicolor/scalable/apps)
  install(FILES linux/gargantua.apparmor DESTINATION share/apparmor)
endif()
target_link_libraries(gargantua-host PRIVATE libcef_dll_wrapper libcef_lib ${CEF_STANDARD_LIBS})

find_program(CARGO_EXECUTABLE cargo REQUIRED)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
set(GARGANTUA_TARGET_DIR "${CMAKE_CURRENT_BINARY_DIR}/cargo" CACHE PATH "Rust build directory")
set(GARGANTUA_RUST_TARGET "" CACHE STRING "Optional explicit Rust target triple")
set(CARGO_FLAGS --locked --release --package gargantua-desktop --target-dir "${GARGANTUA_TARGET_DIR}")
if(GARGANTUA_RUST_TARGET)
  list(APPEND CARGO_FLAGS --target "${GARGANTUA_RUST_TARGET}")
  set(CARGO_PRODUCT_ROOT "${GARGANTUA_TARGET_DIR}/${GARGANTUA_RUST_TARGET}")
else()
  set(CARGO_PRODUCT_ROOT "${GARGANTUA_TARGET_DIR}")
endif()
set(UI_FLAGS --locked --release --manifest-path ui/Cargo.toml --target-dir "${GARGANTUA_TARGET_DIR}/ui")
set(UI_OUTPUT "${GARGANTUA_TARGET_DIR}/ui")
if(GARGANTUA_RUST_TARGET)
  list(APPEND UI_FLAGS --target "${GARGANTUA_RUST_TARGET}")
  string(APPEND UI_OUTPUT "/${GARGANTUA_RUST_TARGET}")
endif()
add_custom_target(desktop-ui ALL
  COMMAND "${Python3_EXECUTABLE}" ../core/build-release.py "${CARGO_EXECUTABLE}" build ${UI_FLAGS}
  WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}"
  VERBATIM)
install(PROGRAMS "${UI_OUTPUT}/release/gargantua-design${CMAKE_EXECUTABLE_SUFFIX}" DESTINATION .)
if(WIN32)
  install(FILES "${UI_OUTPUT}/release/gargantua_ui.dll" DESTINATION .)
else()
  install(PROGRAMS "${UI_OUTPUT}/release/libgargantua_ui.so" DESTINATION .)
endif()

set(CARGO_ACTION build)
if(WIN32)
  enable_language(RC)
  add_library(browser-resource OBJECT windows/browser.rc)
  target_include_directories(browser-resource PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/windows")
  set_property(SOURCE windows/browser.rc PROPERTY OBJECT_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/windows/gargantua.ico")
  set(CARGO_ACTION rustc)
  list(APPEND CARGO_FLAGS --bin gargantua -- "-Clink-arg=$<TARGET_OBJECTS:browser-resource>")
endif()
# This small native tool is the only interactive component that sees
# a sync key. It has no renderer and is invoked via private pipes.
add_executable(gargantua-sync sync/dialog.cc)
if(WIN32)
  target_sources(gargantua-sync PRIVATE sync/windows.rc)
  target_link_libraries(gargantua-sync PRIVATE advapi32 ole32 uuid user32 gdi32)
  if(MSVC)
    target_compile_options(gargantua-sync PRIVATE /utf-8)
  elseif(MINGW)
    target_link_options(gargantua-sync PRIVATE -static -Wl,--dynamicbase,--nxcompat,--high-entropy-va)
  endif()
else()
  find_package(PkgConfig REQUIRED)
  pkg_check_modules(FILE_UI REQUIRED IMPORTED_TARGET gio-2.0 gtk+-3.0 x11)
  pkg_check_modules(TAURI_WEBVIEW REQUIRED webkit2gtk-4.1)
  target_link_libraries(gargantua-host PRIVATE PkgConfig::FILE_UI ${CMAKE_DL_LIBS})
  pkg_check_modules(SYNC_UI REQUIRED IMPORTED_TARGET gtk+-3.0 libsecret-1)
  target_link_libraries(gargantua-sync PRIVATE PkgConfig::SYNC_UI)
endif()
install(TARGETS gargantua-sync RUNTIME DESTINATION .)

add_custom_target(gargantua ALL
  COMMAND "${Python3_EXECUTABLE}" core/build-release.py "${CARGO_EXECUTABLE}" ${CARGO_ACTION} ${CARGO_FLAGS}
  WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}/.."
  VERBATIM)
if(WIN32)
  add_dependencies(gargantua browser-resource)
endif()
install(PROGRAMS "${CARGO_PRODUCT_ROOT}/release/gargantua${CMAKE_EXECUTABLE_SUFFIX}" DESTINATION .)
install(TARGETS gargantua-host RUNTIME DESTINATION . LIBRARY DESTINATION .)
foreach(binary IN LISTS CEF_BINARY_FILES)
  install(PROGRAMS "${CEF_BINARY_DIR_RELEASE}/${binary}" DESTINATION .)
endforeach()
foreach(resource IN LISTS CEF_RESOURCE_FILES)
  if(IS_DIRECTORY "${CEF_RESOURCE_DIR}/${resource}")
    install(DIRECTORY "${CEF_RESOURCE_DIR}/${resource}" DESTINATION .)
  else()
    install(FILES "${CEF_RESOURCE_DIR}/${resource}" DESTINATION .)
  endif()
endforeach()
install(FILES "${CEF_ROOT}/LICENSE.txt" "${CEF_ROOT}/CREDITS.html" DESTINATION licenses/cef)
install(FILES cef.version.json DESTINATION .)
