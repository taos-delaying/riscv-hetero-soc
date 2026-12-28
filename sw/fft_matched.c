/*
 * Scalar Q15 equivalent of fft8_sdf.v.  Build with -DFFT_POINTS=32 or 1024.
 * x[M*r+c] -> FFT8 over r -> W_N^(p*c) -> M-point DIF over c -> X[8*q+p].
 * Only the arithmetic and quantization are shared with RTL, not its timing.
 */
#include <stdint.h>

#if FFT_POINTS == 1024
#include "fft1024_q15.h"
#define FFT_ENTRY fft1024_q15
#elif FFT_POINTS == 32
#include "fft32_q15.h"
#define FFT_ENTRY fft32_q15
#else
#error "FFT_POINTS must be 32 or 1024"
#endif

/* Both compilers used here (RV32I and host GCC) implement >>> as signed >>. */
#if ((-3 >> 1) != -2)
#error "This implementation requires arithmetic right shift"
#endif

enum { LANES = 8, M = FFT_POINTS / LANES };
typedef struct { int32_t re, im; } complex_i32;

/* One frame in .bss, not on the 4 KiB stack. The bare-metal API is serial. */
static complex_i32 work[M][LANES];

static inline int32_t sat16(int32_t x)
{
    return x < -32768 ? -32768 : (x > 32767 ? 32767 : x);
}

static inline int32_t sat17(int32_t x)
{
    return x < -65536 ? -65536 : (x > 65535 ? 65535 : x);
}

/* round(32768*sin(2*pi*k/1024)), k=0..256. Keep the exact axis value
 * 32768 for the SDF. The cross-stage ROM instead clips +1 to 32767. */
static const uint16_t quarter[257] = {
        0,   201,   402,   603,   804,  1005,  1206,  1407,  1608,  1809,
     2009,  2210,  2411,  2611,  2811,  3012,  3212,  3412,  3612,  3812,
     4011,  4211,  4410,  4609,  4808,  5007,  5205,  5404,  5602,  5800,
     5998,  6195,  6393,  6590,  6787,  6983,  7180,  7376,  7571,  7767,
     7962,  8157,  8351,  8546,  8740,  8933,  9127,  9319,  9512,  9704,
     9896, 10088, 10279, 10469, 10660, 10850, 11039, 11228, 11417, 11605,
    11793, 11980, 12167, 12354, 12540, 12725, 12910, 13095, 13279, 13463,
    13646, 13828, 14010, 14192, 14373, 14553, 14733, 14912, 15091, 15269,
    15447, 15624, 15800, 15976, 16151, 16326, 16500, 16673, 16846, 17018,
    17190, 17361, 17531, 17700, 17869, 18037, 18205, 18372, 18538, 18703,
    18868, 19032, 19195, 19358, 19520, 19681, 19841, 20001, 20160, 20318,
    20475, 20632, 20788, 20943, 21097, 21251, 21403, 21555, 21706, 21856,
    22006, 22154, 22302, 22449, 22595, 22740, 22884, 23028, 23170, 23312,
    23453, 23593, 23732, 23870, 24008, 24144, 24279, 24414, 24548, 24680,
    24812, 24943, 25073, 25202, 25330, 25457, 25583, 25708, 25833, 25956,
    26078, 26199, 26320, 26439, 26557, 26674, 26791, 26906, 27020, 27133,
    27246, 27357, 27467, 27576, 27684, 27791, 27897, 28002, 28106, 28209,
    28311, 28411, 28511, 28610, 28707, 28803, 28899, 28993, 29086, 29178,
    29269, 29359, 29448, 29535, 29622, 29707, 29792, 29875, 29957, 30038,
    30118, 30196, 30274, 30350, 30425, 30499, 30572, 30644, 30715, 30784,
    30853, 30920, 30986, 31050, 31114, 31177, 31238, 31298, 31357, 31415,
    31471, 31527, 31581, 31634, 31686, 31737, 31786, 31834, 31881, 31927,
    31972, 32015, 32058, 32099, 32138, 32177, 32214, 32251, 32286, 32319,
    32352, 32383, 32413, 32442, 32470, 32496, 32522, 32546, 32568, 32590,
    32610, 32629, 32647, 32664, 32679, 32693, 32706, 32718, 32729, 32738,
    32746, 32753, 32758, 32762, 32766, 32767, 32768
};

static inline complex_i32 twiddle(unsigned phase)
{
    unsigned k = phase & 255u;
    int32_t s = quarter[k], c = quarter[256u - k];
    switch ((phase >> 8) & 3u) {
    case 0: return (complex_i32){ c, -s };
    case 1: return (complex_i32){-s, -c };
    case 2: return (complex_i32){-c,  s };
    default:return (complex_i32){ s,  c };
    }
}

/* fft4_dit4.v retains both guard bits up to the single divide by four.
 * 'in' addresses one parity of a column, stride 2*M complex samples. */
static void fft4(const int16_t *in, complex_i32 out[4])
{
    const unsigned step = 4 * M;
    int32_t ar = in[0],          ai = in[1];
    int32_t br = in[step],       bi = in[step + 1];
    int32_t cr = in[2 * step],   ci = in[2 * step + 1];
    int32_t dr = in[3 * step],   di = in[3 * step + 1];

    out[0] = (complex_i32){(ar + cr + br + dr) >> 2, (ai + ci + bi + di) >> 2};
    out[1] = (complex_i32){(ar - cr + bi - di) >> 2, (ai - ci - br + dr) >> 2};
    out[2] = (complex_i32){(ar + cr - br - dr) >> 2, (ai + ci - bi - di) >> 2};
    out[3] = (complex_i32){(ar - cr - bi + di) >> 2, (ai - ci + br - dr) >> 2};
}

/* floor((e*32768 + t)/65536) = floor((e + floor(t/32768))/2).
 * For the lower output, negate t BEFORE shifting. No wide add is needed. */
static inline int32_t merge_scaled(int32_t e, int32_t t)
{
    return sat16((e + (t >> 15)) >> 1);
}

/* fft8_dit2.v: W=1 and -j are exact. For the two other roots use +/-23170. */
static void fft8(const int16_t *in, complex_i32 out[8])
{
    complex_i32 e[4], o[4];
    fft4(in, e);
    fft4(in + 2 * M, o);
    out[0] = (complex_i32){(e[0].re + o[0].re) >> 1, (e[0].im + o[0].im) >> 1};
    out[4] = (complex_i32){(e[0].re - o[0].re) >> 1, (e[0].im - o[0].im) >> 1};
    out[2] = (complex_i32){(e[2].re + o[2].im) >> 1, (e[2].im - o[2].re) >> 1};
    out[6] = (complex_i32){(e[2].re - o[2].im) >> 1, (e[2].im + o[2].re) >> 1};

    for (unsigned p = 1; p < 4; p += 2) {
        /* Factor out the common magnitude. |t| <= 65536*23170 < INT32_MAX. */
        int32_t tr = ((p == 1 ? o[p].re : -o[p].re) + o[p].im) * 23170;
        int32_t ti = ((p == 1 ? o[p].im : -o[p].im) - o[p].re) * 23170;
        out[p].re     = merge_scaled(e[p].re,  tr);
        out[p].im     = merge_scaled(e[p].im,  ti);
        out[p + 4].re = merge_scaled(e[p].re, -tr);
        out[p + 4].im = merge_scaled(e[p].im, -ti);
    }
}

/* Exact three-multiply complex product for signed 16-bit r,i. The shared
 * term is bounded by 65535*32768. Every other product and both results
 * fit int32_t since |wr| + |wi| <= 46342. No rounding inside the product. */
static inline complex_i32 product16(int32_t r, int32_t i, int32_t wr, int32_t wi)
{
    int32_t t = (r - i) * wr;
    return (complex_i32){t + i * (wr - wi), r * (wr + wi) - t};
}

static void front_end(const int16_t *input)
{
    for (unsigned c = 0; c < M; ++c) {
        complex_i32 *row = work[c];
        fft8(input + 2 * c, row);
        if (c == 0)
            continue;  /* Identity bypass on column zero and lane zero. */
        unsigned step = c * (1024 / FFT_POINTS);
        unsigned phase = step;
        for (unsigned p = 1; p < LANES; ++p, phase += step) {
            complex_i32 w = twiddle(phase);
            int32_t wr = sat16(w.re), wi = sat16(w.im);
            complex_i32 z = product16(row[p].re, row[p].im, wr, wi);
            row[p].re = sat17(z.re >> 15);
            row[p].im = sat17(z.im >> 15);
        }
    }
}

/* Split a difference into d = low + 65536*h with signed 16-bit low.
 * |d| <= 131071, hence h is 0, +/-1 or +/-2. Each whole 65536
 * contributes the coefficient itself after the final arithmetic >> 16. */
static inline int32_t fold_diff(int32_t d, int32_t wr, int32_t wi, complex_i32 *high)
{
    if ((uint32_t)(d + 32768) <= 65535u)
        return d;

    int32_t h = (d + 32768) >> 16;
    d -= h * 65536; /* A constant shift on RV32I, valid for negative h in C. */
    if (h < 0) {
        wr = -wr;
        wi = -wi;
        h = -h;
    }
    if (h == 2) {
        wr += wr;
        wi += wi;
    }
    high->re += wr;
    high->im += wi;
    return d;
}

/* Exactly sat17(((dr + j*di) * w) >>> 16), including odd negative inputs.
 * Apply the imaginary correction with j*w. Only saturate after recombining. */
static inline complex_i32 rotate_diff(int32_t dr, int32_t di, complex_i32 w)
{
    complex_i32 high = {0, 0};
    int32_t lr = fold_diff(dr,  w.re, w.im, &high);
    int32_t li = fold_diff(di, -w.im, w.re, &high);
    complex_i32 low = product16(lr, li, w.re, w.im);
    return (complex_i32){sat17(high.re + (low.re >> 16)),
                         sat17(high.im + (low.im >> 16))};
}

/* Radix-2 DIF, using memory instead of SDF feedback delays. */
static void dif_lanes(void)
{
    unsigned step = 1024 / M;
    for (unsigned half = M / 2; half; half >>= 1, step <<= 1) {
        for (unsigned j = 0; j < half; ++j) {
            complex_i32 w = twiddle(j * step);
            for (unsigned a = j; a < M; a += 2 * half) {
                complex_i32 *lo = work[a], *hi = work[a + half];
                for (unsigned p = 0; p < LANES; ++p) {
                    int32_t dr = lo[p].re - hi[p].re;
                    int32_t di = lo[p].im - hi[p].im;
                    lo[p].re = (lo[p].re + hi[p].re) >> 1;
                    lo[p].im = (lo[p].im + hi[p].im) >> 1;
                    if (j == 0) {
                        hi[p] = (complex_i32){dr >> 1, di >> 1};
                    } else if (2 * j == half) {
                        hi[p] = (complex_i32){di >> 1, (-dr) >> 1};
                    } else {
                        hi[p] = rotate_diff(dr, di, w);
                    }
                }
            }
        }
    }
}

void FFT_ENTRY(int16_t *buffer)
{
    front_end(buffer);
    dif_lanes();

    /* Reverse just the log2(M) group bits, keeping the lane index natural. */
    for (unsigned group = 0; group < M; ++group) {
        unsigned q = 0;
        for (unsigned bit = 1; bit < M; bit <<= 1)
            q = (q << 1) | ((group & bit) != 0);
        for (unsigned p = 0; p < LANES; ++p) {
            unsigned k = LANES * q + p;
            buffer[2 * k]     = (int16_t)sat16(work[group][p].re);
            buffer[2 * k + 1] = (int16_t)sat16(work[group][p].im);
        }
    }
}
