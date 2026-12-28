"""Bit-exact host test for the in-place FFT. Run with LIBRARY and 32 or 1024."""

import ctypes
import math
import random
import re
import sys
from pathlib import Path


def saturate(value, bits):
    limit = 1 << (bits - 1)
    return max(-limit, min(limit - 1, value))


def multiply(a, b):
    ar, ai = a
    br, bi = b
    return ar * br - ai * bi, ar * bi + ai * br


def narrow(pair, shift, bits):
    # Signed right shift rounds toward negative infinity, including for odd values.
    return tuple(saturate(v >> shift, bits) for v in pair)


def twiddle(k, n, bits=17):
    angle = 2 * math.pi * k / n

    def quantize(x):
        magnitude = math.floor(abs(x) * 32768 + 0.5)
        return saturate(-magnitude if x < 0 else magnitude, bits)

    return quantize(math.cos(angle)), quantize(-math.sin(angle))


def check_rtl_tables(n):
    """Cross-check the numerical oracle against the actual HDL constants."""
    fft = Path(__file__).resolve().parents[2] / "ip" / "fft"
    rom = (fft / "fft_twiddle_4096.hex").read_text(encoding="ascii").splitlines()
    for c in range(n // 8):
        row = int(rom[c * (4096 // n)], 16)
        for p in range(1, 8):
            wr, wi = twiddle(p * c, n, 16)
            packed = ((wi & 65535) << 16) | (wr & 65535)
            if ((row >> (32 * (p - 1))) & 0xffffffff) != packed:
                raise AssertionError(f"Cross ROM mismatch at p={p}, c={c}")
    rtl = (fft / "fft_sdf_stage.v").read_text(encoding="utf-8")
    entries = re.findall(r"8'd(\d+)\s*:\s*sin_q15\s*=\s*16'h([0-9a-fA-F]+)", rtl)
    sine = {int(k): int(v, 16) for k, v in entries}
    if any(sine.get(k) != -twiddle(k, 512)[1] for k in range(129)):
        raise AssertionError("SDF sine table mismatch")


def fft4(samples):
    # Direct four-point DFT with exact roots. Truncate only after summing.
    roots = [(1, 0), (0, -1), (-1, 0), (0, 1)]
    result = []
    for k in range(4):
        terms = [multiply(x, roots[k * i % 4]) for i, x in enumerate(samples)]
        result.append(tuple(sum(axis) >> 2 for axis in zip(*terms)))
    return result


def fft8(samples):
    even = fft4(samples[::2])
    odd = fft4(samples[1::2])
    result = []
    for k in range(8):
        a = even[k % 4]
        b = multiply(odd[k % 4], twiddle(k, 8))
        result.append(narrow((a[0] * 32768 + b[0], a[1] * 32768 + b[1]), 16, 16))
    return result


def dif(samples):
    """Compute a single SDF lane in natural order by interleaving even/odd bins."""
    n = len(samples)
    if n == 1:
        return samples
    sums, differences = [], []
    for j in range(n // 2):
        ar, ai = samples[j]
        br, bi = samples[j + n // 2]
        sums.append(((ar + br) >> 1, (ai + bi) >> 1))
        # Keep the low bit through the rotation, even for multiplication by -j.
        product = multiply((ar - br, ai - bi), twiddle(j, n))
        differences.append(narrow(product, 16, 17))
    return [v for pair in zip(dif(sums), dif(differences)) for v in pair]


def reference(samples):
    # Same quantization boundaries as ip/fft/tb_fft32_dit2.v. Generate all
    # coefficients independently of the implementation's tables.
    n = len(samples)
    m = n // 8
    lanes = [[] for _ in range(8)]
    for c in range(m):
        for p, value in enumerate(fft8(samples[c::m])):
            if p and c:  # Exact identity bypass, not a multiply by 32767.
                value = narrow(multiply(value, twiddle(p * c, n, 16)), 15, 17)
            lanes[p].append(value)
    spectra = [dif(lane) for lane in lanes]
    return [narrow(v, 0, 16) for group in zip(*spectra) for v in group]


def vectors(n):
    zeros = [(0, 0)] * n
    yield "firmware input", [(16384, 0)] * n
    yield "DC", [(16385, 0)] * n
    yield "shifted impulse", [(0, 0), (16384, 8192)] + zeros[2:]
    yield "negative extreme", zeros[:3] + [(-32768, -32768)] + zeros[4:]
    yield "opposite extremes", [(-32768, 32767), (32767, -32768)] * (n // 2)
    # Equal FFT8 rows copy the column through lane 0. Force wide positive
    # and negative differences on ordinary (non-axis) twiddles in the DIF.
    for sign in (1, -1):
        a, b = (32767, -32768), (-32768, 32767)
        row = [a] * (n // 16) + [b] * (n // 16)
        yield f"wide DIF {sign}", row[::sign] * 8
    for a in (32767, -32767):
        pattern = [(a, a), (-a, a), (-a, -a), (a, -a)]
        yield f"saturation {a}", [pattern[(i // 2) % 4] for i in range(n)]
    rng = random.Random(20261223)
    for bound in (16, 1024, 32768):
        yield f"random {bound}", [
            (rng.randrange(-bound, bound), rng.randrange(-bound, bound)) for _ in range(n)
        ]
    angles = [2 * math.pi * (n // 4 + 3) * i / n for i in range(n)]
    yield "complex tone", [
        (round(12000 * math.cos(t)), round(12000 * math.sin(t))) for t in angles
    ]
    yield "zero after tone", zeros
    yield "repeat DC", [(16385, 0)] * n


def run(library, n):
    check_rtl_tables(n)
    transform = getattr(ctypes.CDLL(library), f"fft{n}_q15")
    pointer = ctypes.POINTER(ctypes.c_int16)
    transform.argtypes = [pointer]
    transform.restype = None
    # Use 32-bit storage to guarantee word alignment and guard both boundaries.
    words = (ctypes.c_uint32 * (n + 2))()
    data = ctypes.cast(ctypes.byref(words, 4), pointer)
    guards = (0x1234ABCD, 0xDEAD5678)
    for count, (name, samples) in enumerate(vectors(n), 1):
        words[0], words[-1] = guards
        for i, (re, im) in enumerate(samples):
            data[2 * i], data[2 * i + 1] = re, im
        transform(data)
        if (words[0], words[-1]) != guards:
            raise AssertionError(f"N={n} {name}: buffer guard changed")
        actual = [(data[2 * k], data[2 * k + 1]) for k in range(n)]
        if name == "complex tone":
            peak = max(range(n), key=lambda k: sum(v * v for v in actual[k]))
            if peak != n // 4 + 3:
                raise AssertionError(f"N={n} {name}: wrong peak at bin {peak}")
        if name in ("DC", "repeat DC"):
            expected = [(16385, 0)] + [(0, 0)] * (n - 1)
        else:
            expected = reference(samples)
        for k, got in enumerate(actual):
            want = expected[k]
            if got != want:
                raise AssertionError(f"N={n} {name} bin {k}: got {got}, expected {want}")
    print(f"PASS FFT{n}: {count} frames matched, guards intact")


if __name__ == "__main__":
    if len(sys.argv) != 3 or sys.argv[2] not in ("32", "1024"):
        raise SystemExit(f"Usage: {sys.argv[0]} LIBRARY 32|1024")
    run(sys.argv[1], int(sys.argv[2]))
