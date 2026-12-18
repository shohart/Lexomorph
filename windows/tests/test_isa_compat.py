from __future__ import annotations

import sys
import types

from superdictate import hardware

# Import only host.py on non-Windows test runners. Importing the package's
# __init__ eagerly pulls settings/hotkeys, whose Win32 modules aren't present
# on Linux; host.py itself is platform-neutral and only needs its own package
# namespace for relative imports.
_llm_package = types.ModuleType("superdictate.llm")
_llm_package.__path__ = [str(__import__("pathlib").Path(__file__).resolve().parents[1] / "superdictate" / "llm")]
sys.modules.setdefault("superdictate.llm", _llm_package)
from superdictate.llm.host import LLMRuntimeSelector, is_illegal_instruction
from superdictate.vad import VAD_VARIANTS


def fake_caps(*features: str, os_avx: bool = True, os_avx512: bool = False):
    return hardware.CpuCapabilities(
        features=frozenset(features), os_avx=os_avx, os_avx512=os_avx512, source="test"
    )


def test_cmake_profiles_match_runtime_selector():
    from pathlib import Path

    assert set(hardware.VARIANT_ARCH_FLAGS) == {v.id for v in hardware.LLM_HOST_VARIANTS}
    cmake = (Path(__file__).resolve().parents[1] / "native" / "engines" / "CMakeLists.txt").read_text()
    for variant, flag in hardware.VARIANT_ARCH_FLAGS.items():
        assert f'"{variant}:{flag or "-"}"' in cmake


def test_ivy_bridge_selects_avx_and_excludes_avx2():
    ivy = fake_caps("sse2", "sse3", "ssse3", "sse4_1", "sse4_2", "popcnt", "avx", "f16c")
    available = {v.id for v in hardware.LLM_HOST_VARIANTS}
    chosen = hardware.select_variant(ivy, hardware.LLM_HOST_VARIANTS,
                                     exists=lambda path: True)
    assert chosen is not None and chosen.id == "avx"
    assert not hardware.LLM_HOST_VARIANTS[0].compatible(ivy)
    assert "avx2" in available


def test_avx2_requires_all_declared_features():
    avx2_missing_bmi = fake_caps(
        "sse2", "sse3", "ssse3", "sse4_1", "sse4_2", "popcnt", "avx", "avx2",
        "fma", "f16c", "lzcnt", "movbe", os_avx=True,
    )
    chosen = hardware.select_variant(avx2_missing_bmi, hardware.LLM_HOST_VARIANTS,
                                     exists=lambda path: True)
    assert chosen is not None and chosen.id == "avx"


def test_os_must_enable_ymm_state_before_avx_profile():
    cpu_reports_avx_but_os_does_not = fake_caps(
        "sse2", "sse3", "ssse3", "sse4_1", "sse4_2", "avx", os_avx=False
    )
    chosen = hardware.select_variant(cpu_reports_avx_but_os_does_not,
                                     hardware.LLM_HOST_VARIANTS,
                                     exists=lambda path: True)
    assert chosen is not None and chosen.id == "baseline"


def test_cpuid_xgetbv_guard_and_os_state_masks_features():
    calls = []
    # Max basic leaf 7, max extended leaf 0x80000001; leaf 1 reports
    # AVX, FMA, F16C, XSAVE and OSXSAVE. Leaf 7 reports AVX2, BMI1/2.
    rows = {
        (0, 0): (7, int.from_bytes(b"Genu", "little"),
                 int.from_bytes(b"ntel", "little"), int.from_bytes(b"ineI", "little")),
        (0x80000000, 0): (0x80000001, 0, 0, 0),
        (1, 0): (0, 0, (1 << 12) | (1 << 26) | (1 << 27) | (1 << 28) | (1 << 29), 0),
        (7, 0): (0, (1 << 3) | (1 << 5) | (1 << 8), 0, 0),
        (7, 1): (0, 0, 0, 0),
        (0x80000001, 0): (0, 0, 1 << 5, 0),
    }

    def cpuid(leaf, subleaf):
        return rows.get((leaf, subleaf), (0, 0, 0, 0))

    caps = hardware.decode_cpu_capabilities(cpuid, lambda index: calls.append(index) or 0x2)
    assert calls == [0]
    assert "avx2" in caps.features and "bmi2" in caps.features
    assert not caps.os_avx
    assert {"avx", "avx2", "fma", "f16c"}.isdisjoint(caps.usable)
    assert {"bmi1", "bmi2"} <= caps.usable  # independent of OS YMM state

    calls.clear()
    rows[(1, 0)] = (0, 0, (1 << 12) | (1 << 26) | (1 << 28), 0)  # no OSXSAVE
    caps = hardware.decode_cpu_capabilities(cpuid, lambda index: calls.append(index) or 0x6)
    assert calls == []  # XGETBV would fault; it must not be executed.
    assert not caps.os_avx and "avx" not in caps.usable


def test_runtime_blacklists_failed_variant_for_session():
    avx2 = fake_caps(*hardware.AVX2_FEATURES)
    selector = LLMRuntimeSelector(capabilities=lambda: avx2, exists=lambda path: True)
    assert selector.current().id == "avx2"
    assert selector.mark_failed("avx2", "test fault").id == "avx"
    assert selector.current().id == "avx"
    assert selector.mark_failed("avx", "test fault").id == "baseline"
    assert selector.failed == {"avx2": "test fault", "avx": "test fault"}


def test_no_compatible_runtime_returns_none():
    no_avx = fake_caps("sse2", os_avx=False)
    chosen = hardware.select_variant(no_avx, hardware.LLM_HOST_VARIANTS,
                                     exists=lambda path: False)
    assert chosen is None
    selector = LLMRuntimeSelector(capabilities=lambda: no_avx, exists=lambda path: False)
    assert selector.current() is None


def test_vad_selects_safe_baseline_before_dll_load():
    ivy = fake_caps("sse2", "avx", os_avx=True)
    chosen = hardware.select_variant(ivy, VAD_VARIANTS, exists=lambda path: True)
    assert chosen is not None and chosen.id == "baseline"
    unsafe = fake_caps("sse2", os_avx=False)
    chosen = hardware.select_variant(unsafe, VAD_VARIANTS, exists=lambda path: True)
    assert chosen is not None and chosen.id == "baseline"


def test_ntstatus_illegal_instruction_unsigned_and_signed():
    assert is_illegal_instruction(0xC000001D)
    assert is_illegal_instruction(-1073741795)  # signed 32-bit STATUS_ILLEGAL_INSTRUCTION
    assert not is_illegal_instruction(1)
    assert not is_illegal_instruction(None)
