"""Startup hardware & capability probing for Windows.

Mirrors the macOS ``HardwareCapabilities`` module: inspects CPU, RAM,
Vulkan GPU devices (via ``lexomorph-llm-host.exe --list-devices``), Vulkan
SPIR-V shaders, the local LLM host binary, and Intel NPU availability once
per process (warmed asynchronously at startup).

It also owns the CPU instruction-set side of the native runtimes
(:func:`cpu_capabilities`, :data:`LLM_HOST_VARIANTS`,
:func:`select_variant`). The bundled llama.cpp host and the Silero VAD are
compiled for a fixed instruction set, and running an AVX2 build on an
AVX-only CPU (Ivy Bridge) dies with ``0xC000001D``. So the instructions the
CPU *and the operating system* make usable are read with CPUID and XGETBV
before any ISA-specific binary is started or loaded, and the best bundled
build those instructions allow is chosen from what is on disk. The probe
itself is a few bytes of machine code (CPUID, XGETBV, nothing else) run
through ctypes, so it is as safe on the oldest x64 CPU as Python itself.

The UI uses :class:`HardwareProfile` to disable hardware-incompatible
controls (such as Vulkan GPU acceleration on machines without a compatible
GPU/driver, or oversized 8B/9B models on low-RAM PCs) and show clear
explanations instead of letting the user enable broken options.
"""

from __future__ import annotations

import ctypes
import os
import platform
import subprocess
import sys
import threading
from dataclasses import dataclass
from typing import Callable, Optional, Sequence

from . import paths
from .logging_setup import get as get_logger

log = get_logger("hardware")

PROBE_TIMEOUT_SECONDS = 5.0

#: Minimum total RAM (GB) required for each bundled local LLM model.
_MODEL_MIN_RAM_GB: dict[str, int] = {
    "voicescribe": 6,
    "loqira": 6,
    "vanilla08b": 6,
    "lfm25": 8,
    "ministral3b": 8,
    "phi4mini": 8,
    "ruadapt4b": 8,
    "qvikhr4b": 8,
    "qwen35_4b": 8,
    "yandexgpt": 12,
    "gemma4e4b": 12,
    "qwen35_9b": 12,
}


@dataclass(frozen=True)
class CapabilityStatus:
    available: bool
    message: str


@dataclass(frozen=True)
class ModelCompatibility:
    #: "recommended" | "cpu_only" | "unsupported"
    status: str
    reason: str = ""

    @property
    def is_supported(self) -> bool:
        return self.status != "unsupported"


def parse_llm_gpu_device_list(output: str) -> list[str]:
    """Parse ``--list-devices`` output: ``DEVICE <name>\\t<description>``."""
    devices: list[str] = []
    for line in output.splitlines():
        if not line.startswith("DEVICE "):
            continue
        rest = line[len("DEVICE "):]
        parts = rest.split("\t", 1)
        name = parts[0].strip() if parts else ""
        desc = parts[1].strip() if len(parts) > 1 else ""
        label = desc or name
        if label:
            devices.append(label)
    return devices


def _t(ru: str, en: str, lang: str) -> str:
    return ru if lang == "ru" else en


# -- CPU instruction sets -----------------------------------------------
#
# Selection is by instruction set only, never by CPU name, vendor or age:
# what matters is whether every instruction a build was compiled to use
# executes on this CPU under this operating system.

#: CPUID bits, as (leaf, subleaf, register, bit) -> feature name.
_CPUID_BITS: tuple[tuple[int, int, str, int, str], ...] = (
    (1, 0, "edx", 25, "sse"),
    (1, 0, "edx", 26, "sse2"),
    (1, 0, "ecx", 0, "sse3"),
    (1, 0, "ecx", 9, "ssse3"),
    (1, 0, "ecx", 12, "fma"),
    (1, 0, "ecx", 19, "sse4_1"),
    (1, 0, "ecx", 20, "sse4_2"),
    (1, 0, "ecx", 22, "movbe"),
    (1, 0, "ecx", 23, "popcnt"),
    (1, 0, "ecx", 26, "xsave"),
    (1, 0, "ecx", 27, "osxsave"),
    (1, 0, "ecx", 28, "avx"),
    (1, 0, "ecx", 29, "f16c"),
    (7, 0, "ebx", 3, "bmi1"),
    (7, 0, "ebx", 5, "avx2"),
    (7, 0, "ebx", 8, "bmi2"),
    (7, 0, "ebx", 16, "avx512f"),
    (7, 0, "ebx", 17, "avx512dq"),
    (7, 0, "ebx", 28, "avx512cd"),
    (7, 0, "ebx", 30, "avx512bw"),
    (7, 0, "ebx", 31, "avx512vl"),
    (7, 0, "ecx", 1, "avx512_vbmi"),
    (7, 0, "ecx", 11, "avx512_vnni"),
    (7, 1, "eax", 4, "avx_vnni"),
    (7, 1, "eax", 5, "avx512_bf16"),
    (0x80000001, 0, "ecx", 5, "lzcnt"),
)

#: Features whose instructions use YMM registers (VEX-256 or VEX-encoded
#: FMA/F16C): usable only when the OS saves XMM and YMM state (XCR0 1|2).
_YMM_FEATURES = frozenset({"avx", "avx2", "fma", "f16c", "avx_vnni"})
#: AVX-512 additionally needs opmask, ZMM_Hi256 and Hi16_ZMM (XCR0 5|6|7).
_ZMM_FEATURES = frozenset({"avx512f", "avx512dq", "avx512cd", "avx512bw",
                           "avx512vl", "avx512_vbmi", "avx512_vnni", "avx512_bf16"})
_XCR0_YMM = 0x6
_XCR0_ZMM = 0xE0

#: Register-indexed CPUID reader: ``(leaf, subleaf) -> (eax, ebx, ecx, edx)``.
CpuidReader = Callable[[int, int], tuple[int, int, int, int]]


@dataclass(frozen=True)
class CpuCapabilities:
    """What this CPU reports and what the operating system lets run.

    ``features`` is CPUID as reported; :attr:`usable` drops every feature
    whose register state the OS does not save (the CPU may say AVX while
    the OS has YMM state switched off, and then any VEX-256 instruction
    faults). Selection always goes by :attr:`usable`.
    """

    features: frozenset = frozenset()
    os_avx: bool = False
    os_avx512: bool = False
    xcr0: int = 0
    vendor: str = ""
    family: int = 0
    model: int = 0
    #: "cpuid" (the real probe), "windows" (IsProcessorFeaturePresent
    #: only: no FMA/BMI/F16C information, so nothing beyond AVX is chosen),
    #: or "unknown" (only the x86-64 baseline is assumed).
    source: str = "unknown"

    @property
    def usable(self) -> frozenset:
        usable = set(self.features)
        if not self.os_avx:
            usable -= _YMM_FEATURES | _ZMM_FEATURES
        elif not self.os_avx512:
            usable -= _ZMM_FEATURES
        return frozenset(usable)

    def has(self, *names: str) -> bool:
        usable = self.usable
        return all(name in usable for name in names)

    @property
    def log_line(self) -> str:
        reported = self.features

        def flag(name: str) -> str:
            return "true" if name in reported else "false"

        line = (f"hardware: avx={flag('avx')} avx2={flag('avx2')} fma={flag('fma')} "
                f"f16c={flag('f16c')} bmi1={flag('bmi1')} bmi2={flag('bmi2')} "
                f"os_avx={'true' if self.os_avx else 'false'}")
        extra = [name for name in ("avx_vnni", "avx512f") if name in reported]
        if extra:
            line += " " + " ".join(f"{name}=true" for name in extra) \
                + f" os_avx512={'true' if self.os_avx512 else 'false'}"
        family = f" family={self.family} model={self.model}" if self.family else ""
        return f"{line} source={self.source}{family}"


#: An x86-64 CPU always has SSE and SSE2; nothing else is assumed.
BASELINE_CAPABILITIES = CpuCapabilities(features=frozenset({"sse", "sse2"}), source="unknown")


def decode_cpu_capabilities(cpuid: CpuidReader,
                            xgetbv: Optional[Callable[[int], int]] = None) -> CpuCapabilities:
    """Decode CPUID (and XCR0, when the OS has XSAVE on) into capabilities.

    Pure apart from the two readers, which the tests inject. ``xgetbv`` is
    called only when CPUID reports OSXSAVE: on a CPU or OS without it, the
    instruction itself would fault.
    """
    regs: dict[tuple[int, int], dict[str, int]] = {}

    def read(leaf: int, subleaf: int) -> dict[str, int]:
        key = (leaf, subleaf)
        if key not in regs:
            eax, ebx, ecx, edx = cpuid(leaf, subleaf)
            regs[key] = {"eax": eax & 0xFFFFFFFF, "ebx": ebx & 0xFFFFFFFF,
                         "ecx": ecx & 0xFFFFFFFF, "edx": edx & 0xFFFFFFFF}
        return regs[key]

    leaf0 = read(0, 0)
    max_leaf = leaf0["eax"]
    vendor = b"".join(leaf0[r].to_bytes(4, "little") for r in ("ebx", "edx", "ecx"))
    max_ext = read(0x80000000, 0)["eax"]
    max_sub7 = read(7, 0)["eax"] if max_leaf >= 7 else 0

    def available(leaf: int, subleaf: int) -> bool:
        if leaf >= 0x80000000:
            return max_ext >= leaf
        if leaf > max_leaf:
            return False
        return leaf != 7 or subleaf <= max_sub7

    features = set()
    for leaf, subleaf, register, bit, name in _CPUID_BITS:
        if available(leaf, subleaf) and read(leaf, subleaf)[register] >> bit & 1:
            features.add(name)

    family = model = 0
    if max_leaf >= 1:
        signature = read(1, 0)["eax"]
        base_family = signature >> 8 & 0xF
        base_model = signature >> 4 & 0xF
        family = base_family + (signature >> 20 & 0xFF if base_family == 0xF else 0)
        model = base_model | ((signature >> 16 & 0xF) << 4 if base_family in (0x6, 0xF) else 0)

    xcr0 = 0
    if "osxsave" in features and xgetbv is not None:
        xcr0 = int(xgetbv(0)) & 0xFFFFFFFFFFFFFFFF
    os_avx = (xcr0 & _XCR0_YMM) == _XCR0_YMM
    os_avx512 = os_avx and (xcr0 & _XCR0_ZMM) == _XCR0_ZMM
    return CpuCapabilities(
        features=frozenset(features), os_avx=os_avx, os_avx512=os_avx512, xcr0=xcr0,
        vendor=vendor.decode("ascii", "replace").strip("\x00 "),
        family=family, model=model, source="cpuid")


# Machine code for the probe: one pointer argument, so the Windows x64 and
# System V versions differ only in the first instruction, which moves that
# pointer (RCX or RDI) into R8. Only CPUID and XGETBV and plain moves --
# nothing an x86-64 CPU could lack. RBX is callee-saved in both ABIs and
# CPUID overwrites it, hence the push/pop.
#
#   cpuid(uint32 io[4]):  in io[0]=leaf, io[2]=subleaf; out eax,ebx,ecx,edx
#   xgetbv(uint32 io[2]): in io[0]=XCR index; out io[0]=eax, io[1]=edx
_PROLOGUE_WIN64 = bytes.fromhex("4989c8")      # mov r8, rcx
_PROLOGUE_SYSV = bytes.fromhex("4989f8")       # mov r8, rdi
_CPUID_BODY = bytes.fromhex(
    "53"            # push rbx
    "418b00"        # mov eax, [r8]
    "418b4808"      # mov ecx, [r8+8]
    "0fa2"          # cpuid
    "418900"        # mov [r8], eax
    "41895804"      # mov [r8+4], ebx
    "41894808"      # mov [r8+8], ecx
    "4189500c"      # mov [r8+12], edx
    "5b"            # pop rbx
    "c3")           # ret
_XGETBV_BODY = bytes.fromhex(
    "418b08"        # mov ecx, [r8]
    "0f01d0"        # xgetbv
    "418900"        # mov [r8], eax
    "41895004"      # mov [r8+4], edx
    "c3")           # ret


def _is_x86_64() -> bool:
    return (platform.machine() or "").lower() in ("amd64", "x86_64", "x64")


class _NativeCode:
    """A page of executable memory holding the two probe functions."""

    def __init__(self, code: bytes) -> None:
        self._size = max(4096, len(code))
        self._mapping = None
        self.address = 0
        if sys.platform == "win32":
            kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel32.VirtualAlloc.restype = ctypes.c_void_p
            kernel32.VirtualAlloc.argtypes = [ctypes.c_void_p, ctypes.c_size_t,
                                              ctypes.c_ulong, ctypes.c_ulong]
            kernel32.VirtualProtect.argtypes = [ctypes.c_void_p, ctypes.c_size_t,
                                                ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong)]
            kernel32.VirtualFree.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_ulong]
            kernel32.GetCurrentProcess.restype = ctypes.c_void_p
            kernel32.FlushInstructionCache.argtypes = [ctypes.c_void_p, ctypes.c_void_p,
                                                       ctypes.c_size_t]
            mem_commit_reserve, page_rw, page_rx = 0x3000, 0x04, 0x20
            address = kernel32.VirtualAlloc(None, self._size, mem_commit_reserve, page_rw)
            if not address:
                raise OSError("VirtualAlloc failed")
            ctypes.memmove(address, code, len(code))
            old = ctypes.c_ulong(0)
            if not kernel32.VirtualProtect(address, self._size, page_rx, ctypes.byref(old)):
                kernel32.VirtualFree(address, 0, 0x8000)
                raise OSError("VirtualProtect failed")
            kernel32.FlushInstructionCache(kernel32.GetCurrentProcess(), address, self._size)
            self._kernel32 = kernel32
            self.address = address
        else:
            import mmap

            mapping = mmap.mmap(-1, self._size, prot=mmap.PROT_READ | mmap.PROT_WRITE
                                | mmap.PROT_EXEC)
            mapping.write(code)
            self._mapping = mapping
            self._buffer = (ctypes.c_char * self._size).from_buffer(mapping)
            self.address = ctypes.addressof(self._buffer)

    def close(self) -> None:
        if sys.platform == "win32":
            if self.address:
                self._kernel32.VirtualFree(ctypes.c_void_p(self.address), 0, 0x8000)
        else:
            self._buffer = None
            if self._mapping is not None:
                try:
                    self._mapping.close()
                except BufferError:
                    pass  # still exported somewhere; the page dies with the process
        self.address = 0


def _native_probe() -> CpuCapabilities:
    """CPUID/XGETBV on this machine. Raises when it cannot run here."""
    if not _is_x86_64():
        raise OSError(f"not an x86-64 process ({platform.machine()})")
    prologue = _PROLOGUE_WIN64 if sys.platform == "win32" else _PROLOGUE_SYSV
    cpuid_code = prologue + _CPUID_BODY
    xgetbv_offset = (len(cpuid_code) + 15) // 16 * 16
    code = cpuid_code.ljust(xgetbv_offset, b"\xcc") + prologue + _XGETBV_BODY
    native = _NativeCode(code)
    try:
        prototype = ctypes.CFUNCTYPE(None, ctypes.POINTER(ctypes.c_uint32))
        cpuid_fn = prototype(native.address)
        xgetbv_fn = prototype(native.address + xgetbv_offset)

        def cpuid(leaf: int, subleaf: int) -> tuple[int, int, int, int]:
            io = (ctypes.c_uint32 * 4)(leaf, 0, subleaf, 0)
            cpuid_fn(io)
            return io[0], io[1], io[2], io[3]

        def xgetbv(index: int) -> int:
            io = (ctypes.c_uint32 * 2)(index, 0)
            xgetbv_fn(io)
            return io[0] | (io[1] << 32)

        return decode_cpu_capabilities(cpuid, xgetbv)
    finally:
        native.close()


#: IsProcessorFeaturePresent ids (winnt.h) for the fallback probe.
_PF_FEATURES = ((10, "sse2"), (13, "sse3"), (36, "ssse3"), (37, "sse4_1"),
                (38, "sse4_2"), (39, "avx"), (40, "avx2"), (41, "avx512f"))


def _windows_feature_probe(present: Optional[Callable[[int], bool]] = None) -> CpuCapabilities:
    """The fallback when CPUID cannot run: what Windows itself reports.

    Windows reports AVX/AVX2/AVX-512F only when it saves their register
    state, so the OS check comes with it. It says nothing about FMA, F16C or
    BMI, so no build needing those is ever chosen from this answer.
    """
    if present is None:
        kernel32 = ctypes.WinDLL("kernel32")
        present = lambda feature: bool(kernel32.IsProcessorFeaturePresent(feature))  # noqa: E731
    features = {"sse"} | {name for feature, name in _PF_FEATURES if present(feature)}
    features.add("sse2")  # x86-64
    os_avx = "avx" in features
    return CpuCapabilities(features=frozenset(features), os_avx=os_avx,
                           os_avx512=os_avx and "avx512f" in features, source="windows")


def probe_cpu_capabilities(native: Optional[Callable[[], CpuCapabilities]] = None,
                           fallback: Optional[Callable[[], CpuCapabilities]] = None) -> CpuCapabilities:
    """The real CPUID probe; failing that, Windows' own report; failing that,
    the x86-64 baseline. Never raises."""
    try:
        return (native or _native_probe)()
    except Exception as exc:
        log.info("hardware: CPUID probe unavailable (%s)", exc)
    if fallback is not None or sys.platform == "win32":
        try:
            return (fallback or _windows_feature_probe)()
        except Exception as exc:
            log.info("hardware: IsProcessorFeaturePresent probe failed (%s)", exc)
    return BASELINE_CAPABILITIES


_cpu_lock = threading.Lock()
_cpu_cached: Optional[CpuCapabilities] = None


def cpu_capabilities() -> CpuCapabilities:
    """This machine's capabilities, probed once per process (microseconds)."""
    global _cpu_cached
    with _cpu_lock:
        if _cpu_cached is None:
            _cpu_cached = probe_cpu_capabilities()
            log.info("%s", _cpu_cached.log_line)
        return _cpu_cached


# -- bundled native runtime variants -------------------------------------

#: What the AVX2 builds need. MSVC's /arch:AVX2 lets the compiler use
#: FMA3 and F16C (ggml-cpu-impl.h then defines __FMA__/__F16C__ and takes
#: those paths) and, per Microsoft's /arch documentation, it may also emit
#: BMI1/BMI2/LZCNT/MOVBE in ordinary code. The build does not define
#: __BMI2__, so ggml's own _pdep_u64 paths stay off; the bits are required
#: anyway because the compiler's code generation may use them. Every real
#: AVX2 CPU (Haswell, Excavator, Zen and later) has all of them; a
#: hypervisor that masks one gets the AVX build instead.
AVX2_FEATURES = frozenset({"sse2", "sse3", "ssse3", "sse4_1", "sse4_2", "popcnt", "avx", "avx2",
                            "fma", "f16c", "bmi1", "bmi2", "lzcnt", "movbe"})
#: What /arch:AVX builds need: VEX-encoded SSE..SSE4.2 and 256-bit AVX
#: float, no FMA/F16C (MSVC never defines __FMA__/__F16C__ there and
#: ggml-cpu-impl.h only implies them for AVX2/AVX-512). POPCNT is required
#: because the compiler may use it at this level; every AVX CPU has it.
#: Sandy/Ivy Bridge.
AVX_FEATURES = frozenset({"sse2", "sse3", "ssse3", "sse4_1", "sse4_2", "popcnt", "avx"})
#: x64 MSVC without /arch: SSE2 only (ggml takes its scalar/SSE paths).
BASELINE_FEATURES = frozenset({"sse2"})


@dataclass(frozen=True)
class RuntimeVariant:
    """One bundled build of a native runtime.

    ``requires`` is the set of usable features the build's compiler flags
    allow it to use (``windows/native/engines/CMakeLists.txt`` builds each
    id with one /arch flag; ``tests/test_isa_compat.py`` checks that the ids
    and flags there match :data:`VARIANT_ARCH_FLAGS`). Higher ``priority``
    is faster.
    """

    id: str
    priority: int
    requires: frozenset
    #: Path below the app's resource root.
    parts: tuple

    def path(self) -> str:
        return str(paths.resource_path(*self.parts))

    def compatible(self, caps: CpuCapabilities) -> bool:
        return self.requires <= caps.usable


def _llm_variant(variant_id: str, priority: int, requires) -> RuntimeVariant:
    return RuntimeVariant(variant_id, priority, frozenset(requires),
                          ("engines", "llm-host", variant_id, "lexomorph-llm-host.exe"))


#: The MSVC flag each variant id is compiled with (CMakeLists.txt).
VARIANT_ARCH_FLAGS = {"avx2": "/arch:AVX2", "avx": "/arch:AVX", "baseline": ""}

#: The llama.cpp host builds tools/build-engines.ps1 stages, best first.
#: Each is one static executable (static CRT, ggml/llama linked in) in its
#: own directory; its only non-system import is the Vulkan loader, and that
#: one delay-loaded from System32. Nothing can be picked up from another
#: variant or from PATH. All run the same GGUF over the same HTTP interface.
#: No AVX-512 or AVX-VNNI build is shipped: AVX-512 CPUs run the AVX2 one.
LLM_HOST_VARIANTS: tuple[RuntimeVariant, ...] = (
    _llm_variant("avx2", 30, AVX2_FEATURES),
    # Sandy/Ivy Bridge class: AVX without AVX2, FMA, F16C or BMI.
    _llm_variant("avx", 20, AVX_FEATURES),
    _llm_variant("baseline", 10, BASELINE_FEATURES),
)


def select_variant(caps: CpuCapabilities, variants: Sequence[RuntimeVariant], *,
                   exists: Callable[[str], bool] = os.path.isfile,
                   excluded: frozenset = frozenset()) -> Optional[RuntimeVariant]:
    """The highest-priority variant that is on disk, not excluded, and whose
    every required feature is usable here. ``None`` when there is none --
    an incompatible build is never started "to see what happens"."""
    compatible = [variant for variant in variants
                  if variant.id not in excluded and variant.compatible(caps)
                  and exists(variant.path())]
    if not compatible:
        return None
    return max(compatible, key=lambda variant: variant.priority)


def llm_host_variants_installed(exists: Callable[[str], bool] = os.path.isfile
                                ) -> tuple[RuntimeVariant, ...]:
    """The host variants this build carries, compatible or not."""
    return tuple(variant for variant in LLM_HOST_VARIANTS if exists(variant.path()))


@dataclass(frozen=True)
class HardwareProfile:
    cpu_model: str
    cpu_cores: int
    architecture: str
    ram_gb: int
    vulkan_devices: tuple[str, ...]
    llm_host_available: bool
    vulkan_shaders_available: bool
    npu_name: str = ""
    #: The host build chosen for this CPU ("" when none can run).
    llm_cpu_variant: str = ""
    #: Whether the build carries any host build at all, compatible or not:
    #: tells "missing from this build" from "this CPU cannot run it".
    llm_host_installed: bool = False
    cpu_capabilities: Optional[CpuCapabilities] = None

    @staticmethod
    def minimum_ram_gb(model_id: str) -> int:
        return _MODEL_MIN_RAM_GB.get(str(model_id), 8)

    @staticmethod
    def is_large_model(model_id: str) -> bool:
        return HardwareProfile.minimum_ram_gb(model_id) >= 12

    @property
    def vulkan_gpu_available(self) -> bool:
        return self.vulkan_gpu_status("en").available

    @property
    def local_llm_available(self) -> bool:
        return self.local_llm_status("en").available

    def vulkan_gpu_status(self, lang: str = "ru") -> CapabilityStatus:
        if not self.llm_host_available:
            return CapabilityStatus(
                False,
                _t(
                    "Модуль локальных LLM отсутствует в этой сборке. Ускорение на GPU недоступно.",
                    "The local LLM helper is missing in this build. GPU acceleration is unavailable.",
                    lang,
                ),
            )
        if not self.vulkan_shaders_available:
            return CapabilityStatus(
                False,
                _t(
                    "Шейдеры Vulkan не найдены в папке программы — локальные LLM работают на CPU.",
                    "Vulkan shaders were not found in the app directory — local LLMs run on CPU.",
                    lang,
                ),
            )
        if not self.vulkan_devices:
            return CapabilityStatus(
                False,
                _t(
                    "На этом компьютере не обнаружена совместимая видеокарта с поддержкой Vulkan (или отсутствует драйвер Vulkan). Ускорение локальных моделей на GPU недоступно — обработка идёт на CPU или через свой сервер.",
                    "No compatible Vulkan GPU was detected on this PC (or Vulkan driver is missing). Local LLM GPU acceleration is unavailable — processing runs on CPU or via a custom server.",
                    lang,
                ),
            )
        return CapabilityStatus(True, ", ".join(self.vulkan_devices))

    def local_llm_status(self, lang: str = "ru") -> CapabilityStatus:
        if not self.llm_host_available and self.llm_host_installed:
            return CapabilityStatus(
                False,
                _t(
                    "Процессор этого компьютера не поддерживает набор инструкций, нужный встроенному LLM-движку. Используйте «Свой сервер» (OpenAI-совместимый API); диктовка работает как обычно.",
                    "This PC's processor lacks the instruction set the bundled LLM engine needs. Use 'Custom server' (OpenAI-compatible API); dictation works as usual.",
                    lang,
                ),
            )
        if not self.llm_host_available:
            return CapabilityStatus(
                False,
                _t(
                    "Локальный LLM-движок отсутствует в этой сборке. Используйте «Свой сервер» (OpenAI-совместимый API).",
                    "The bundled local LLM engine is missing from this build. Use 'Custom server' (OpenAI-compatible API).",
                    lang,
                ),
            )
        if self.ram_gb < 6:
            return CapabilityStatus(
                False,
                _t(
                    f"Недостаточно оперативной памяти ({self.ram_gb} ГБ, требуется от 6 ГБ) для локальных LLM-моделей. Используйте «Свой сервер».",
                    f"Insufficient RAM ({self.ram_gb} GB, minimum 6 GB required) for local LLM models. Use 'Custom server' instead.",
                    lang,
                ),
            )
        return CapabilityStatus(True, _t(f"{self.ram_gb} ГБ ОЗУ", f"{self.ram_gb} GB RAM", lang))

    def model_compatibility(self, model_id: str, lang: str = "ru",
                            display_name: Optional[str] = None) -> ModelCompatibility:
        local = self.local_llm_status(lang)
        if not local.available:
            return ModelCompatibility("unsupported", local.message)
        required = self.minimum_ram_gb(model_id)
        label = display_name or model_id
        if self.ram_gb < required:
            return ModelCompatibility(
                "unsupported",
                _t(
                    f"Для модели {label} требуется от {required} ГБ ОЗУ (на этом ПК: {self.ram_gb} ГБ). Выберите более лёгкую модель или «Свой сервер».",
                    f"{label} requires at least {required} GB RAM (this PC has {self.ram_gb} GB). Choose a lighter model or 'Custom server'.",
                    lang,
                ),
            )
        if self.is_large_model(model_id) and not self.vulkan_gpu_available:
            return ModelCompatibility(
                "cpu_only",
                _t(
                    f"Совместимый Vulkan GPU не обнаружен — крупная модель {label} будет работать на CPU медленнее. Для быстрого отклика подойдут лёгкие модели или свой сервер.",
                    f"No compatible Vulkan GPU detected — the large {label} model will run noticeably slower on CPU. Consider lighter models or a custom server.",
                    lang,
                ),
            )
        return ModelCompatibility("recommended")

    def punctuation_status(self, lang: str = "ru") -> CapabilityStatus:
        if self.ram_gb < 6:
            return CapabilityStatus(
                False,
                _t(
                    f"Недостаточно оперативной памяти ({self.ram_gb} ГБ, требуется от 6 ГБ) для локальной модели пунктуации.",
                    f"Insufficient RAM ({self.ram_gb} GB, minimum 6 GB required) for local punctuation restoration.",
                    lang,
                ),
            )
        return CapabilityStatus(True, _t("CPU · готово", "CPU · ready", lang))

    @property
    def log_summary(self) -> str:
        gpu_desc = f"Vulkan=[{', '.join(self.vulkan_devices)}]" if self.vulkan_devices else "Vulkan=none"
        npu_desc = f", NPU={self.npu_name}" if self.npu_name else ""
        variant = f", cpu_variant={self.llm_cpu_variant}" if self.llm_cpu_variant else ""
        return (
            f"Hardware probe: {self.cpu_model} ({self.architecture}, {self.cpu_cores} cores, "
            f"{self.ram_gb} GB RAM), {gpu_desc}{npu_desc}, "
            f"llmHost={self.llm_host_available}{variant}, shaders={self.vulkan_shaders_available}"
        )


def _detect_ram_gb() -> int:
    if sys.platform == "win32":
        try:
            class _MemoryStatusEx(ctypes.Structure):
                _fields_ = [
                    ("dwLength", ctypes.c_ulong),
                    ("dwMemoryLoad", ctypes.c_ulong),
                    ("ullTotalPhys", ctypes.c_ulonglong),
                    ("ullAvailPhys", ctypes.c_ulonglong),
                    ("ullTotalPageFile", ctypes.c_ulonglong),
                    ("ullAvailPageFile", ctypes.c_ulonglong),
                    ("ullTotalVirtual", ctypes.c_ulonglong),
                    ("ullAvailVirtual", ctypes.c_ulonglong),
                    ("ullAvailExtendedVirtual", ctypes.c_ulonglong),
                ]

            stat = _MemoryStatusEx()
            stat.dwLength = ctypes.sizeof(_MemoryStatusEx)
            if ctypes.windll.kernel32.GlobalMemoryStatusEx(ctypes.byref(stat)):
                return max(1, round(stat.ullTotalPhys / (1024 ** 3)))
        except Exception:
            pass
    try:
        pages = os.sysconf("SC_PHYS_PAGES")
        page_size = os.sysconf("SC_PAGE_SIZE")
        if pages > 0 and page_size > 0:
            return max(1, round((pages * page_size) / (1024 ** 3)))
    except (AttributeError, OSError, ValueError):
        pass
    return 16


def _probe_vulkan_devices(executable: Optional[str], env: dict[str, str],
                          run: Optional[Callable[..., "subprocess.CompletedProcess"]] = None
                          ) -> list[str]:
    """GPU devices the selected host build enumerates.

    Runs the very build the CPU check chose, never another one. If even
    that one dies of an illegal instruction, it is excluded (see
    ``llm.host.LLMRuntimeSelector``) and the probe asks its successor, so
    the GPU answer and the later host starts agree on the build.
    """
    from .llm import host as llm_host

    tried: set = set()
    while executable and executable not in tried:
        tried.add(executable)
        devices, returncode = _list_devices_once(executable, env, run)
        if not llm_host.is_illegal_instruction(returncode):
            return devices
        llm_host.runtime().mark_failed(llm_host.host_variant_id(executable),
                                       "illegal instruction 0xC000001D in --list-devices")
        executable = llm_host.host_executable()
    return []


def _list_devices_once(executable: str, env: dict[str, str],
                       run: Optional[Callable[..., "subprocess.CompletedProcess"]] = None
                       ) -> tuple[list[str], Optional[int]]:
    if not os.path.isfile(executable):
        return [], None
    kwargs: dict = {
        "stdout": subprocess.PIPE,
        "stderr": subprocess.DEVNULL,
        "text": True,
        "encoding": "utf-8",
        "errors": "replace",
        "env": env,
        "timeout": PROBE_TIMEOUT_SECONDS,
    }
    if sys.platform == "win32":
        kwargs["creationflags"] = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    try:
        proc = (run or subprocess.run)([executable, "--list-devices"], **kwargs)
    except Exception:
        return [], None
    if proc.returncode != 0:
        return [], proc.returncode
    return parse_llm_gpu_device_list(proc.stdout or ""), 0


def probe_now() -> HardwareProfile:
    from .llm.host import _engine_environment, bundled_host_available, host_executable, runtime

    cpu_model = platform.processor() or platform.machine() or "CPU"
    cores = os.cpu_count() or 1
    arch = platform.machine() or "AMD64"
    ram_gb = _detect_ram_gb()

    caps = cpu_capabilities()
    llm_host_ok = bundled_host_available()
    env = _engine_environment()
    shader_dir = env.get("SUPERDICTATE_VULKAN_SHADER_DIR", "")
    shaders_ok = bool(shader_dir) and os.path.isfile(os.path.join(shader_dir, "matmul_f32_f32.spv"))
    vulkan_devices = tuple(_probe_vulkan_devices(host_executable(), env)) if llm_host_ok else ()
    # The device probe may have excluded a build that crashed.
    llm_host_ok = bundled_host_available()
    selected = runtime().current()

    npu_name = ""
    try:
        from . import asr
        info = asr.npu_info()
        if isinstance(info, dict):
            npu_name = str(info.get("name") or "Intel NPU")
    except Exception:
        pass

    return HardwareProfile(
        cpu_model=cpu_model,
        cpu_cores=cores,
        architecture=arch,
        ram_gb=ram_gb,
        vulkan_devices=vulkan_devices,
        llm_host_available=llm_host_ok,
        vulkan_shaders_available=shaders_ok,
        npu_name=npu_name,
        llm_cpu_variant=selected.id if selected is not None else "",
        llm_host_installed=bool(runtime().installed()),
        cpu_capabilities=caps,
    )


_lock = threading.Lock()
_cached: Optional[HardwareProfile] = None
_warming = False


def current() -> HardwareProfile:
    global _cached
    with _lock:
        if _cached is not None:
            return _cached
    probed = probe_now()
    with _lock:
        if _cached is None:
            _cached = probed
        return _cached


def warm_up_async(on_complete: Optional[Callable[[HardwareProfile], None]] = None) -> None:
    global _warming
    with _lock:
        if _cached is not None:
            existing = _cached
            should_run = False
        elif _warming:
            existing = None
            should_run = False
        else:
            existing = None
            _warming = True
            should_run = True
    if existing is not None:
        if on_complete is not None:
            on_complete(existing)
        return
    if not should_run:
        return

    def _work() -> None:
        global _cached, _warming
        try:
            profile = probe_now()
            log.info("%s", profile.log_summary)
        except Exception as exc:
            log.debug("Hardware probe failed: %s", exc)
            profile = HardwareProfile(
                cpu_model="CPU", cpu_cores=os.cpu_count() or 1,
                architecture=platform.machine() or "AMD64",
                ram_gb=_detect_ram_gb(), vulkan_devices=(),
                llm_host_available=False, vulkan_shaders_available=False,
            )
        with _lock:
            _cached = profile
            _warming = False
        if on_complete is not None:
            try:
                on_complete(profile)
            except Exception:
                pass

    threading.Thread(target=_work, name="hardware-probe", daemon=True).start()
