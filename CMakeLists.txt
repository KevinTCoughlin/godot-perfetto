# SPDX-FileCopyrightText: 2026 Kevin Coughlin
#
# SPDX-License-Identifier: MIT

cmake_minimum_required(VERSION 3.22)

project(
    perfetto_trace
    VERSION 0.1.0
    DESCRIPTION "Godot 4 GDExtension: game-side Perfetto tracing"
    HOMEPAGE_URL "https://github.com/KevinTCoughlin/godot-perfetto"
    LANGUAGES CXX
)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
# Nothing but the entry symbol leaves the library: a Perfetto engine template
# carries its own copy of the SDK in the same process.
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_VISIBILITY_INLINES_HIDDEN ON)

if(CMAKE_SYSTEM_NAME STREQUAL "Android")
    set(PERFETTO_TRACE_PLATFORM "android")
elseif(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set(PERFETTO_TRACE_PLATFORM "linux")
else()
    message(FATAL_ERROR
        "No build for ${CMAKE_SYSTEM_NAME} yet: Android and Linux only.")
endif()

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "Build type" FORCE)
endif()

# godot-cpp is pinned to the tag matching the minimum supported engine version.
set(PERFETTO_TRACE_GODOT_CPP_TAG "godot-4.4.1-stable" CACHE STRING
    "godot-cpp git tag to build against")
set(PERFETTO_TRACE_GODOT_CPP_PATH "" CACHE PATH
    "Path to a local godot-cpp checkout; leave empty to fetch the pinned tag")
set(GODOTCPP_TARGET "template_release" CACHE STRING
    "godot-cpp build target (template_debug|template_release|editor)")

# The Perfetto SDK is two amalgamated files, published with each release.
set(PERFETTO_TRACE_SDK_VERSION "v59.1" CACHE STRING "Perfetto release to build against")
set(PERFETTO_TRACE_SDK_SHA256
    "79951246078ea0406eb4c7c6bb71dbbc31849d5dc13de2c0697995c7acfd0b04"
    CACHE STRING "SHA-256 of that release's perfetto-cpp-sdk-src.zip")
set(PERFETTO_TRACE_SDK_PATH "" CACHE PATH
    "Directory holding perfetto.h and perfetto.cc; leave empty to download the pinned release")

include(FetchContent)
if(PERFETTO_TRACE_GODOT_CPP_PATH)
    FetchContent_Declare(godot-cpp SOURCE_DIR "${PERFETTO_TRACE_GODOT_CPP_PATH}")
else()
    FetchContent_Declare(
        godot-cpp
        GIT_REPOSITORY https://github.com/godotengine/godot-cpp.git
        GIT_TAG ${PERFETTO_TRACE_GODOT_CPP_TAG}
        GIT_SHALLOW TRUE
    )
endif()
FetchContent_MakeAvailable(godot-cpp)

if(PERFETTO_TRACE_SDK_PATH)
    set(perfetto_sdk_SOURCE_DIR "${PERFETTO_TRACE_SDK_PATH}")
else()
    FetchContent_Declare(
        perfetto_sdk
        URL "https://github.com/google/perfetto/releases/download/${PERFETTO_TRACE_SDK_VERSION}/perfetto-cpp-sdk-src.zip"
        URL_HASH SHA256=${PERFETTO_TRACE_SDK_SHA256}
        DOWNLOAD_EXTRACT_TIMESTAMP FALSE
    )
    FetchContent_MakeAvailable(perfetto_sdk)
endif()

# The SDK is third-party: its own warnings are not this project's.
add_library(perfetto_sdk STATIC "${perfetto_sdk_SOURCE_DIR}/perfetto.cc")
target_include_directories(perfetto_sdk SYSTEM PUBLIC "${perfetto_sdk_SOURCE_DIR}")
target_compile_options(perfetto_sdk PRIVATE -w)
find_package(Threads REQUIRED)
target_link_libraries(perfetto_sdk PUBLIC Threads::Threads)
if(PERFETTO_TRACE_PLATFORM STREQUAL "android")
    target_link_libraries(perfetto_sdk PUBLIC log)
endif()

add_library(perfetto_trace SHARED
    src/perfetto_trace.cpp
    src/register_types.cpp
)
target_include_directories(perfetto_trace PRIVATE src)
target_compile_definitions(perfetto_trace PRIVATE
    PERFETTO_SDK_VERSION="${PERFETTO_TRACE_SDK_VERSION}")
target_link_libraries(perfetto_trace PRIVATE godot::cpp perfetto_sdk)
# The class reference, for the editor's help. Regenerate the XML after an
# API change: godot --headless --path . --doctool . --gdextension-docs
if(GODOTCPP_TARGET STREQUAL "editor")
    find_package(Python3 3.4 REQUIRED COMPONENTS Interpreter)
    file(GLOB PERFETTO_TRACE_DOC_XML CONFIGURE_DEPENDS "${CMAKE_SOURCE_DIR}/doc_classes/*.xml")
    set(PERFETTO_TRACE_DOC_SOURCE "${CMAKE_CURRENT_BINARY_DIR}/gen/doc_source.cpp")
    add_custom_command(
        OUTPUT "${PERFETTO_TRACE_DOC_SOURCE}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_CURRENT_BINARY_DIR}/gen"
        COMMAND "${Python3_EXECUTABLE}" -c
            "from doc_source_generator import generate_doc_source_from_directory as g; g('${PERFETTO_TRACE_DOC_SOURCE}', '${CMAKE_SOURCE_DIR}/doc_classes')"
        WORKING_DIRECTORY "${godot-cpp_SOURCE_DIR}"
        DEPENDS "${godot-cpp_SOURCE_DIR}/doc_source_generator.py" ${PERFETTO_TRACE_DOC_XML}
        COMMENT "Generating the class reference"
        VERBATIM
    )
    target_sources(perfetto_trace PRIVATE "${PERFETTO_TRACE_DOC_SOURCE}")
endif()

# Drop what the game never calls: the SDK is one translation unit, most of
# which a producer does not use.
target_compile_options(perfetto_sdk PRIVATE -ffunction-sections -fdata-sections)
target_link_options(perfetto_trace PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL
    $<$<CONFIG:Release>:-s>)

# godot-cpp's headers warn under -Wextra -Wpedantic; mark them as system
# headers so the warnings below apply to this project's code only.
get_target_property(PERFETTO_TRACE_GODOT_CPP_TARGET godot::cpp ALIASED_TARGET)
if(NOT PERFETTO_TRACE_GODOT_CPP_TARGET)
    set(PERFETTO_TRACE_GODOT_CPP_TARGET godot::cpp)
endif()
get_target_property(PERFETTO_TRACE_GODOT_CPP_INCLUDES
    ${PERFETTO_TRACE_GODOT_CPP_TARGET} INTERFACE_INCLUDE_DIRECTORIES)
set_target_properties(${PERFETTO_TRACE_GODOT_CPP_TARGET} PROPERTIES
    INTERFACE_SYSTEM_INCLUDE_DIRECTORIES "${PERFETTO_TRACE_GODOT_CPP_INCLUDES}")

target_compile_options(perfetto_trace PRIVATE
    -Wall -Wextra -Wpedantic
    -Wshadow
    -Wconversion
    -Wsign-conversion
    -Wold-style-cast
    -Wformat=2
    -Wimplicit-fallthrough
    -Wnon-virtual-dtor
    -Woverloaded-virtual
    -Wnull-dereference
)

# GCC 13 reports the SDK's own inlined std::vector code (TrackEvent::Register)
# as out of bounds from this project's translation unit, system header or not.
if(CMAKE_CXX_COMPILER_ID STREQUAL "GNU")
    target_compile_options(perfetto_trace PRIVATE -Wno-array-bounds -Wno-stringop-overflow)
endif()

# Off by default so a newer compiler's new warning never breaks a user's
# source build. CI turns it on.
option(PERFETTO_TRACE_WERROR "Treat compiler warnings as errors" OFF)
if(PERFETTO_TRACE_WERROR)
    target_compile_options(perfetto_trace PRIVATE -Werror)
endif()

# Godot resolves libraries by the `<name>.<platform>.<target>.<arch>`
# convention declared in addons/perfetto_trace/perfetto_trace.gdextension.
if(CMAKE_SYSTEM_PROCESSOR STREQUAL "x86_64" OR CMAKE_SYSTEM_PROCESSOR STREQUAL "AMD64")
    set(PERFETTO_TRACE_ARCH "x86_64")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$")
    set(PERFETTO_TRACE_ARCH "arm64")
else()
    set(PERFETTO_TRACE_ARCH "${CMAKE_SYSTEM_PROCESSOR}")
endif()

set(PERFETTO_TRACE_OUTPUT_NAME
    "perfetto_trace.${PERFETTO_TRACE_PLATFORM}.${GODOTCPP_TARGET}.${PERFETTO_TRACE_ARCH}")
set_target_properties(perfetto_trace PROPERTIES
    PREFIX "lib"
    OUTPUT_NAME "${PERFETTO_TRACE_OUTPUT_NAME}"
    LIBRARY_OUTPUT_DIRECTORY "${CMAKE_SOURCE_DIR}/addons/perfetto_trace/bin"
)

message(STATUS
    "perfetto_trace -> addons/perfetto_trace/bin/lib${PERFETTO_TRACE_OUTPUT_NAME}.so")
