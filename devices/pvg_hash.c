/* The change detector behind the IOSurface copy (see devices/pvg_hash.h). Kept
   out of pvg_metal.m so it needs no Metal to build or to test. */
#include "pvg_hash.h"

#include <string.h>
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif

/* Change detector over every byte (must see every single byte change and distinct lengths).
   Uses 4-way hardware CRC32C on Apple Silicon (1 cycle / 8 bytes), falling back to 8-way FNV-1a. */
uint64_t hv_pvg_hash_bytes(const uint8_t *from, uint64_t len) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    uint32_t c0 = (uint32_t)(len ^ 0xcbf29ce4u), c1 = (uint32_t)((len >> 32) ^ 0x9e3779b9u);
    uint32_t c2 = 0xc2b2ae3du, c3 = 0x165667b1u;
    uint64_t i = 0;
    for (; i + 32 <= len; i += 32) {
        uint64_t v[4];
        memcpy(v, from + i, sizeof v);
        c0 = __crc32cd(c0, v[0]);
        c1 = __crc32cd(c1, v[1]);
        c2 = __crc32cd(c2, v[2]);
        c3 = __crc32cd(c3, v[3]);
    }
    for (; i + 8 <= len; i += 8) {
        uint64_t v;
        memcpy(&v, from + i, sizeof v);
        c0 = __crc32cd(c0, v);
    }
    for (; i < len; i++) c0 = __crc32cb(c0, from[i]);
    uint64_t lo = ((uint64_t)c0 << 32) | c1;
    uint64_t hi = ((uint64_t)c2 << 32) | c3;
    uint64_t hash = (lo ^ (hi * 0x9e3779b97f4a7c15ull) ^ len) * 0xff51afd7ed558ccdull;
    return hash ^ (hash >> 31);
#else
    uint64_t h[8] = {0xcbf29ce484222325ull ^ len, 0x9e3779b97f4a7c15ull, 0xc2b2ae3d27d4eb4full, 0x165667b19e3779f9ull,
                     0x27d4eb2f165667c5ull, 0x85ebca77c2b2ae63ull, 0x9ae16a3b2f90404full, 0x2545f4914f6cdd1dull};
    uint64_t i = 0;
    for (; i + 64 <= len; i += 64) {
        uint64_t v[8];
        memcpy(v, from + i, sizeof v);
        for (int k = 0; k < 8; k++) h[k] = (h[k] ^ v[k]) * 0x100000001b3ull;
    }
    for (; i + 8 <= len; i += 8) {
        uint64_t v;
        memcpy(&v, from + i, sizeof v);
        h[0] = (h[0] ^ v) * 0x100000001b3ull;
    }
    if (i < len) { /* the last few bytes, zero-padded; len is folded in above so a shorter tail cannot match a longer one */
        uint64_t v = 0;
        memcpy(&v, from + i, (size_t)(len - i));
        h[0] = (h[0] ^ v) * 0x100000001b3ull;
    }
    uint64_t hash = 0;
    for (int k = 0; k < 8; k++) hash ^= (h[k] ^ (uint64_t)k) * 0xff51afd7ed558ccdull;
    return hash ^ (hash >> 31);
#endif
}
