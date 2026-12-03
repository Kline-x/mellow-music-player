cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME}
  "main.cc"
  "my_application.cc"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Extract version SSOT from app/pubspec.yaml
set(MELLOW_APP_VERSION "1.1.4")
set(MELLOW_APP_VERSION_CODE "6")
set(PUBSPEC_PATH "${CMAKE_CURRENT_SOURCE_DIR}/../../pubspec.yaml")
if(EXISTS "${PUBSPEC_PATH}")
  file(STRINGS "${PUBSPEC_PATH}" PUBSPEC_VERSION_LINES REGEX "^version:[ \t]*")
  if(PUBSPEC_VERSION_LINES)
    list(GET PUBSPEC_VERSION_LINES 0 PUBSPEC_VERSION_LINE)
    string(REGEX REPLACE "^version:[ \t]*([^+# \r\n]+).*$" "\\1" PARSED_VER "${PUBSPEC_VERSION_LINE}")
    if(PARSED_VER)
      set(MELLOW_APP_VERSION "${PARSED_VER}")
    endif()
    if(PUBSPEC_VERSION_LINE MATCHES "\\+([0-9]+)")
      set(MELLOW_APP_VERSION_CODE "${CMAKE_MATCH_1}")
    endif()
  endif()
endif()

# Add preprocessor definitions for the application ID & version.
add_definitions(-DAPPLICATION_ID="${APPLICATION_ID}")
target_compile_definitions(${BINARY_NAME} PRIVATE
  "MELLOW_APP_VERSION=\"${MELLOW_APP_VERSION}\""
  "MELLOW_APP_VERSION_CODE=${MELLOW_APP_VERSION_CODE}"
)

# Optional GStreamer 1.0 support for Linux real-time 10-band EQ DSP
find_package(PkgConfig QUIET)
if(PKG_CONFIG_FOUND)
  pkg_check_modules(GSTREAMER QUIET IMPORTED_TARGET gstreamer-1.0)
endif()
if(GSTREAMER_FOUND)
  target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GSTREAMER)
  target_compile_definitions(${BINARY_NAME} PRIVATE "HAVE_GSTREAMER=1")
else()
  target_compile_definitions(${BINARY_NAME} PRIVATE "HAVE_GSTREAMER=0")
endif()

# Add dependency libraries. Add any application-specific dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter)
target_link_libraries(${BINARY_NAME} PRIVATE PkgConfig::GTK)

target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")
