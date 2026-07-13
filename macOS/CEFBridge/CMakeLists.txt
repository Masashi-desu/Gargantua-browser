cmake_minimum_required(VERSION 3.21)
project(GargantuaCEFBridge LANGUAGES C CXX OBJC OBJCXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_OSX_ARCHITECTURES "${PROJECT_ARCH}")
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0")
set(CMAKE_MODULE_PATH ${CMAKE_MODULE_PATH} "${CEF_ROOT}/cmake")

find_package(CEF REQUIRED)
add_subdirectory("${CEF_LIBCEF_DLL_WRAPPER_PATH}" libcef_dll_wrapper)

set(ARTIFACT_DIR "${CMAKE_BINARY_DIR}/artifacts")

add_library(GargantuaCEFBridge SHARED
  Sources/GargantuaCEFBridge.mm
)
target_include_directories(GargantuaCEFBridge PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CEF_ROOT}"
)
target_compile_options(GargantuaCEFBridge PRIVATE ${CEF_COMPILER_FLAGS})
target_compile_options(GargantuaCEFBridge PRIVATE
  "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
)
target_compile_definitions(GargantuaCEFBridge PRIVATE ${CEF_COMPILER_DEFINES})
target_link_libraries(GargantuaCEFBridge PRIVATE
  libcef_dll_wrapper
  ${CEF_STANDARD_LIBS}
)
set_target_properties(GargantuaCEFBridge PROPERTIES
  LIBRARY_OUTPUT_DIRECTORY "${ARTIFACT_DIR}"
  OUTPUT_NAME "GargantuaCEFBridge"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC "YES"
)

add_executable(GargantuaCEFConformance MACOSX_BUNDLE
  Sources/GargantuaCEFConformance.mm
)
target_include_directories(GargantuaCEFConformance PRIVATE
  "${CMAKE_CURRENT_SOURCE_DIR}/include"
  "${CEF_ROOT}"
)
target_compile_options(GargantuaCEFConformance PRIVATE ${CEF_COMPILER_FLAGS})
target_compile_options(GargantuaCEFConformance PRIVATE
  "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
)
target_compile_definitions(GargantuaCEFConformance PRIVATE ${CEF_COMPILER_DEFINES})
target_link_libraries(GargantuaCEFConformance PRIVATE
  GargantuaCEFBridge
  "-framework AppKit"
  "-framework Foundation"
)
set_target_properties(GargantuaCEFConformance PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${ARTIFACT_DIR}"
  OUTPUT_NAME "Gargantua CEF Conformance"
  MACOSX_BUNDLE_INFO_PLIST
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Conformance-Info.plist.in"
  BUILD_RPATH "@executable_path/../Frameworks"
  INSTALL_RPATH "@executable_path/../Frameworks"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC "YES"
)

function(add_gargantua_cef_helper target output_name bundle_id_suffix)
  set(HELPER_OUTPUT_NAME "${output_name}")
  set(HELPER_BUNDLE_ID_SUFFIX "${bundle_id_suffix}")
  set(helper_plist "${CMAKE_CURRENT_BINARY_DIR}/${target}-Info.plist")
  configure_file(
    "${CMAKE_CURRENT_SOURCE_DIR}/Resources/Helper-Info.plist.in"
    "${helper_plist}"
    @ONLY
  )
  add_executable(${target} MACOSX_BUNDLE
    Sources/GargantuaCEFHelper.mm
    Sources/GargantuaCEFProcessApp.cc
    Sources/GargantuaCEFProcessApp.h
  )
  target_include_directories(${target} PRIVATE "${CEF_ROOT}")
  target_compile_options(${target} PRIVATE ${CEF_COMPILER_FLAGS})
  target_compile_options(${target} PRIVATE
    "$<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>"
  )
  target_compile_definitions(${target} PRIVATE ${CEF_COMPILER_DEFINES})
  target_link_libraries(${target} PRIVATE
    libcef_dll_wrapper
    ${CEF_STANDARD_LIBS}
  )
  set_target_properties(${target} PROPERTIES
    RUNTIME_OUTPUT_DIRECTORY "${ARTIFACT_DIR}"
    OUTPUT_NAME "${output_name}"
    MACOSX_BUNDLE_INFO_PLIST "${helper_plist}"
    XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC "YES"
  )
endfunction()

add_gargantua_cef_helper(GargantuaCEFHelper "Gargantua Helper" "")
add_gargantua_cef_helper(GargantuaCEFHelperAlerts "Gargantua Helper (Alerts)" ".alerts")
add_gargantua_cef_helper(GargantuaCEFHelperGPU "Gargantua Helper (GPU)" ".gpu")
add_gargantua_cef_helper(GargantuaCEFHelperPlugin "Gargantua Helper (Plugin)" ".plugin")
add_gargantua_cef_helper(GargantuaCEFHelperRenderer "Gargantua Helper (Renderer)" ".renderer")
add_dependencies(GargantuaCEFHelper
  GargantuaCEFHelperAlerts
  GargantuaCEFHelperGPU
  GargantuaCEFHelperPlugin
  GargantuaCEFHelperRenderer
)
add_dependencies(GargantuaCEFConformance GargantuaCEFHelper)
