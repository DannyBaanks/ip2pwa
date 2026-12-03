#!/usr/bin/env python3
"""Second, independent transcription of the ISyWebKit Swift sources (Python ints).

ISyWebKit @ 9c3bfa8: Core/ip2pwa_probe.swift (ip2pwa_probe, ip2pwa_fold) and
Browser/AudioSessionPlan.swift (shouldRelaunchOnForeground).

usage: isywebkit_core_ref.py probe a b c | fold a b | relaunch policyTag wasPlaying
       isywebkit_core_ref.py --batch < lines "fn a b c"   (one result per line)
"""
import sys

M = (1 << 64) - 1


def s64(x):
    x &= M
    return x - (1 << 64) if x >> 63 else x


def probe(a, b, c):
    acc = s64(a * 3 + b)
    for i in range(4):
        acc = s64((acc << 2) ^ (acc >> 3))  # Int64: << drops bits, >> is arithmetic
        acc = s64(acc + c * (i + 1))
    if acc < 0:
        acc = s64(0 - acc)
    u = acc & M
    u = ((u >> 7) | (u << 57)) & M
    u = u ^ 0xDEADBEEF if u > 0x123456789 else (u + 0x1000) & M
    return s64(u % 1000003)


def fold(a, b):
    h = 0xCBF29CE484222325
    x = (a + b) & M
    for _ in range(8):
        h = ((h ^ (x & 0xFF)) * 0x100000001B3) & M
        x >>= 8
    return s64(h & 0x7FFFFFFFFFFFFFFF)


def relaunch(policy, playing):
    if policy not in (0, 1) or playing not in (0, 1):
        raise ValueError("outside domain")
    # guard policy == .relaunchIfPlaying else { return false }; return wasPlaying
    return playing if policy == 0 else 0


FN = {"probe": probe, "fold": fold, "relaunch": relaunch}

if __name__ == "__main__":
    if sys.argv[1:2] == ["--batch"]:
        for line in sys.stdin:
            parts = line.split()
            if parts:
                print(FN[parts[0]](*map(int, parts[1:])))
    else:
        print(FN[sys.argv[1]](*map(int, sys.argv[2:])))
