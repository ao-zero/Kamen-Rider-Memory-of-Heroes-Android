#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Phase 4: Cross-compile native ARM64 shadPS4 + FEXCore guest CPU backend (bin/kr_core)
# Configured specifically for nixport (Debian Trixie ARM64):
#   1. ENABLE_FEX_GUEST_CPU=ON (x86-64 PS4 guest code -> ARM64 JIT)
#   2. ENABLE_BACHATA_RUNTIME=OFF (enables standard SDLAudioOut -> PulseAudio & SDL_INIT_GAMEPAD)
#   3. SDL_SHARED=ON (builds dynamic libSDL3.so.0 required by nixport's libfexpad.so virtual gamepad shim)
set -euo pipefail

cd -- "$(dirname -- "$0")/../.."
root="$PWD"
lock_file="$root/runtime/runtime-lock.json"
src_dir="${KR_RUNTIME_SRC:-$root/.local-deps/shadps4-arm64}"
stage_out="${KR_RUNTIME_STAGE:-$root/out/arm64-linux/runtime-stage}"
ccache_dir="${KR_CCACHE_DIR:-$root/.local-deps/ccache}"
mkdir -p "$ccache_dir"

die() { echo "build-runtime: $*" >&2; exit 1; }

repo_url="${KR_RUNTIME_REPO:-$(python3 -c "import json; print(json.load(open('$lock_file'))['repository'])")}"
repo_ref="${KR_RUNTIME_REF:-$(python3 -c "import json; print(json.load(open('$lock_file'))['commit'])")}"
builder_image="${KR_BUILDER_IMAGE:-$(python3 -c "import json; print(json.load(open('$lock_file'))['builder_image'])")}"

echo "=== Phase 4 Runtime Builder: shadPS4 ARM64 + FEXCore + Dynamic SDL3 (nixport) ==="
echo "  Repository : $repo_url"
echo "  Pinned Ref : $repo_ref"
echo "  Source Dir : $src_dir"
echo "  Stage Out  : $stage_out"

# ---- Step 1: Checkout clean pinned shadps4-arm64 + submodules ----------------
if [[ ! -d "$src_dir/.git" ]]; then
    mkdir -p "$(dirname "$src_dir")"
    git clone --filter=blob:none "$repo_url" "$src_dir"
fi
git -C "$src_dir" fetch --depth 1 origin "$repo_ref" || git -C "$src_dir" fetch origin
git -C "$src_dir" reset --hard
git -C "$src_dir" checkout --force "$repo_ref"
git -C "$src_dir" submodule sync --recursive
git -C "$src_dir" submodule foreach --recursive git reset --hard || true
git -C "$src_dir" submodule update --init --recursive --depth 1 --jobs 8

# ---- Step 2: Patch source tree for nixport (SDLAudioOut + SDL_INIT_GAMEPAD + libSDL3.so.0) ----
python3 - "$src_dir" <<'PY'
import sys
from pathlib import Path

src = Path(sys.argv[1])

# 1) Guard bachata_audio_out.cpp and driver.cpp ReportPresentedFrame() when ENABLE_BACHATA_RUNTIME=OFF
cm = src / "CMakeLists.txt"
cm_txt = cm.read_text(encoding="utf-8")
target_audio = "              src/core/libraries/audio/bachata_audio_out.cpp\n"
if target_audio in cm_txt:
    cm_txt = cm_txt.replace(target_audio, "")
    cm_txt = cm_txt.replace(
        "if (ENABLE_BACHATA_RUNTIME)\n    target_compile_definitions(shadps4 PRIVATE ENABLE_BACHATA_RUNTIME)\n    target_sources(shadps4 PRIVATE\n",
        "if (ENABLE_BACHATA_RUNTIME)\n    target_compile_definitions(shadps4 PRIVATE ENABLE_BACHATA_RUNTIME)\n    target_sources(shadps4 PRIVATE\n        src/core/libraries/audio/bachata_audio_out.cpp\n",
    )
    cm.write_text(cm_txt, encoding="utf-8")
    print("[patch] Guarded bachata_audio_out.cpp behind ENABLE_BACHATA_RUNTIME")

vo_drv = src / "src" / "core" / "libraries" / "videoout" / "driver.cpp"
vo_txt = vo_drv.read_text(encoding="utf-8")
assert "    Platform::Bachata::ReportPresentedFrame();\n" in vo_txt, "ReportPresentedFrame not found in driver.cpp"
vo_txt = vo_txt.replace(
    '#include "platform/bachata/runtime_client.h"\n',
    '#ifdef ENABLE_BACHATA_RUNTIME\n#include "platform/bachata/runtime_client.h"\n#endif\n',
    1,
).replace(
    "    Platform::Bachata::ReportPresentedFrame();\n",
    "#ifdef ENABLE_BACHATA_RUNTIME\n    Platform::Bachata::ReportPresentedFrame();\n#endif\n",
    1,
)
vo_drv.write_text(vo_txt, encoding="utf-8")
print("[patch] Guarded Platform::Bachata::ReportPresentedFrame() in videoout/driver.cpp")

# 2) Build bundled SDL3 as a SHARED library (libSDL3.so.0) with dynamic PulseAudio enabled
ext_cm = src / "externals" / "CMakeLists.txt"
ext_txt = ext_cm.read_text(encoding="utf-8")
sdl_orig = """# SDL3
if (NOT TARGET SDL3::SDL3)
    set(SDL_TEST_LIBRARY OFF)
    set(SDL_PIPEWIRE OFF)
    set(SDL_AVX512F OFF)
    add_subdirectory(sdl3)
endif()"""
sdl_new = """# SDL3 (Dynamic shared library required by nixport libfexpad.so virtual gamepad shim)
if (NOT TARGET SDL3::SDL3)
    set(SDL_TEST_LIBRARY OFF)
    set(SDL_PIPEWIRE OFF)
    set(SDL_AVX512F OFF)
    set(SDL_SHARED ON CACHE BOOL "" FORCE)
    set(SDL_STATIC OFF CACHE BOOL "" FORCE)
    set(SDL_PULSEAUDIO ON CACHE BOOL "" FORCE)
    set(SDL_PULSEAUDIO_SHARED ON CACHE BOOL "" FORCE)
    set(SDL_ALSA ON CACHE BOOL "" FORCE)
    set(SDL_ALSA_SHARED ON CACHE BOOL "" FORCE)
    add_subdirectory(sdl3)
endif()"""
assert sdl_orig in ext_txt, "Expected SDL3 block not found in externals/CMakeLists.txt"
ext_cm.write_text(ext_txt.replace(sdl_orig, sdl_new, 1), encoding="utf-8")
print("[patch] Configured externals/sdl3 as shared libSDL3.so.0 + PulseAudio")

# 3) Keep Android X11/VM safety guards in sdl_window.cpp & emulator.cpp when ENABLE_BACHATA_RUNTIME=OFF
sw = src / "src" / "sdl_window.cpp"
sw_txt = sw.read_text(encoding="utf-8")
assert "#ifdef ENABLE_BACHATA_RUNTIME\n    SDL_SetNumberProperty(props, SDL_PROP_WINDOW_CREATE_X_NUMBER, 0);" in sw_txt
sw_txt = sw_txt.replace(
    "#ifdef ENABLE_BACHATA_RUNTIME\n    SDL_SetNumberProperty(props, SDL_PROP_WINDOW_CREATE_X_NUMBER, 0);",
    "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n    SDL_SetNumberProperty(props, SDL_PROP_WINDOW_CREATE_X_NUMBER, 0);",
    1,
)
assert "void WindowSDL::SetIcon(const std::filesystem::path& path) {\n#ifdef ENABLE_BACHATA_RUNTIME" in sw_txt
sw_txt = sw_txt.replace(
    "void WindowSDL::SetIcon(const std::filesystem::path& path) {\n#ifdef ENABLE_BACHATA_RUNTIME",
    "void WindowSDL::SetIcon(const std::filesystem::path& path) {\n#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)",
    1,
)
sw.write_text(sw_txt, encoding="utf-8")
print("[patch] Preserved X11 (0,0) origin and SetIcon WSI guard on __aarch64__ in sdl_window.cpp")

em = src / "src" / "emulator.cpp"
em_txt = em.read_text(encoding="utf-8")
orig_em_early = """#ifndef ENABLE_BACHATA_RUNTIME
    memory = Core::Memory::Instance();
#endif
    controllers = Common::Singleton<Input::GameControllers>::Instance();
#ifndef ENABLE_BACHATA_RUNTIME
    linker = Common::Singleton<Core::Linker>::Instance();
#endif"""
new_em_early = """#if !defined(ENABLE_BACHATA_RUNTIME) && !defined(__aarch64__)
    memory = Core::Memory::Instance();
#endif
    controllers = Common::Singleton<Input::GameControllers>::Instance();
#if !defined(ENABLE_BACHATA_RUNTIME) && !defined(__aarch64__)
    linker = Common::Singleton<Core::Linker>::Instance();
#endif"""
orig_em_late = """#ifdef ENABLE_BACHATA_RUNTIME
    memory = Core::Memory::Instance();
    linker = Common::Singleton<Core::Linker>::Instance();
#endif"""
new_em_late = """#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)
    memory = Core::Memory::Instance();
    linker = Common::Singleton<Core::Linker>::Instance();
#endif"""
assert orig_em_early in em_txt and orig_em_late in em_txt, "Expected memory/linker init guards not found in emulator.cpp"
em_txt = em_txt.replace(orig_em_early, new_em_early, 1).replace(orig_em_late, new_em_late, 1)
em.write_text(em_txt, encoding="utf-8")
print("[patch] Deferred Core::Memory & Core::Linker init until after WindowSDL on __aarch64__")

# 3b) Preserve Android 39-bit VA (USER_MAX=0x3FFFFFFFFF) and /proc/self/maps gap mapper in address_space.cpp
as_cpp = src / "src" / "core" / "address_space.cpp"
as_txt = as_cpp.read_text(encoding="utf-8")
for orig, repl, label in [
    (
        "#if defined(ENABLE_BACHATA_RUNTIME)\n// Android devices commonly expose a 39-bit userspace.",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n// Android devices commonly expose a 39-bit userspace.",
        "USER_MAX 39-bit VA",
    ),
    (
        "#if defined(ENABLE_BACHATA_RUNTIME)\n        std::vector<std::pair<VAddr, VAddr>> occupied_ranges;",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n        std::vector<std::pair<VAddr, VAddr>> occupied_ranges;",
        "/proc/self/maps gap mapper",
    ),
    (
        "#ifdef ENABLE_BACHATA_RUNTIME\n        for (const auto [mapped_begin, mapped_end] : occupied_ranges) {",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n        for (const auto [mapped_begin, mapped_end] : occupied_ranges) {",
        "subtract occupied_ranges",
    ),
    (
        "#if !defined(__FreeBSD__) && !defined(ENABLE_BACHATA_RUNTIME)\n        madvise(virtual_base, virtual_size, MADV_HUGEPAGE);",
        "#if !defined(__FreeBSD__) && !defined(ENABLE_BACHATA_RUNTIME) && !defined(__aarch64__)\n        madvise(virtual_base, virtual_size, MADV_HUGEPAGE);",
        "skip MADV_HUGEPAGE on Android",
    ),
]:
    assert orig in as_txt, f"Expected block ({label}) not found in src/core/address_space.cpp"
    as_txt = as_txt.replace(orig, repl, 1)
as_cpp.write_text(as_txt, encoding="utf-8")
print("[patch] Preserved Android 39-bit VA & /proc/self/maps gap mapper in address_space.cpp")

# 3b2) Preserve remaining Android ARM64 safety guards when ENABLE_BACHATA_RUNTIME=OFF:
#   - vk_pipeline_serialization.cpp: skip WarmUp() (cached Shader::Info embeds guest ptrs -> SIGSEGV in __libc_free)
#   - sys_net.cpp: keep offline P2PSocket fallback so Android sandbox never kills AF_INET sockets
#   - user_manager.cpp: skip interactive stdin AskMigrationOption() prompt
for rel_path, orig, repl, label in [
    (
        "src/video_core/renderer_vulkan/vk_pipeline_serialization.cpp",
        "#ifdef ENABLE_BACHATA_RUNTIME\n    // Cached Shader::Info / pipeline keys can embed guest pointers.",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n    // Cached Shader::Info / pipeline keys can embed guest pointers.",
        "PipelineCache::WarmUp skip",
    ),
    (
        "src/core/libraries/network/sys_net.cpp",
        "#ifdef ENABLE_BACHATA_RUNTIME\n    // Android's app sandbox can terminate the glibc host process",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n    // Android's app sandbox can terminate the glibc host process",
        "sys_net offline AF_INET guard",
    ),
    (
        "src/core/user_manager.cpp",
        "#ifdef ENABLE_BACHATA_RUNTIME\n                constexpr TransferOption user_choice = TransferOption::Nothing;",
        "#if defined(ENABLE_BACHATA_RUNTIME) || defined(__aarch64__)\n                constexpr TransferOption user_choice = TransferOption::Nothing;",
        "user_manager non-interactive migration",
    ),
]:
    p = src / rel_path
    txt = p.read_text(encoding="utf-8")
    assert orig in txt, f"Expected block ({label}) not found in {rel_path}"
    p.write_text(txt.replace(orig, repl, 1), encoding="utf-8")
    print(f"[patch] Preserved {label} on __aarch64__ in {rel_path}")

# 3c) Add dladdr() + backtrace() in signals.cpp and rasterizer/presenter stage markers
sig_cpp = src / "src" / "core" / "signals.cpp"
sig_txt = sig_cpp.read_text(encoding="utf-8")
assert "#include <csignal>\n#include <pthread.h>\n" in sig_txt
sig_txt = sig_txt.replace(
    "#include <csignal>\n#include <pthread.h>\n",
    "#include <csignal>\n#include <cstdio>\n#include <dlfcn.h>\n#include <execinfo.h>\n#include <pthread.h>\n#include <unistd.h>\n",
    1,
)
sig_target = '            UNREACHABLE_MSG("Unhandled access violation at code address {}: {} address {}",'
assert sig_target in sig_txt
sig_dladdr = (
    '            Dl_info dli{};\n'
    '            if (dladdr(code_address, &dli) != 0) {\n'
    '                std::fprintf(stderr, "CRASH_SYMBOL: file=%s sym=%s offset=0x%lx fault=%p\\n",\n'
    '                             dli.dli_fname ? dli.dli_fname : "<unknown>",\n'
    '                             dli.dli_sname ? dli.dli_sname : "<unknown>",\n'
    '                             static_cast<unsigned long>(reinterpret_cast<uintptr_t>(code_address) -\n'
    '                                                        reinterpret_cast<uintptr_t>(dli.dli_fbase)),\n'
    '                             info->si_addr);\n'
    '            }\n'
    '            void* bt[32];\n'
    '            int bt_n = backtrace(bt, 32);\n'
    '            std::fprintf(stderr, "CRASH_BACKTRACE (%d frames):\\n", bt_n);\n'
    '            std::fflush(stderr);\n'
    '            backtrace_symbols_fd(bt, bt_n, STDERR_FILENO);\n'
    + sig_target
)
sig_cpp.write_text(sig_txt.replace(sig_target, sig_dladdr, 1), encoding="utf-8")
print("[patch] Added dladdr() + backtrace() crash symbolizer in src/core/signals.cpp")

bc_cpp = src / "src" / "video_core" / "buffer_cache" / "buffer_cache.cpp"
bc_txt = bc_cpp.read_text(encoding="utf-8")
assert '    Vulkan::SetObjectName(instance.GetDevice(), gds_buffer.Handle(), "GDS Buffer");\n' in bc_txt
bc_cpp.write_text(
    "#include <cstdio>\n" + bc_txt.replace(
        '    Vulkan::SetObjectName(instance.GetDevice(), gds_buffer.Handle(), "GDS Buffer");\n',
        '    std::fprintf(stderr, "BACHATA_BUFFERCACHE_BODY\\n");\n    std::fflush(stderr);\n    Vulkan::SetObjectName(instance.GetDevice(), gds_buffer.Handle(), "GDS Buffer");\n',
        1,
    ),
    encoding="utf-8",
)
tc_cpp = src / "src" / "video_core" / "texture_cache" / "texture_cache.cpp"
tc_txt = tc_cpp.read_text(encoding="utf-8")
assert "    const auto null_id = GetNullImage(vk::Format::eR8G8B8A8Unorm);\n" in tc_txt
tc_cpp.write_text(
    "#include <cstdio>\n" + tc_txt.replace(
        "    const auto null_id = GetNullImage(vk::Format::eR8G8B8A8Unorm);\n",
        '    std::fprintf(stderr, "BACHATA_TEXTURECACHE_BODY\\n");\n    std::fflush(stderr);\n    const auto null_id = GetNullImage(vk::Format::eR8G8B8A8Unorm);\n',
        1,
    ),
    encoding="utf-8",
)
pc_cpp = src / "src" / "video_core" / "renderer_vulkan" / "vk_pipeline_cache.cpp"
pc_txt = pc_cpp.read_text(encoding="utf-8")
assert "    const auto& vk12_props = instance.GetVk12Properties();\n" in pc_txt
pc_cpp.write_text(
    "#include <cstdio>\n" + pc_txt.replace(
        "    const auto& vk12_props = instance.GetVk12Properties();\n",
        '    std::fprintf(stderr, "BACHATA_PIPELINECACHE_BODY\\n");\n    std::fflush(stderr);\n    const auto& vk12_props = instance.GetVk12Properties();\n',
        1,
    ),
    encoding="utf-8",
)
print("[patch] Added BufferCache/TextureCache/PipelineCache stage markers")

vp_cpp = src / "src" / "video_core" / "renderer_vulkan" / "vk_presenter.cpp"
vp_txt = vp_cpp.read_text(encoding="utf-8")
assert "    const u32 num_images = swapchain.GetImageCount();\n" in vp_txt
vp_txt = vp_txt.replace(
    "    const u32 num_images = swapchain.GetImageCount();\n",
    '    std::fprintf(stderr, "BACHATA_RASTERIZER_READY\\n");\n    std::fflush(stderr);\n    const u32 num_images = swapchain.GetImageCount();\n',
    1,
)
assert "    ImGui::Layer::AddLayer(Common::Singleton<Core::Devtools::Layer>::Instance());\n" in vp_txt
vp_txt = vp_txt.replace(
    "    ImGui::Layer::AddLayer(Common::Singleton<Core::Devtools::Layer>::Instance());\n",
    '    std::fprintf(stderr, "BACHATA_PRESENTER_READY\\n");\n    std::fflush(stderr);\n    ImGui::Layer::AddLayer(Common::Singleton<Core::Devtools::Layer>::Instance());\n',
    1,
)
vp_cpp.write_text(vp_txt, encoding="utf-8")
print("[patch] Added presenter stage markers in src/video_core/renderer_vulkan/vk_presenter.cpp")

# 3d) Fix Mono Boehm GC stop-the-world (signal 30) deadlock on ARM64/FEX:
#     - Make PendingOrbisSignal volatile + signal-fenced, loop FlushPendingOrbisSignal
#       for back-to-back kills, and remove non-async-signal-safe fprintf from SigactionHandler.
#     - Flush deferred guest signals in all remaining blocking HLE waits (EventFlag, Equeue,
#       pthread_join/once, sceKernelNanosleep/Usleep, VideoOut WaitVblank/WaitVoLabel, AudioOut)
#       with mutexes unlocked so Mono GC never stalls at 0 FPS waiting on a parked thread.
fex_flush_decl = (
    "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
    "namespace Core::Fex {\n"
    "void FlushPendingGuestOrbisSignal() noexcept;\n"
    "} // namespace Core::Fex\n"
    "#endif\n"
)

for rel_path, orig, repl, label in [
    (
        "src/core/fex/fex_guest_engine.cpp",
        "struct PendingOrbisSignalState final {\n"
        "  std::uintptr_t Handler {};\n"
        "  int OrbisSig {};\n"
        "  bool Pending {};\n"
        "  bool Flushing {};",
        "struct PendingOrbisSignalState final {\n"
        "  volatile std::uintptr_t Handler {};\n"
        "  volatile int OrbisSig {};\n"
        "  volatile bool Pending {};\n"
        "  bool Flushing {};",
        "fex_guest_engine volatile PendingOrbisSignal",
    ),
    (
        "src/core/fex/fex_guest_engine.cpp",
        "  void FlushPendingOrbisSignal() {\n"
        "    if (!PendingOrbisSignal.Pending || PendingOrbisSignal.Flushing ||\n"
        "        ActiveFexExecution.Context == nullptr || ActiveFexExecution.Thread == nullptr ||\n"
        "        PendingOrbisSignal.Handler == 0) {\n"
        "      return;\n"
        "    }\n"
        "    const auto handler = PendingOrbisSignal.Handler;\n"
        "    const auto sig = PendingOrbisSignal.OrbisSig;\n"
        "    PendingOrbisSignal.Pending = false;\n"
        "    PendingOrbisSignal.Handler = 0;\n"
        "    PendingOrbisSignal.Flushing = true;",
        "  void FlushPendingOrbisSignal() {\n"
        "    while (PendingOrbisSignal.Pending && !PendingOrbisSignal.Flushing &&\n"
        "           ActiveFexExecution.Context != nullptr && ActiveFexExecution.Thread != nullptr &&\n"
        "           PendingOrbisSignal.Handler != 0) {\n"
        "      std::atomic_signal_fence(std::memory_order_acquire);\n"
        "      const auto handler = PendingOrbisSignal.Handler;\n"
        "      const auto sig = PendingOrbisSignal.OrbisSig;\n"
        "      PendingOrbisSignal.Pending = false;\n"
        "      PendingOrbisSignal.Handler = 0;\n"
        "      PendingOrbisSignal.Flushing = true;",
        "fex_guest_engine FlushPendingOrbisSignal loop open",
    ),
    (
        "src/core/fex/fex_guest_engine.cpp",
        "    // Restore interrupted frame for resume (HLE or JIT trampoline).\n"
        "    std::copy(saved_gprs.begin(), saved_gprs.end(), std::begin(state.gregs));\n"
        "    state.rip = saved_rip;\n"
        "    state.gregs[REG_RSP] = saved_rsp;\n"
        "    PendingOrbisSignal.Flushing = false;\n"
        "  }",
        "    // Restore interrupted frame for resume (HLE or JIT trampoline).\n"
        "    std::copy(saved_gprs.begin(), saved_gprs.end(), std::begin(state.gregs));\n"
        "    state.rip = saved_rip;\n"
        "    state.gregs[REG_RSP] = saved_rsp;\n"
        "    PendingOrbisSignal.Flushing = false;\n"
        "    }\n"
        "  }",
        "fex_guest_engine FlushPendingOrbisSignal loop close",
    ),
    (
        "src/core/fex/fex_guest_engine.cpp",
        "  PendingOrbisSignal.Handler = guest_handler;\n"
        "  PendingOrbisSignal.OrbisSig = orbis_sig;\n"
        "  PendingOrbisSignal.Pending = true;\n"
        "  PendingOrbisSignal.HasHostSnapshot = false;\n"
        "  const bool active = ActiveFexExecution.Thread != nullptr &&\n"
        "                      ActiveFexExecution.Syscalls != nullptr;\n"
        "\n"
        "  std::uint64_t host_pc = 0;\n"
        "  std::uint64_t host_sp = 0;\n"
        "  bool in_jit = false;\n"
        "\n"
        "#if defined(__aarch64__)\n"
        "  if (rawContext != nullptr) {\n"
        "    const auto* context = reinterpret_cast<const ucontext_t*>(rawContext);\n"
        "    host_pc = static_cast<std::uint64_t>(context->uc_mcontext.pc);\n"
        "    host_sp = static_cast<std::uint64_t>(context->uc_mcontext.sp);\n"
        "    if (ActiveFexExecution.Context != nullptr && ActiveFexExecution.Thread != nullptr) {\n"
        "      in_jit = ActiveFexExecution.Context->IsAddressInCodeBuffer(\n"
        "          ActiveFexExecution.Thread, static_cast<std::uintptr_t>(host_pc));\n"
        "    }\n"
        "  }\n"
        "#else\n"
        "  static_cast<void>(rawContext);\n"
        "#endif\n"
        "\n"
        "  std::fprintf(stderr,\n"
        '               "BACHATA_FEX_SIGNAL defer orbis_sig=%d handler=%#lx active=%d host_pc=%#lx host_sp=%#lx in_jit=%d\\n",\n'
        "               orbis_sig, static_cast<unsigned long>(guest_handler), active ? 1 : 0,\n"
        "               static_cast<unsigned long>(host_pc), static_cast<unsigned long>(host_sp),\n"
        "               in_jit ? 1 : 0);",
        "  static_cast<void>(rawContext);\n"
        "  PendingOrbisSignal.Handler = guest_handler;\n"
        "  PendingOrbisSignal.OrbisSig = orbis_sig;\n"
        "  PendingOrbisSignal.HasHostSnapshot = false;\n"
        "  std::atomic_signal_fence(std::memory_order_release);\n"
        "  PendingOrbisSignal.Pending = true;",
        "fex_guest_engine async-signal-safe DeliverGuestOrbisSignal",
    ),
    (
        "src/core/libraries/kernel/threads/event_flag.cpp",
        "#include <condition_variable>\n#include <mutex>\n#include <thread>\n",
        "#include <algorithm>\n#include <chrono>\n#include <condition_variable>\n#include <mutex>\n#include <thread>\n"
        + fex_flush_decl,
        "event_flag FEX flush decl",
    ),
    (
        "src/core/libraries/kernel/threads/event_flag.cpp",
        "        if (infinitely) {\n"
        "            m_cond_var.wait(lock, waitFunc);\n"
        "        } else {\n"
        "            if (!m_cond_var.wait_for(lock, std::chrono::microseconds(micros), waitFunc)) {\n"
        "                if (result != nullptr) {\n"
        "                    *result = m_bits;\n"
        "                }\n"
        "                *ptr_micros = 0;\n"
        "                --m_waiting_threads;\n"
        "                return ORBIS_KERNEL_ERROR_ETIMEDOUT;\n"
        "            }\n"
        "        }",
        "        if (infinitely) {\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "            while (!waitFunc()) {\n"
        "                if (m_cond_var.wait_for(lock, std::chrono::milliseconds{25}, waitFunc)) {\n"
        "                    break;\n"
        "                }\n"
        "                lock.unlock();\n"
        "                Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "                lock.lock();\n"
        "            }\n"
        "#else\n"
        "            m_cond_var.wait(lock, waitFunc);\n"
        "#endif\n"
        "        } else {\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "            const auto deadline =\n"
        "                std::chrono::steady_clock::now() + std::chrono::microseconds(micros);\n"
        "            bool signaled = waitFunc();\n"
        "            while (!signaled) {\n"
        "                const auto now = std::chrono::steady_clock::now();\n"
        "                if (now >= deadline) {\n"
        "                    break;\n"
        "                }\n"
        "                const auto slice = std::min(\n"
        "                    std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - now),\n"
        "                    std::chrono::duration_cast<std::chrono::nanoseconds>(\n"
        "                        std::chrono::milliseconds{25}));\n"
        "                if (m_cond_var.wait_for(lock, slice, waitFunc)) {\n"
        "                    signaled = true;\n"
        "                    break;\n"
        "                }\n"
        "                lock.unlock();\n"
        "                Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "                lock.lock();\n"
        "                signaled = waitFunc();\n"
        "            }\n"
        "            if (!signaled) {\n"
        "#else\n"
        "            if (!m_cond_var.wait_for(lock, std::chrono::microseconds(micros), waitFunc)) {\n"
        "#endif\n"
        "                if (result != nullptr) {\n"
        "                    *result = m_bits;\n"
        "                }\n"
        "                *ptr_micros = 0;\n"
        "                --m_waiting_threads;\n"
        "                return ORBIS_KERNEL_ERROR_ETIMEDOUT;\n"
        "            }\n"
        "        }",
        "event_flag FEX signal flush",
    ),
    (
        "src/core/libraries/kernel/equeue.cpp",
        "#include <thread>\n",
        "#include <algorithm>\n#include <chrono>\n#include <thread>\n" + fex_flush_decl,
        "equeue FEX flush decl",
    ),
    (
        "src/core/libraries/kernel/equeue.cpp",
        "    if (micros == 0) {\n"
        "        // Wait indefinitely for events\n"
        "        std::unique_lock lock{m_mutex};\n"
        "        m_cond.wait(lock, predicate);\n"
        "    } else {\n"
        "        // Wait up until the timeout value\n"
        "        std::unique_lock lock{m_mutex};\n"
        "        m_cond.wait_for(lock, std::chrono::microseconds(micros), predicate);\n"
        "    }",
        "    if (micros == 0) {\n"
        "        // Wait indefinitely for events\n"
        "        std::unique_lock lock{m_mutex};\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "        for (;;) {\n"
        "            if (m_cond.wait_for(lock, std::chrono::milliseconds{25}, predicate)) {\n"
        "                break;\n"
        "            }\n"
        "            lock.unlock();\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            lock.lock();\n"
        "        }\n"
        "#else\n"
        "        m_cond.wait(lock, predicate);\n"
        "#endif\n"
        "    } else {\n"
        "        // Wait up until the timeout value\n"
        "        std::unique_lock lock{m_mutex};\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "        const auto deadline =\n"
        "            std::chrono::steady_clock::now() + std::chrono::microseconds(micros);\n"
        "        for (;;) {\n"
        "            const auto now = std::chrono::steady_clock::now();\n"
        "            if (now >= deadline) {\n"
        "                predicate();\n"
        "                break;\n"
        "            }\n"
        "            const auto slice = std::min(\n"
        "                std::chrono::duration_cast<std::chrono::nanoseconds>(deadline - now),\n"
        "                std::chrono::duration_cast<std::chrono::nanoseconds>(\n"
        "                    std::chrono::milliseconds{25}));\n"
        "            if (m_cond.wait_for(lock, slice, predicate)) {\n"
        "                break;\n"
        "            }\n"
        "            lock.unlock();\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            lock.lock();\n"
        "        }\n"
        "#else\n"
        "        m_cond.wait_for(lock, std::chrono::microseconds(micros), predicate);\n"
        "#endif\n"
        "    }",
        "equeue FEX signal flush",
    ),
    (
        "src/core/libraries/kernel/threads/pthread.cpp",
        "#include <span>\n",
        "#include <chrono>\n#include <span>\n#include <thread>\n" + fex_flush_decl,
        "pthread FEX flush decl",
    ),
    (
        "src/core/libraries/kernel/threads/pthread.cpp",
        "    while (pthread->tid.load() != TidTerminated) {\n"
        "        //_thr_testcancel(curthread);\n"
        "        ASSERT(abstime == nullptr);\n"
        "        pthread->tid.wait(tid);\n"
        "    }",
        "    while (pthread->tid.load() != TidTerminated) {\n"
        "        //_thr_testcancel(curthread);\n"
        "        ASSERT(abstime == nullptr);\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "        Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "        std::this_thread::sleep_for(std::chrono::milliseconds{5});\n"
        "#else\n"
        "        pthread->tid.wait(tid);\n"
        "#endif\n"
        "    }",
        "pthread_join FEX signal flush",
    ),
    (
        "src/core/libraries/kernel/threads/pthread.cpp",
        "        } else if (state == PthreadOnceState::InProgress) {\n"
        "            if (once_control->state.compare_exchange_strong(state, PthreadOnceState::Wait,\n"
        "                                                            std::memory_order_acquire)) {\n"
        "                once_control->state.wait(PthreadOnceState::Wait);\n"
        "            }\n"
        "        } else if (state == PthreadOnceState::Wait) {\n"
        "            once_control->state.wait(state);\n"
        "        }",
        "        } else if (state == PthreadOnceState::InProgress) {\n"
        "            if (once_control->state.compare_exchange_strong(state, PthreadOnceState::Wait,\n"
        "                                                            std::memory_order_acquire)) {\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "                Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "                std::this_thread::sleep_for(std::chrono::milliseconds{1});\n"
        "#else\n"
        "                once_control->state.wait(PthreadOnceState::Wait);\n"
        "#endif\n"
        "            }\n"
        "        } else if (state == PthreadOnceState::Wait) {\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            std::this_thread::sleep_for(std::chrono::milliseconds{1});\n"
        "#else\n"
        "            once_control->state.wait(state);\n"
        "#endif\n"
        "        }",
        "pthread_once FEX signal flush",
    ),
    (
        "src/core/libraries/kernel/time.cpp",
        "#include <ctime>\n#include <thread>\n",
        "#include <ctime>\n#include <thread>\n" + fex_flush_decl,
        "time FEX flush decl",
    ),
    (
        "src/core/libraries/kernel/time.cpp",
        "    std::chrono::nanoseconds remain;\n"
        "    const auto uninterrupted = Common::AccurateSleep(duration, &remain, interruptible);",
        "    std::chrono::nanoseconds remain{};\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "    bool uninterrupted = true;\n"
        "    if (interruptible) {\n"
        "        uninterrupted = Common::AccurateSleep(duration, &remain, true);\n"
        "        Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "    } else {\n"
        "        auto left = duration;\n"
        "        while (left.count() > 0 && !Common::AccurateSleep(left, &remain, true)) {\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            left = remain;\n"
        "        }\n"
        "        remain = std::chrono::nanoseconds{0};\n"
        "    }\n"
        "#else\n"
        "    const auto uninterrupted = Common::AccurateSleep(duration, &remain, interruptible);\n"
        "#endif",
        "time nanosleep/usleep FEX signal flush",
    ),
    (
        "src/core/libraries/videoout/driver.h",
        "#include <condition_variable>\n#include <mutex>\n#include <queue>\n",
        "#include <chrono>\n#include <condition_variable>\n#include <mutex>\n#include <queue>\n"
        + fex_flush_decl,
        "videoout driver.h FEX flush decl",
    ),
    (
        "src/core/libraries/videoout/driver.h",
        "    void WaitVoLabel(auto&& pred) {\n"
        "        std::unique_lock lk{vo_mutex};\n"
        "        vo_cv.wait(lk, pred);\n"
        "    }",
        "    void WaitVoLabel(auto&& pred) {\n"
        "        std::unique_lock lk{vo_mutex};\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "        while (!pred()) {\n"
        "            if (vo_cv.wait_for(lk, std::chrono::milliseconds{25}, pred)) {\n"
        "                break;\n"
        "            }\n"
        "            lk.unlock();\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            lk.lock();\n"
        "        }\n"
        "#else\n"
        "        vo_cv.wait(lk, pred);\n"
        "#endif\n"
        "    }",
        "videoout WaitVoLabel FEX signal flush",
    ),
    (
        "src/core/libraries/videoout/video_out.cpp",
        "    std::unique_lock lock{port->vo_mutex};\n"
        "    const auto prev_counter = port->vblank_status.count;\n"
        "    port->vblank_cv.wait(lock, [&]() { return prev_counter != port->vblank_status.count; });",
        "    std::unique_lock lock{port->vo_mutex};\n"
        "    const auto prev_counter = port->vblank_status.count;\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "    while (prev_counter == port->vblank_status.count) {\n"
        "        if (port->vblank_cv.wait_for(lock, std::chrono::milliseconds{25},\n"
        "                                     [&]() { return prev_counter != port->vblank_status.count; })) {\n"
        "            break;\n"
        "        }\n"
        "        lock.unlock();\n"
        "        Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "        lock.lock();\n"
        "    }\n"
        "#else\n"
        "    port->vblank_cv.wait(lock, [&]() { return prev_counter != port->vblank_status.count; });\n"
        "#endif",
        "videoout WaitVblank FEX signal flush",
    ),
    (
        "src/core/libraries/audio/audioout.cpp",
        "#include <cstring>\n#include <memory>\n",
        "#include <chrono>\n#include <cstring>\n#include <memory>\n" + fex_flush_decl,
        "audioout FEX flush decl",
    ),
    (
        "src/core/libraries/audio/audioout.cpp",
        "        std::unique_lock lock{port->mutex};\n"
        "        port->output_cv.wait(lock, [&] { return !port->output_ready; });",
        "        std::unique_lock lock{port->mutex};\n"
        "#ifdef SHADPS4_ENABLE_FEX_GUEST_CPU\n"
        "        while (port->output_ready) {\n"
        "            if (port->output_cv.wait_for(lock, std::chrono::milliseconds{25},\n"
        "                                         [&] { return !port->output_ready; })) {\n"
        "                break;\n"
        "            }\n"
        "            lock.unlock();\n"
        "            Core::Fex::FlushPendingGuestOrbisSignal();\n"
        "            lock.lock();\n"
        "        }\n"
        "#else\n"
        "        port->output_cv.wait(lock, [&] { return !port->output_ready; });\n"
        "#endif",
        "audioout sceAudioOutOutput FEX signal flush",
    ),
]:
    p = src / rel_path
    txt = p.read_text(encoding="utf-8")
    assert orig in txt, f"Expected block ({label}) not found in {rel_path}"
    p.write_text(txt.replace(orig, repl, 1), encoding="utf-8")
    print(f"[patch] Applied {label} in {rel_path}")

# 4) Switch build-shadps4-arm64.sh to ENABLE_BACHATA_RUNTIME=OFF, add $ORIGIN/../lib rpath, and wire ccache
bs = src / "runtime" / "scripts" / "build-shadps4-arm64.sh"
bs_txt = bs.read_text(encoding="utf-8")
assert "-DENABLE_BACHATA_RUNTIME=ON" in bs_txt, "ENABLE_BACHATA_RUNTIME=ON not found in build-shadps4-arm64.sh"
bs_txt = bs_txt.replace("-DENABLE_BACHATA_RUNTIME=ON", "-DENABLE_BACHATA_RUNTIME=OFF")
bs_txt = bs_txt.replace(
    '-DCMAKE_EXE_LINKER_FLAGS:STRING="-L$arm64_link_dir -Wl,--build-id=sha1"',
    '-DCMAKE_EXE_LINKER_FLAGS:STRING="-L$arm64_link_dir -Wl,--build-id=sha1 -Wl,-rpath,\\$ORIGIN/../lib"',
)
bs_txt = bs_txt.replace(
    "  -DCMAKE_CXX_COMPILER=clang++ \\\n",
    "  -DCMAKE_CXX_COMPILER=clang++ \\\n  -DCMAKE_C_COMPILER_LAUNCHER=ccache \\\n  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \\\n",
    1,
)
bs.write_text(bs_txt, encoding="utf-8")

fex_bs = src / "runtime" / "scripts" / "build-fexcore-smoke-aarch64.sh"
fex_txt = fex_bs.read_text(encoding="utf-8")
assert "  -DCMAKE_CXX_COMPILER=clang++ \\\n" in fex_txt
fex_bs.write_text(
    fex_txt.replace(
        "  -DCMAKE_CXX_COMPILER=clang++ \\\n",
        "  -DCMAKE_CXX_COMPILER=clang++ \\\n  -DCMAKE_C_COMPILER_LAUNCHER=ccache \\\n  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \\\n",
        1,
    ),
    encoding="utf-8",
)
print("[patch] Switched build-shadps4-arm64.sh to ENABLE_BACHATA_RUNTIME=OFF + rpath + ccache (FEX + shadPS4)")
PY

# ---- Step 3: Run Debian Trixie ARM64 cross-compile ---------------------------
inner_cmd='
    bash runtime/scripts/install-debian-runtime-deps.sh
    apt-get install --yes --no-install-recommends -o Acquire::Retries=3 \
        ccache libpulse-dev:arm64 libpulse0:arm64 libasound2-dev:arm64 libasound2t64:arm64 || \
    apt-get install --yes --no-install-recommends -o Acquire::Retries=3 \
        ccache libpulse-dev:arm64 libasound2-dev:arm64
    export CCACHE_DIR="${CCACHE_DIR:-/ccache}"
    export CCACHE_MAXSIZE="2G"
    export CCACHE_COMPILERCHECK="content"
    export CCACHE_BASEDIR="/workspace"
    export CCACHE_NOHASHDIR="1"
    export CCACHE_SLOPPINESS="pch_defines,time_macros,include_file_mtime,include_file_ctime"
    export PKG_CONFIG_PATH=""
    export PKG_CONFIG_LIBDIR="/usr/lib/aarch64-linux-gnu/pkgconfig:/usr/share/pkgconfig"
    git config --global --add safe.directory "*"
    bash runtime/scripts/build-shadps4-arm64.sh
    ccache -s || true
    chmod -R a+rX "$CCACHE_DIR" || true
    grep -E "SDL_AUDIO_DRIVER_" runtime/build/shadps4-arm64/externals/sdl3/include-config-release/build_config/SDL_build_config.h || true
'

is_debian_trixie=0
if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    source /etc/os-release
    if [[ "${ID:-}" == "debian" && "${VERSION_CODENAME:-}" == "trixie" ]]; then
        is_debian_trixie=1
    fi
fi

if [[ "$is_debian_trixie" == "1" ]]; then
    echo ">> Running natively inside Debian Trixie..."
    CCACHE_DIR="$ccache_dir" bash -euo pipefail -c "$inner_cmd"
elif command -v docker >/dev/null 2>&1; then
    echo ">> Launching reproducible $builder_image Docker container for ARM64 cross-build..."
    docker run --rm \
        -e BACHATA_INSIDE_DEBIAN_CONTAINER=1 \
        -e DEBIAN_FRONTEND=noninteractive \
        -e CCACHE_DIR=/ccache \
        -v "$src_dir:/workspace" \
        -v "$ccache_dir:/ccache" \
        -w /workspace \
        "$builder_image" \
        bash -euo pipefail -c "$inner_cmd"
else
    die "Building shadps4-arm64 requires Debian Trixie or Docker (available on GitHub Actions ubuntu-24.04)."
fi

# ---- Step 4: Stage verified AArch64 ELF binary + libSDL3.so.0 ----------------
built_bin="$src_dir/runtime/build/shadps4-arm64-stage/bin/shadps4-arm64"
needed_txt="$src_dir/runtime/build/shadps4-arm64-stage/needed.txt"
sdl_build_dir="$src_dir/runtime/build/shadps4-arm64/externals/sdl3"
[[ -f "$built_bin" ]] || die "Expected built binary not found: $built_bin"

if command -v readelf >/dev/null 2>&1; then
    hdr=$(readelf -h "$built_bin")
    grep -Eq 'Class:[[:space:]]+ELF64' <<<"$hdr" || die "Built binary is not ELF64"
    grep -Eq 'Machine:[[:space:]]+AArch64' <<<"$hdr" || die "Built binary is not AArch64"
    readelf -d "$built_bin" | grep -Fq 'libSDL3.so.0' || die "Built binary did not dynamically link libSDL3.so.0"
fi

rm -rf "$stage_out"
mkdir -p "$stage_out/bin" "$stage_out/lib"
install -m 755 "$built_bin" "$stage_out/bin/kr_core"

# Copy built ARM64 libSDL3.so.0* (preserving symlinks) into stage_out/lib
found_sdl=0
for cand in "$sdl_build_dir"/libSDL3.so*; do
    if [[ -e "$cand" || -L "$cand" ]]; then
        cp -P "$cand" "$stage_out/lib/"
        found_sdl=1
    fi
done
[[ "$found_sdl" == "1" ]] || die "libSDL3.so.0 was not found under $sdl_build_dir"

if [[ -f "$needed_txt" ]]; then
    cp "$needed_txt" "$stage_out/needed.txt"
    echo "=== Dynamic NEEDED libraries of kr_core ==="
    cat "$stage_out/needed.txt"
fi

echo "=== Phase 4 Runtime Ready: $stage_out/bin/kr_core + libSDL3.so.0 ==="
ls -lh "$stage_out/bin/kr_core" "$stage_out/lib/"
