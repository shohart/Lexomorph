# The Windows engines\ directory: the Silero VAD, and the local LLM host.
#
# Both are built from the same vendored sources as the macOS app, compiled
# file for file the way swift/Package.swift compiles them, once per CPU
# instruction-set profile (never -march=native / host-tuned):
#
#   silero-vad.dll             /arch:AVX2  whisper.cpp's Silero VAD over a
#   silero-vad-x64.dll         (none)      CPU-only ggml v0.13.0
#                                          (swift/Sources/silero_vad)
#   llm-host/avx2/lexomorph-llm-host.exe      /arch:AVX2
#   llm-host/avx/lexomorph-llm-host.exe       /arch:AVX
#   llm-host/baseline/lexomorph-llm-host.exe  (none: x64 SSE2)
#                              swift/Sources/llama_cpp_host (llama.cpp
#                              d59d455, statically linked; SD_LLM_HOST).
#                              CPU only unless SD_LLM_VULKAN, which needs
#                              the Vulkan SDK to build; at run time the
#                              GPU driver's vulkan-1.dll is delay-loaded.
#
# ISA dispatch in this flattened tree is compile-time only: there is no
# GGML_BACKEND_DL, so ggml-cpu takes the paths the /arch macros select
# (__AVX__, __AVX2__; ggml-cpu-impl.h derives __FMA__/__F16C__ from
# __AVX2__ and __SSE3__/__SSSE3__ from __AVX__ under MSVC). GGML_AVX* are
# not defined: here they only feed cpu-feats.cpp's unused DL score. The
# Python side (superdictate/hardware.py, VARIANT_ARCH_FLAGS) selects among
# exactly these ids; selftest_isa checks the two lists agree.
#
# Two separate ggml pins (host vs. VAD), whose flat C symbols cannot share
# one image -- the same reason as on macOS.
#
# Built by windows/tools/build-engines.ps1; needs VS 2022 (C++ workload)
# and CMake 3.20+.

cmake_minimum_required(VERSION 3.20)
project(lexomorph_engines LANGUAGES C CXX)

if(NOT WIN32 OR NOT CMAKE_SIZEOF_VOID_P EQUAL 8)
  message(FATAL_ERROR "engines/ is the Windows x64 build")
endif()

set(CMAKE_C_STANDARD 17)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")

option(SD_LLM_HOST "Build the local LLM host variants" OFF)
option(SD_LLM_VULKAN "Give the LLM host variants the Vulkan backend" OFF)

get_filename_component(SD_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/../../../swift/Sources" ABSOLUTE)
set(SD_LLAMA "${SD_SOURCES}/llama_cpp_host")
set(SD_VAD "${SD_SOURCES}/silero_vad")

# No /arch here: every target adds its own (sd_isa_options). x64 MSVC
# without /arch generates SSE2 code only; /arch:SSE2 is not an x64 option.
set(SD_COMMON_OPTIONS /utf-8 /bigobj /permissive- /Zc:__cplusplus /W0)
set(SD_COMMON_DEFINITIONS
  _CRT_SECURE_NO_WARNINGS _USE_MATH_DEFINES NOMINMAX WIN32_LEAN_AND_MEAN
  GGML_USE_CPU GGML_USE_LLAMAFILE)

# The instruction-set profiles, as "<id>:<flag>" (flag "-" = none). The
# same ids and flags as VARIANT_ARCH_FLAGS in superdictate/hardware.py.
set(SD_LLM_VARIANTS "avx2:/arch:AVX2" "avx:/arch:AVX" "baseline:-")

function(sd_isa_options target flag)
  if(NOT flag STREQUAL "-")
    target_compile_options(${target} PRIVATE ${flag})
  endif()
endfunction()

# -- llm-host/<id>/lexomorph-llm-host.exe -----------------------------------

if(SD_LLM_HOST)
file(GLOB_RECURSE SD_LLAMA_SOURCES CONFIGURE_DEPENDS
  "${SD_LLAMA}/*.c" "${SD_LLAMA}/*.cpp")
# The .spv corpus is data (shipped next to the host), and ggml-blas.cpp is
# the Accelerate backend macOS links; Windows has no BLAS backend.
list(FILTER SD_LLAMA_SOURCES EXCLUDE REGEX "/vulkan-shaders/")
list(FILTER SD_LLAMA_SOURCES EXCLUDE REGEX "/ggml-blas\\.cpp$")
if(NOT SD_LLM_VULKAN)
  list(FILTER SD_LLAMA_SOURCES EXCLUDE REGEX "/ggml-vulkan/")
else()
  find_package(Vulkan REQUIRED)
  # The shader variants the vendored corpus holds (cooperative matrix,
  # integer dot, bfloat16, ...), recorded by scripts/vendor-llama-cpp.sh.
  # Without these macros ggml-vulkan.cpp never picks them: an RTX 4070 then
  # reported "int dot: 0 | matrix cores: none" and ran the slowest matmuls.
  file(STRINGS "${SD_LLAMA}/upstream/ggml-vulkan/glslc-support.txt" SD_VK_GLSLC_SUPPORT)
endif()

function(sd_add_llm_host id flag)
  set(target lexomorph-llm-host-${id})
  add_executable(${target} ${SD_LLAMA_SOURCES})
  set_target_properties(${target} PROPERTIES
    OUTPUT_NAME lexomorph-llm-host
    # The VS generator appends <Config>/ to the plain property.
    RUNTIME_OUTPUT_DIRECTORY_RELEASE "${CMAKE_BINARY_DIR}/llm-host/${id}"
    RUNTIME_OUTPUT_DIRECTORY_DEBUG "${CMAKE_BINARY_DIR}/llm-host-debug/${id}")
  target_compile_options(${target} PRIVATE ${SD_COMMON_OPTIONS})
  sd_isa_options(${target} "${flag}")
  target_compile_definitions(${target} PRIVATE
    ${SD_COMMON_DEFINITIONS}
    LLAMA_VERSION="ded522f8304554317e7ff8f88698dbbbca5425aa"
    LLAMA_COMMIT="ded522f8304554317e7ff8f88698dbbbca5425aa"
    GGML_VERSION="1.0.0"
    GGML_COMMIT="ded522f8304554317e7ff8f88698dbbbca5425aa")
  # Order matters, as in Package.swift: common/ before src/, because both
  # vendor a different unicode.h and common/jinja/ resolves it by search path.
  target_include_directories(${target} PRIVATE
    "${SD_LLAMA}/upstream"
    "${SD_LLAMA}/upstream/include"
    "${SD_LLAMA}/upstream/common"
    "${SD_LLAMA}/upstream/src"
    "${SD_LLAMA}/upstream/ggml-cpu"
    "${SD_LLAMA}/upstream/ggml-vulkan"
    "${SD_LLAMA}/upstream/vendor"
    "${SD_LLAMA}/upstream/vendor/cpp-httplib")
  target_link_libraries(${target} PRIVATE ws2_32 crypt32)
  if(SD_LLM_VULKAN)
    target_compile_definitions(${target} PRIVATE GGML_USE_VULKAN ${SD_VK_GLSLC_SUPPORT})
    # vulkan-1.dll is delay-loaded: a PC whose driver ships no Vulkan
    # loader still starts the host (CPU only). The bridge checks for the
    # loader in System32 before ggml registers the Vulkan backend
    # (superdictate_llm_host_main.cpp, vulkan_loader_present).
    target_link_libraries(${target} PRIVATE Vulkan::Vulkan delayimp)
    target_link_options(${target} PRIVATE "/DELAYLOAD:vulkan-1.dll")
  endif()
endfunction()

foreach(entry IN LISTS SD_LLM_VARIANTS)
  string(REPLACE ":" ";" parts "${entry}")
  list(GET parts 0 id)
  list(SUBLIST parts 1 -1 flag_parts)
  string(REPLACE ";" ":" flag "${flag_parts}")
  sd_add_llm_host(${id} "${flag}")
endforeach()
endif()

# -- silero-vad.dll (AVX2) and silero-vad-x64.dll (x64 baseline) ------------

file(GLOB_RECURSE SD_VAD_SOURCES CONFIGURE_DEPENDS
  "${SD_VAD}/upstream/*.c" "${SD_VAD}/upstream/*.cpp"
  "${SD_VAD}/upstream-vad/*.cpp")
list(FILTER SD_VAD_SOURCES EXCLUDE REGEX "/ggml-blas\\.cpp$")

function(sd_add_vad target flag)
  add_library(${target} SHARED ${SD_VAD_SOURCES})
  # whisper_vad.h declares plain extern "C" functions with no export macro;
  # exporting everything is what makes them reachable from ctypes.
  set_target_properties(${target} PROPERTIES WINDOWS_EXPORT_ALL_SYMBOLS ON)
  target_compile_options(${target} PRIVATE ${SD_COMMON_OPTIONS})
  sd_isa_options(${target} "${flag}")
  target_compile_definitions(${target} PRIVATE
    ${SD_COMMON_DEFINITIONS}
    GGML_VERSION="0.13.0"
    GGML_COMMIT="e705c5fed490514458bdd2eaddc43bd098fcce9b")
  target_include_directories(${target} PRIVATE
    "${SD_VAD}/upstream"
    "${SD_VAD}/upstream/include"
    "${SD_VAD}/upstream/ggml-cpu"
    "${SD_VAD}/upstream-vad"
    "${SD_VAD}/upstream-vad/include")
endfunction()

# The ids and flags of vad.py's VAD_VARIANTS.
sd_add_vad(silero-vad "/arch:AVX2")
sd_add_vad(silero-vad-x64 "-")
