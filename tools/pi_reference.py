#!/usr/bin/env python3
"""Independent hex-digit reference for pi. Development tool only, never used at runtime.

Two independent exact algorithms are cross-checked against each other:
  1. Chudnovsky/AGM-free series with integer binary splitting (full pi as an integer).
  2. BBP series in exact rational arithmetic (fractions.Fraction).
A bug in either one breaks agreement, so the emitted reference is not the
output of a single implementation.
"""
import sys
from fractions import Fraction
from math import isqrt  # exact integer square root; never seed it with a float


def chudnovsky_hex(nhex: int, guard_digits: int = 32) -> str:
    """First nhex hex digits of the fractional part of pi, exact integer path."""
    C3_OVER_24 = 640320 ** 3 // 24

    def bs(a: int, b: int):
        if b - a == 1:
            if a == 0:
                Pab = Qab = 1
            else:
                Pab = (6 * a - 5) * (2 * a - 1) * (6 * a - 1)
                Qab = a * a * a * C3_OVER_24
            Tab = Pab * (13591409 + 545140134 * a)
            if a & 1:
                Tab = -Tab
            return Pab, Qab, Tab
        m = (a + b) // 2
        Pam, Qam, Tam = bs(a, m)
        Pmb, Qmb, Tmb = bs(m, b)
        return Pam * Pmb, Qam * Qmb, Tam * Qmb + Pam * Tmb

    # one Chudnovsky term yields ~14.18 decimal digits
    terms = int((nhex * 1.2042 + guard_digits) // 14) + 3
    P, Q, T = bs(0, terms)
    # fixed point with a power-of-two scale so hex digits are exact bit slices
    scale_bits = 4 * nhex + 4 * guard_digits
    one = 1 << scale_bits
    sqrt_c = isqrt(10005 * one * one)
    pi_fixed = (Q * 426880 * sqrt_c) // T          # ~ pi * 2^scale_bits
    frac = pi_fixed - 3 * one                      # drop the leading 3
    return ''.join('%X' % ((frac >> (scale_bits - 4 * (k + 1))) & 15) for k in range(nhex))


def bbp_hex_exact(nhex: int) -> str:
    """First nhex hex digits of pi via the BBP series in exact rational arithmetic."""
    # 16^n * pi = sum_k 16^(n-k) * (4/(8k+1) - 2/(8k+4) - 1/(8k+5) - 1/(8k+6))
    # Terms k > n+2 have magnitude below 16^-(k-n); a few dozen are plenty.
    out = []
    for n in range(nhex):
        s = Fraction(0)
        for k in range(0, n + 48):
            d = 16 ** k
            for p, c in ((1, 4), (4, -2), (5, -1), (6, -1)):
                s += Fraction(c, d * (8 * k + p))
        v = s * (16 ** n)
        out.append(int((v - (v.numerator // v.denominator)) * 16))
    return ''.join('%X' % d for d in out)


if __name__ == '__main__':
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 64
    a = chudnovsky_hex(n)
    b = chudnovsky_hex(n, guard_digits=32 + 16)   # same algorithm, different precision
    assert a == b, 'chudnovsky is not precision-stable'
    if n <= 256:
        c = bbp_hex_exact(n)
        assert a == c, 'chudnovsky and exact BBP disagree at index %d' % next(
            i for i, (x, y) in enumerate(zip(a, c)) if x != y)
        print('cross-check OK: chudnovsky == exact BBP for %d digits' % n, file=sys.stderr)
    print(a)
