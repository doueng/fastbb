// hw: what the M1's own cores offer a runtime, measured. Prints EDN.
//   crc32c over 64 MB: the CRC32CX instruction against a byte table.
//   scanning 64 MB for the reader's delimiters ( ) [ ] { } " ; \ and space:
//     NEON (16 bytes per step) against a byte loop.
//   Murmur3 hashing of 1M short strings (Clojure's String hasheq).
// Run it pinned with taskset to compare a P core (4-7) with an E core (0-3).
#include <arm_acle.h>
#include <arm_neon.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define N (64u << 20)

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec * 1e-9;
}

static uint32_t table[256];
static void table_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c >> 1) ^ (0x82F63B78u & (0u - (c & 1)));
        table[i] = c;
    }
}
static uint32_t crc_soft(const uint8_t *p, size_t n) {
    uint32_t c = ~0u;
    for (size_t i = 0; i < n; i++) c = table[(c ^ p[i]) & 0xff] ^ (c >> 8);
    return ~c;
}
static uint32_t crc_hw(const uint8_t *p, size_t n) {
    uint32_t c = ~0u;
    assert(n % 8 == 0);
    for (size_t i = 0; i < n; i += 8) {
        uint64_t w;
        memcpy(&w, p + i, 8);
        c = __crc32cd(c, w);
    }
    return ~c;
}

static int delim(uint8_t b) {
    return b == '(' || b == ')' || b == '[' || b == ']' || b == '{' || b == '}' || b == '"' || b == ';' || b == '\\' || b == ' ';
}
__attribute__((optimize("no-tree-vectorize"))) static size_t scan_scalar(const uint8_t *p, size_t n) {
    size_t hits = 0;
    for (size_t i = 0; i < n; i++) hits += delim(p[i]);
    return hits;
}
static size_t scan_neon(const uint8_t *p, size_t n) {
    // Bytes 0x20..0x7f only matter here; a 16-entry lookup on the low nibble
    // per high nibble would be faster still, plain compares are enough to show it.
    const uint8x16_t ks[10] = {vdupq_n_u8('('), vdupq_n_u8(')'), vdupq_n_u8('['), vdupq_n_u8(']'), vdupq_n_u8('{'),
                               vdupq_n_u8('}'), vdupq_n_u8('"'), vdupq_n_u8(';'), vdupq_n_u8('\\'), vdupq_n_u8(' ')};
    size_t hits = 0;
    assert(n % (16 * 255) == 0 || n % 16 == 0);
    size_t i = 0;
    while (i < n) {
        // Per-lane counters; a lane takes at most 255 hits before it is summed.
        uint8x16_t cnt = vdupq_n_u8(0);
        size_t end = i + 16 * 255 < n ? i + 16 * 255 : n;
        for (; i < end; i += 16) {
            uint8x16_t v = vld1q_u8(p + i);
            uint8x16_t m = vceqq_u8(v, ks[0]);
            for (int k = 1; k < 10; k++) m = vorrq_u8(m, vceqq_u8(v, ks[k]));
            cnt = vsubq_u8(cnt, m);  // a hit is 0xff, so subtracting adds one
        }
        hits += vaddlvq_u8(cnt);
    }
    return hits;
}

static uint32_t rotl(uint32_t x, int r) { return (x << r) | (x >> (32 - r)); }
static uint32_t mix_k1(uint32_t k) { k *= 0xcc9e2d51u; k = rotl(k, 15); return k * 0x1b873593u; }
static uint32_t mix_h1(uint32_t h, uint32_t k) { h ^= k; h = rotl(h, 13); return h * 5 + 0xe6546b64u; }
// clojure.lang.Murmur3.hashInt(String.hashCode()), as Clojure hashes a string.
static uint32_t string_hasheq(const uint8_t *s, size_t n) {
    int32_t h = 0;
    for (size_t i = 0; i < n; i++) h = 31 * h + s[i];
    uint32_t k = mix_k1((uint32_t)h), h1 = mix_h1(0, k);
    h1 ^= 4; h1 ^= h1 >> 16; h1 *= 0x85ebca6bu; h1 ^= h1 >> 13; h1 *= 0xc2b2ae35u; h1 ^= h1 >> 16;
    return h1;
}

int main(void) {
    uint8_t *buf = malloc(N);
    assert(buf);
    uint64_t x = 88172645463325252ull;
    const char *alphabet = "abcdefghij  (()[]{}\";:-0123456789\n";
    size_t alen = strlen(alphabet);
    for (size_t i = 0; i < N; i++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; buf[i] = (uint8_t)alphabet[x % alen]; }
    table_init();

    double t0 = now(); volatile uint32_t a = crc_soft(buf, N); double t1 = now();
    volatile uint32_t b = crc_hw(buf, N); double t2 = now();
    assert(a == b);
    volatile size_t s1 = scan_scalar(buf, N); double t3 = now();
    volatile size_t s2 = scan_neon(buf, N); double t4 = now();
    assert(s1 == s2);
    uint32_t acc = 0;
    for (size_t i = 0; i < (1u << 20); i++) acc ^= string_hasheq(buf + (i * 13) % (N - 32), 12);
    volatile uint32_t sink = acc;
    (void)sink;
    double t5 = now();
    double gb = N / 1e9;
    printf("{:crc32c-soft-gbps %.2f :crc32c-hw-gbps %.2f :scan-scalar-gbps %.2f :scan-neon-gbps %.2f :hash-1m-strings-ms %.1f}\n",
           gb / (t1 - t0), gb / (t2 - t1), gb / (t3 - t2), gb / (t4 - t3), (t5 - t4) * 1e3);
    free(buf);
    return 0;
}
