"""Fail when compiled code uses instructions its ISA profile does not allow.

Reads a disassembly listing -- ``dumpbin /disasm`` (MSVC) or
``objdump -d -M intel`` (GNU) -- and reports every instruction outside the
profile the code was compiled for:

    baseline   x86-64 / SSE2 only (no SSE3+, no VEX/EVEX, no POPCNT/LZCNT/BMI)
    avx        /arch:AVX: SSE..SSE4.2, POPCNT, AVX1 (no FMA/F16C/AVX2/BMI)
    avx2       /arch:AVX2: also FMA, F16C, BMI1/2, LZCNT, MOVBE (no AVX-512,
               no AVX-VNNI)

The same profiles as ``superdictate/hardware.py`` (BASELINE_FEATURES,
AVX_FEATURES, AVX2_FEATURES). Run it on the variant's object files, not on
the linked executable: the static CRT (memcpy, strlen) and the MSVC STL's
vectorized algorithms carry their own CPUID-dispatched AVX2/AVX-512 code,
which is safe and would only be noise here.

``tzcnt`` is not flagged: it decodes as ``rep bsf`` on CPUs without BMI1,
and compilers emit it on purpose for that reason.

    python tools/check_isa.py <profile> <listing.txt> [...]
    objdump -d -M intel x.o | python tools/check_isa.py avx -
"""

from __future__ import annotations

import re
import sys
from typing import Iterable, Iterator

PROFILES = ("baseline", "avx", "avx2")

# `  0000000000000010: 48 8B 05 00 00 00 00  mov  rax,qword ptr [...]` (dumpbin)
# `  10:\t48 8b 05 00 00 00 00 \tmov    rax,QWORD PTR [...]` (objdump)
_LINE = re.compile(r"^\s*[0-9A-Fa-f]+:\s+(?:[0-9A-Fa-f]{2}\s)+\s*(?P<insn>[a-z][^\n]*)$")
_PREFIXES = {"lock", "rep", "repe", "repz", "repne", "repnz", "notrack", "bnd", "data16",
             "addr32", "cs", "ds", "es", "ss", "fs", "gs"}

_SSE3 = {"addsubps", "addsubpd", "haddps", "haddpd", "hsubps", "hsubpd", "movddup",
         "movshdup", "movsldup", "lddqu", "fisttp", "monitor", "mwait"}
_SSSE3 = {"pshufb", "palignr", "pmaddubsw", "pmulhrsw", "phaddw", "phaddd", "phaddsw",
          "phsubw", "phsubd", "phsubsw", "pabsb", "pabsw", "pabsd", "psignb", "psignw",
          "psignd"}
_SSE41 = {"pmulld", "pmuldq", "ptest", "pblendvb", "pblendw", "blendps", "blendpd",
          "blendvps", "blendvpd", "pminsb", "pminsd", "pminuw", "pminud", "pmaxsb",
          "pmaxsd", "pmaxuw", "pmaxud", "pinsrb", "pinsrd", "pinsrq", "pextrb", "pextrd",
          "pextrq", "roundps", "roundpd", "roundss", "roundsd", "dpps", "dppd",
          "insertps", "extractps", "packusdw", "pcmpeqq", "phminposuw", "mpsadbw",
          "movntdqa", "pmovsxbw", "pmovsxbd", "pmovsxbq", "pmovsxwd", "pmovsxwq",
          "pmovsxdq", "pmovzxbw", "pmovzxbd", "pmovzxbq", "pmovzxwd", "pmovzxwq",
          "pmovzxdq"}
_SSE42 = {"pcmpgtq", "crc32", "pcmpistri", "pcmpistrm", "pcmpestri", "pcmpestrm"}
_BMI_ETC = {"andn", "bextr", "blsi", "blsmsk", "blsr", "bzhi", "pdep", "pext", "sarx",
            "shlx", "shrx", "rorx", "mulx", "lzcnt", "movbe"}
_F16C = {"vcvtph2ps", "vcvtps2ph"}
_AVX2_ONLY = {"vpbroadcastb", "vpbroadcastw", "vpbroadcastd", "vpbroadcastq",
              "vbroadcasti128", "vperm2i128", "vpermd", "vpermq", "vpermps", "vpermpd",
              "vinserti128", "vextracti128", "vpsllvd", "vpsllvq", "vpsrlvd", "vpsrlvq",
              "vpsravd", "vpblendd", "vpmaskmovd", "vpmaskmovq", "vgatherdps",
              "vgatherdpd", "vgatherqps", "vgatherqpd", "vpgatherdd", "vpgatherdq",
              "vpgatherqd", "vpgatherqq"}
#: 256-bit VEX "vp*" forms that AVX1 does have.
_AVX1_YMM_VP = {"vptest", "vpermilps", "vpermilpd", "vperm2f128"}
_VNNI = {"vpdpbusd", "vpdpbusds", "vpdpwssd", "vpdpwssds"}
#: Legacy instructions whose names happen to start with "v".
_NOT_VEX = {"verr", "verw"}

_ZMM_OR_HIGH = re.compile(r"\b(zmm\d+|[xy]mm(1[6-9]|2\d|3[01])|k[1-7])\b")
_YMM = re.compile(r"\bymm\d+\b")


def _mnemonic(insn: str) -> tuple[str, str]:
    tokens = insn.split(None, 1)
    while tokens and tokens[0] in _PREFIXES and len(tokens) > 1:
        tokens = tokens[1].split(None, 1)
    if not tokens:
        return "", ""
    return tokens[0], tokens[1] if len(tokens) > 1 else ""


def violation(profile: str, mnemonic: str, operands: str) -> str:
    """Why ``mnemonic operands`` is not allowed in ``profile``, or ""."""
    ops = operands.lower()
    if _ZMM_OR_HIGH.search(ops):
        return "AVX-512 register"
    if mnemonic in _VNNI:
        return "AVX-VNNI/AVX512-VNNI"
    if profile == "avx2":
        return ""
    if mnemonic in _BMI_ETC:
        return "BMI/LZCNT/MOVBE"
    if mnemonic in _F16C:
        return "F16C"
    if mnemonic.startswith(("vfmadd", "vfmsub", "vfnmadd", "vfnmsub")):
        return "FMA"
    if mnemonic in _AVX2_ONLY:
        return "AVX2"
    if mnemonic.startswith("vp") and _YMM.search(ops) and mnemonic not in _AVX1_YMM_VP:
        return "AVX2 (256-bit integer)"
    if profile == "avx":
        return ""
    if mnemonic.startswith("v") and mnemonic not in _NOT_VEX:
        return "VEX (AVX)"
    if _YMM.search(ops):
        return "YMM register"
    if mnemonic == "popcnt":
        return "POPCNT"
    for name, group in (("SSE3", _SSE3), ("SSSE3", _SSSE3), ("SSE4.1", _SSE41),
                        ("SSE4.2", _SSE42)):
        if mnemonic in group:
            return name
    return ""


def scan(profile: str, lines: Iterable[str]) -> Iterator[tuple[str, str]]:
    """``(reason, instruction)`` for every disallowed instruction."""
    if profile not in PROFILES:
        raise ValueError(f"unknown profile {profile!r} (one of {', '.join(PROFILES)})")
    for line in lines:
        match = _LINE.match(line.rstrip("\n"))
        if not match:
            continue
        insn = match.group("insn").strip()
        mnemonic, operands = _mnemonic(insn.lower())
        reason = violation(profile, mnemonic, operands)
        if reason:
            yield reason, insn


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[0] not in PROFILES:
        print(f"usage: check_isa.py {{{'|'.join(PROFILES)}}} <listing|-> ...", file=sys.stderr)
        return 2
    profile, sources = argv[0], argv[1:]
    instructions = 0
    bad: dict[str, int] = {}
    samples: list[str] = []
    for source in sources:
        stream = sys.stdin if source == "-" else open(source, encoding="utf-8", errors="replace")
        try:
            lines = list(stream)
        finally:
            if stream is not sys.stdin:
                stream.close()
        instructions += sum(1 for line in lines if _LINE.match(line.rstrip("\n")))
        for reason, insn in scan(profile, lines):
            bad[reason] = bad.get(reason, 0) + 1
            if len(samples) < 20:
                samples.append(f"  {reason}: {insn}")
    if instructions == 0:
        print("check_isa: no instructions found in the listing", file=sys.stderr)
        return 2
    if bad:
        print(f"check_isa: {profile}: {sum(bad.values())} disallowed instruction(s) in "
              f"{instructions}: " + ", ".join(f"{k}={v}" for k, v in sorted(bad.items())))
        print("\n".join(samples))
        return 1
    print(f"check_isa: {profile}: OK ({instructions} instructions)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
