/*
 * shortmessage.c — reusable shortMessage client library (C). See shortmessage.h.
 *
 * Crypto back ends:
 *   Apple (macOS, iOS, simulator): Security.framework for RSA (key generation,
 *     RSA-OAEP-SHA256) and CommonCrypto for MD5/SHA-256/AES blocks. AES-256-GCM
 *     is built on CommonCrypto's AES block cipher below, because CommonCrypto
 *     has no public GCM API. No third-party libraries, so an iOS app only links
 *     Security and Foundation-free system frameworks.
 *   Other Unix: OpenSSL libcrypto (-lcrypto).
 * QR codes: third_party/qrcodegen.c (Project Nayuki, MIT), PNG written here
 *   with uncompressed deflate blocks, so no zlib or image library is needed.
 * HTTP: plain HTTP/1.1 over BSD sockets (the relay is http://).
 */
#include "shortmessage.h"
#include "../third_party/qrcodegen.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netdb.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>
#include <poll.h>

#if defined(__APPLE__)
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
#include <Security/Security.h>
#define SM_APPLE 1
#else
#include <openssl/bio.h>
#include <openssl/evp.h>
#include <openssl/md5.h>
#include <openssl/pem.h>
#include <openssl/rand.h>
#include <openssl/rsa.h>
#include <openssl/sha.h>
#define SM_APPLE 0
#endif

/* ======================================================================
 * small utilities
 * ==================================================================== */

typedef struct { unsigned char *d; size_t n, cap; } buf;

static int buf_reserve(buf *b, size_t extra) {
    if (b->n + extra + 1 <= b->cap) return 0;
    size_t cap = b->cap ? b->cap : 256;
    while (cap < b->n + extra + 1) cap *= 2;
    unsigned char *p = realloc(b->d, cap);
    if (!p) return -1;
    b->d = p; b->cap = cap;
    return 0;
}
static int buf_add(buf *b, const void *p, size_t n) {
    if (buf_reserve(b, n)) return -1;
    memcpy(b->d + b->n, p, n);
    b->n += n;
    b->d[b->n] = 0;
    return 0;
}
static int buf_str(buf *b, const char *s) { return buf_add(b, s, strlen(s)); }
static int buf_fmt(buf *b, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    va_list ap2; va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n < 0 || buf_reserve(b, (size_t)n)) { va_end(ap2); return -1; }
    vsnprintf((char *)b->d + b->n, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    b->n += (size_t)n;
    return 0;
}
static void buf_free(buf *b) { free(b->d); b->d = NULL; b->n = b->cap = 0; }

static char *xstrdup(const char *s) { return s ? strdup(s) : NULL; }

static int rnd_bytes(unsigned char *out, size_t n) {
#if SM_APPLE
    return SecRandomCopyBytes(kSecRandomDefault, n, out) == errSecSuccess ? 0 : -1;
#else
    return RAND_bytes(out, (int)n) == 1 ? 0 : -1;
#endif
}

static void md5_hex(const unsigned char *d, size_t n, char out[33]) {
    unsigned char h[16];
#if SM_APPLE
    CC_MD5(d, (CC_LONG)n, h);
#else
    MD5(d, n, h);
#endif
    for (int i = 0; i < 16; i++) sprintf(out + 2 * i, "%02x", h[i]);
    out[32] = 0;
}

static void sha256_hex(const unsigned char *d, size_t n, char out[65]) {
    unsigned char h[32];
#if SM_APPLE
    CC_SHA256(d, (CC_LONG)n, h);
#else
    SHA256(d, n, h);
#endif
    for (int i = 0; i < 32; i++) sprintf(out + 2 * i, "%02x", h[i]);
    out[64] = 0;
}

/* ---- base64 ---- */
static const char B64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

static char *b64_encode(const unsigned char *d, size_t n) {
    char *o = malloc(4 * ((n + 2) / 3) + 1);
    if (!o) return NULL;
    size_t i = 0, j = 0;
    while (i + 2 < n) {
        uint32_t v = (uint32_t)d[i] << 16 | (uint32_t)d[i + 1] << 8 | d[i + 2];
        o[j++] = B64[v >> 18]; o[j++] = B64[(v >> 12) & 63]; o[j++] = B64[(v >> 6) & 63]; o[j++] = B64[v & 63];
        i += 3;
    }
    if (i < n) {
        uint32_t v = (uint32_t)d[i] << 16;
        int two = (i + 1 < n);
        if (two) v |= (uint32_t)d[i + 1] << 8;
        o[j++] = B64[v >> 18]; o[j++] = B64[(v >> 12) & 63];
        o[j++] = two ? B64[(v >> 6) & 63] : '=';
        o[j++] = '=';
    }
    o[j] = 0;
    return o;
}

static int b64_val(int c) {
    if (c >= 'A' && c <= 'Z') return c - 'A';
    if (c >= 'a' && c <= 'z') return c - 'a' + 26;
    if (c >= '0' && c <= '9') return c - '0' + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

/* Decodes, ignoring whitespace. Returns malloc'd bytes, sets *outn. NULL on error. */
static unsigned char *b64_decode(const char *s, size_t *outn) {
    if (!s) return NULL;
    size_t len = strlen(s);
    unsigned char *o = malloc(len / 4 * 3 + 3);
    if (!o) return NULL;
    size_t n = 0; uint32_t acc = 0; int bits = 0;
    for (size_t i = 0; i < len; i++) {
        int c = (unsigned char)s[i];
        if (c == '=' ) break;
        if (isspace(c)) continue;
        int v = b64_val(c);
        if (v < 0) { free(o); return NULL; }
        acc = (acc << 6) | (uint32_t)v; bits += 6;
        if (bits >= 8) { bits -= 8; o[n++] = (unsigned char)((acc >> bits) & 0xff); }
    }
    *outn = n;
    return o;
}

/* ======================================================================
 * JSON (minimal DOM)
 * ==================================================================== */
enum { J_NULL, J_BOOL, J_NUM, J_STR, J_ARR, J_OBJ };

typedef struct jval {
    int type;
    int boolean;
    double num;
    char *str;             /* decoded string */
    struct jval **items;   /* array items or object values */
    char **keys;           /* object keys */
    size_t count;
} jval;

static jval *jnew(int t) { jval *v = calloc(1, sizeof *v); if (v) v->type = t; return v; }

static void jfree(jval *v) {
    if (!v) return;
    for (size_t i = 0; i < v->count; i++) {
        jfree(v->items[i]);
        if (v->keys) free(v->keys[i]);
    }
    free(v->items); free(v->keys); free(v->str); free(v);
}

static void jskip(const char **p) { while (**p && isspace((unsigned char)**p)) (*p)++; }

static int jappend(jval *parent, char *key, jval *child) {
    jval **it = realloc(parent->items, (parent->count + 1) * sizeof *it);
    if (!it) return -1;
    parent->items = it;
    if (parent->type == J_OBJ) {
        char **k = realloc(parent->keys, (parent->count + 1) * sizeof *k);
        if (!k) return -1;
        parent->keys = k;
        parent->keys[parent->count] = key;
    }
    parent->items[parent->count++] = child;
    return 0;
}

static int utf8_put(buf *b, uint32_t cp) {
    unsigned char t[4];
    if (cp < 0x80) { t[0] = (unsigned char)cp; return buf_add(b, t, 1); }
    if (cp < 0x800) { t[0] = 0xc0 | (cp >> 6); t[1] = 0x80 | (cp & 63); return buf_add(b, t, 2); }
    if (cp < 0x10000) { t[0] = 0xe0 | (cp >> 12); t[1] = 0x80 | ((cp >> 6) & 63); t[2] = 0x80 | (cp & 63); return buf_add(b, t, 3); }
    t[0] = 0xf0 | (cp >> 18); t[1] = 0x80 | ((cp >> 12) & 63); t[2] = 0x80 | ((cp >> 6) & 63); t[3] = 0x80 | (cp & 63);
    return buf_add(b, t, 4);
}

static int hex4(const char *p, uint32_t *out) {
    uint32_t v = 0;
    for (int i = 0; i < 4; i++) {
        int c = (unsigned char)p[i];
        v <<= 4;
        if (c >= '0' && c <= '9') v |= (uint32_t)(c - '0');
        else if (c >= 'a' && c <= 'f') v |= (uint32_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') v |= (uint32_t)(c - 'A' + 10);
        else return -1;
    }
    *out = v;
    return 0;
}

static char *jparse_string(const char **p) {
    if (**p != '"') return NULL;
    (*p)++;
    buf b = {0};
    while (**p && **p != '"') {
        unsigned char c = (unsigned char)**p;
        if (c == '\\') {
            (*p)++;
            char e = **p;
            if (!e) goto fail;
            switch (e) {
                case '"': case '\\': case '/': buf_add(&b, &e, 1); break;
                case 'b': buf_add(&b, "\b", 1); break;
                case 'f': buf_add(&b, "\f", 1); break;
                case 'n': buf_add(&b, "\n", 1); break;
                case 'r': buf_add(&b, "\r", 1); break;
                case 't': buf_add(&b, "\t", 1); break;
                case 'u': {
                    uint32_t cp;
                    if (hex4(*p + 1, &cp)) goto fail;
                    *p += 4;
                    if (cp >= 0xd800 && cp <= 0xdbff && (*p)[1] == '\\' && (*p)[2] == 'u') {
                        uint32_t lo;
                        if (!hex4(*p + 3, &lo) && lo >= 0xdc00 && lo <= 0xdfff) {
                            cp = 0x10000 + ((cp - 0xd800) << 10) + (lo - 0xdc00);
                            *p += 6;
                        }
                    }
                    utf8_put(&b, cp);
                    break;
                }
                default: goto fail;
            }
            (*p)++;
        } else {
            buf_add(&b, &c, 1);
            (*p)++;
        }
    }
    if (**p != '"') goto fail;
    (*p)++;
    if (!b.d) { b.d = (unsigned char *)strdup(""); }
    return (char *)b.d;
fail:
    buf_free(&b);
    return NULL;
}

static jval *jparse_value(const char **p, int depth) {
    if (depth > 200) return NULL;
    jskip(p);
    char c = **p;
    if (c == '"') {
        jval *v = jnew(J_STR);
        if (!v) return NULL;
        v->str = jparse_string(p);
        if (!v->str) { jfree(v); return NULL; }
        return v;
    }
    if (c == '{') {
        (*p)++;
        jval *v = jnew(J_OBJ);
        jskip(p);
        if (**p == '}') { (*p)++; return v; }
        for (;;) {
            jskip(p);
            char *k = jparse_string(p);
            if (!k) { jfree(v); return NULL; }
            jskip(p);
            if (**p != ':') { free(k); jfree(v); return NULL; }
            (*p)++;
            jval *child = jparse_value(p, depth + 1);
            if (!child || jappend(v, k, child)) { free(k); jfree(child); jfree(v); return NULL; }
            jskip(p);
            if (**p == ',') { (*p)++; continue; }
            if (**p == '}') { (*p)++; return v; }
            jfree(v); return NULL;
        }
    }
    if (c == '[') {
        (*p)++;
        jval *v = jnew(J_ARR);
        jskip(p);
        if (**p == ']') { (*p)++; return v; }
        for (;;) {
            jval *child = jparse_value(p, depth + 1);
            if (!child || jappend(v, NULL, child)) { jfree(child); jfree(v); return NULL; }
            jskip(p);
            if (**p == ',') { (*p)++; continue; }
            if (**p == ']') { (*p)++; return v; }
            jfree(v); return NULL;
        }
    }
    if (!strncmp(*p, "true", 4)) { *p += 4; jval *v = jnew(J_BOOL); v->boolean = 1; return v; }
    if (!strncmp(*p, "false", 5)) { *p += 5; jval *v = jnew(J_BOOL); return v; }
    if (!strncmp(*p, "null", 4)) { *p += 4; return jnew(J_NULL); }
    if (c == '-' || isdigit((unsigned char)c)) {
        char *end;
        double d = strtod(*p, &end);
        if (end == *p) return NULL;
        *p = end;
        jval *v = jnew(J_NUM);
        v->num = d;
        return v;
    }
    return NULL;
}

static jval *jparse(const char *s) {
    const char *p = s;
    jval *v = jparse_value(&p, 0);
    if (!v) return NULL;
    jskip(&p);
    if (*p) { jfree(v); return NULL; }
    return v;
}

static jval *jget(const jval *o, const char *key) {
    if (!o || o->type != J_OBJ) return NULL;
    for (size_t i = o->count; i-- > 0;)
        if (!strcmp(o->keys[i], key)) return o->items[i];
    return NULL;
}
static const char *jstr(const jval *o, const char *key) {
    jval *v = jget(o, key);
    return (v && v->type == J_STR) ? v->str : NULL;
}

/* JSON string literal, escaped the way Python json.dumps does by default
 * (ensure_ascii=True): non-ASCII becomes \uXXXX (surrogate pairs above U+FFFF). */
static int jquote(buf *b, const char *s) {
    buf_str(b, "\"");
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        unsigned char c = *p;
        if (c == '"') buf_str(b, "\\\"");
        else if (c == '\\') buf_str(b, "\\\\");
        else if (c == '\n') buf_str(b, "\\n");
        else if (c == '\r') buf_str(b, "\\r");
        else if (c == '\t') buf_str(b, "\\t");
        else if (c == '\b') buf_str(b, "\\b");
        else if (c == '\f') buf_str(b, "\\f");
        else if (c < 0x20) buf_fmt(b, "\\u%04x", c);
        else if (c < 0x7f) buf_add(b, &c, 1);
        else {
            uint32_t cp = 0; int n = 0;
            if ((c & 0xe0) == 0xc0) { cp = c & 0x1f; n = 1; }
            else if ((c & 0xf0) == 0xe0) { cp = c & 0x0f; n = 2; }
            else if ((c & 0xf8) == 0xf0) { cp = c & 0x07; n = 3; }
            else { buf_fmt(b, "\\u%04x", c); p++; continue; }
            int ok = 1;
            for (int i = 1; i <= n; i++) {
                if ((p[i] & 0xc0) != 0x80) { ok = 0; break; }
                cp = (cp << 6) | (p[i] & 0x3f);
            }
            if (!ok) { buf_fmt(b, "\\u%04x", c); p++; continue; }
            if (cp >= 0x10000) {
                cp -= 0x10000;
                buf_fmt(b, "\\u%04x\\u%04x", 0xd800 + (cp >> 10), 0xdc00 + (cp & 0x3ff));
            } else buf_fmt(b, "\\u%04x", cp);
            p += n;
        }
        p++;
    }
    return buf_str(b, "\"");
}

/* ======================================================================
 * AES-256-GCM
 * ==================================================================== */
typedef struct { unsigned char rk[240]; int nr; } aes256;

static const unsigned char sbox[256] = {
0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16};

static unsigned char xtime(unsigned char x) { return (unsigned char)((x << 1) ^ ((x >> 7) * 0x1b)); }

static void aes256_init(aes256 *a, const unsigned char key[32]) {
    /* key expansion for AES-256 (Nk=8, Nr=14) */
    unsigned char *w = a->rk;
    memcpy(w, key, 32);
    unsigned char rcon = 1;
    for (int i = 8; i < 60; i++) {
        unsigned char t[4];
        memcpy(t, w + 4 * (i - 1), 4);
        if (i % 8 == 0) {
            unsigned char tmp = t[0];
            t[0] = sbox[t[1]] ^ rcon; t[1] = sbox[t[2]]; t[2] = sbox[t[3]]; t[3] = sbox[tmp];
            rcon = xtime(rcon);
        } else if (i % 8 == 4) {
            for (int j = 0; j < 4; j++) t[j] = sbox[t[j]];
        }
        for (int j = 0; j < 4; j++) w[4 * i + j] = w[4 * (i - 8) + j] ^ t[j];
    }
    a->nr = 14;
}

static void aes_encrypt_block(const aes256 *a, const unsigned char in[16], unsigned char out[16]) {
    unsigned char s[16];
    memcpy(s, in, 16);
    for (int i = 0; i < 16; i++) s[i] ^= a->rk[i];
    for (int r = 1; r <= a->nr; r++) {
        for (int i = 0; i < 16; i++) s[i] = sbox[s[i]];
        unsigned char t[16];
        /* ShiftRows: state is column-major, s[4*col + row] */
        for (int c = 0; c < 4; c++)
            for (int row = 0; row < 4; row++)
                t[4 * c + row] = s[4 * ((c + row) % 4) + row];
        memcpy(s, t, 16);
        if (r != a->nr) {
            for (int c = 0; c < 4; c++) {
                unsigned char *p = s + 4 * c;
                unsigned char a0 = p[0], a1 = p[1], a2 = p[2], a3 = p[3];
                unsigned char all = a0 ^ a1 ^ a2 ^ a3;
                p[0] ^= all ^ xtime(a0 ^ a1);
                p[1] ^= all ^ xtime(a1 ^ a2);
                p[2] ^= all ^ xtime(a2 ^ a3);
                p[3] ^= all ^ xtime(a3 ^ a0);
            }
        }
        for (int i = 0; i < 16; i++) s[i] ^= a->rk[16 * r + i];
    }
    memcpy(out, s, 16);
}

/* GHASH multiplication in GF(2^128) */
static void gf_mul(unsigned char x[16], const unsigned char y[16]) {
    unsigned char z[16] = {0}, v[16];
    memcpy(v, y, 16);
    for (int i = 0; i < 128; i++) {
        if ((x[i >> 3] >> (7 - (i & 7))) & 1)
            for (int j = 0; j < 16; j++) z[j] ^= v[j];
        int lsb = v[15] & 1;
        for (int j = 15; j > 0; j--) v[j] = (unsigned char)((v[j] >> 1) | ((v[j - 1] & 1) << 7));
        v[0] >>= 1;
        if (lsb) v[0] ^= 0xe1;
    }
    memcpy(x, z, 16);
}

static void ghash_update(unsigned char y[16], const unsigned char h[16], const unsigned char *d, size_t n) {
    while (n > 0) {
        size_t k = n < 16 ? n : 16;
        for (size_t i = 0; i < k; i++) y[i] ^= d[i];
        gf_mul(y, h);
        d += k; n -= k;
    }
}

static void inc32(unsigned char ctr[16]) {
    for (int i = 15; i >= 12; i--) { if (++ctr[i]) break; }
}

static void gctr(const aes256 *a, unsigned char ctr[16], const unsigned char *in, size_t n, unsigned char *out) {
    unsigned char ks[16];
    while (n > 0) {
        inc32(ctr);
        aes_encrypt_block(a, ctr, ks);
        size_t k = n < 16 ? n : 16;
        for (size_t i = 0; i < k; i++) out[i] = in[i] ^ ks[i];
        in += k; out += k; n -= k;
    }
}

static void gcm_tag(const aes256 *a, const unsigned char h[16], const unsigned char j0[16],
                    const unsigned char *ct, size_t n, unsigned char tag[16]) {
    unsigned char y[16] = {0}, lens[16] = {0}, e[16];
    ghash_update(y, h, ct, n);
    uint64_t cbits = (uint64_t)n * 8;
    for (int i = 0; i < 8; i++) lens[15 - i] = (unsigned char)(cbits >> (8 * i));
    for (int i = 0; i < 16; i++) y[i] ^= lens[i];
    gf_mul(y, h);
    aes_encrypt_block(a, j0, e);
    for (int i = 0; i < 16; i++) tag[i] = y[i] ^ e[i];
}

/* Encrypt: out_ct gets n bytes, tag 16 bytes. 12-byte nonce. */
static void aesgcm_encrypt(const unsigned char key[32], const unsigned char nonce[12],
                           const unsigned char *pt, size_t n, unsigned char *out_ct, unsigned char tag[16]) {
    aes256 a; aes256_init(&a, key);
    unsigned char h[16] = {0}, j0[16];
    aes_encrypt_block(&a, h, h);
    memcpy(j0, nonce, 12); j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
    unsigned char ctr[16]; memcpy(ctr, j0, 16);
    gctr(&a, ctr, pt, n, out_ct);
    gcm_tag(&a, h, j0, out_ct, n, tag);
}

/* Decrypt and verify. Returns 0 if tag matches. */
static int aesgcm_decrypt(const unsigned char key[32], const unsigned char nonce[12],
                          const unsigned char *ct, size_t n, const unsigned char tag[16], unsigned char *out_pt) {
    aes256 a; aes256_init(&a, key);
    unsigned char h[16] = {0}, j0[16], t[16];
    aes_encrypt_block(&a, h, h);
    memcpy(j0, nonce, 12); j0[12] = 0; j0[13] = 0; j0[14] = 0; j0[15] = 1;
    gcm_tag(&a, h, j0, ct, n, t);
    unsigned char diff = 0;
    for (int i = 0; i < 16; i++) diff |= t[i] ^ tag[i];
    if (diff) return -1;
    unsigned char ctr[16]; memcpy(ctr, j0, 16);
    gctr(&a, ctr, ct, n, out_pt);
    return 0;
}

/* ======================================================================
 * RSA (back end specific)
 * ==================================================================== */
#if SM_APPLE
typedef struct { SecKeyRef priv; SecKeyRef pub; } rsakey;
#else
typedef struct { EVP_PKEY *pkey; } rsakey;
#endif

/* DER helpers for wrapping/unwrapping PKCS#1 <-> PKCS#8 / SPKI */
static size_t der_len(buf *b, size_t n) {
    if (n < 0x80) { unsigned char c = (unsigned char)n; buf_add(b, &c, 1); }
    else if (n < 0x100) { unsigned char c[2] = {0x81, (unsigned char)n}; buf_add(b, c, 2); }
    else if (n < 0x10000) { unsigned char c[3] = {0x82, (unsigned char)(n >> 8), (unsigned char)n}; buf_add(b, c, 3); }
    else { unsigned char c[4] = {0x83, (unsigned char)(n >> 16), (unsigned char)(n >> 8), (unsigned char)n}; buf_add(b, c, 4); }
    return 0;
}
static const unsigned char ALG_RSA[] = { /* SEQUENCE { OID 1.2.840.113549.1.1.1, NULL } */
    0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00 };

static unsigned char *pkcs1_to_pkcs8(const unsigned char *p1, size_t n, size_t *outn) {
    buf inner = {0};
    unsigned char ver[3] = {0x02, 0x01, 0x00}, oct = 0x04;
    buf_add(&inner, ver, 3);
    buf_add(&inner, ALG_RSA, sizeof ALG_RSA);
    buf_add(&inner, &oct, 1); der_len(&inner, n); buf_add(&inner, p1, n);
    buf out = {0};
    unsigned char seq = 0x30;
    buf_add(&out, &seq, 1); der_len(&out, inner.n); buf_add(&out, inner.d, inner.n);
    buf_free(&inner);
    *outn = out.n;
    return out.d;
}

static unsigned char *pkcs1_to_spki(const unsigned char *p1, size_t n, size_t *outn) {
    buf inner = {0};
    unsigned char bits = 0x03, z = 0x00, seq = 0x30;
    buf_add(&inner, ALG_RSA, sizeof ALG_RSA);
    buf_add(&inner, &bits, 1); der_len(&inner, n + 1); buf_add(&inner, &z, 1); buf_add(&inner, p1, n);
    buf out = {0};
    buf_add(&out, &seq, 1); der_len(&out, inner.n); buf_add(&out, inner.d, inner.n);
    buf_free(&inner);
    *outn = out.n;
    return out.d;
}

/* read DER tag+length at *pos; returns content length, advances *pos */
static long der_read(const unsigned char *d, size_t n, size_t *pos, int *tag) {
    if (*pos >= n) return -1;
    *tag = d[(*pos)++];
    if (*pos >= n) return -1;
    int l = d[(*pos)++];
    long len;
    if (l < 0x80) len = l;
    else {
        int k = l & 0x7f;
        if (k == 0 || k > 4 || *pos + (size_t)k > n) return -1;
        len = 0;
        for (int i = 0; i < k; i++) len = (len << 8) | d[(*pos)++];
    }
    if (*pos + (size_t)len > n) return -1;
    return len;
}

/* PKCS#8 DER -> PKCS#1 private key bytes (pointer inside d) */
static const unsigned char *pkcs8_to_pkcs1(const unsigned char *d, size_t n, size_t *outn) {
    size_t pos = 0; int tag;
    long l = der_read(d, n, &pos, &tag);
    if (l < 0 || tag != 0x30) return NULL;
    l = der_read(d, n, &pos, &tag); if (l < 0 || tag != 0x02) return NULL; pos += (size_t)l;  /* version */
    l = der_read(d, n, &pos, &tag); if (l < 0 || tag != 0x30) return NULL; pos += (size_t)l;  /* alg */
    l = der_read(d, n, &pos, &tag); if (l < 0 || tag != 0x04) return NULL;
    *outn = (size_t)l;
    return d + pos;
}

/* SPKI DER -> PKCS#1 public key bytes (pointer inside d) */
static const unsigned char *spki_to_pkcs1(const unsigned char *d, size_t n, size_t *outn) {
    size_t pos = 0; int tag;
    long l = der_read(d, n, &pos, &tag);
    if (l < 0 || tag != 0x30) return NULL;
    l = der_read(d, n, &pos, &tag); if (l < 0 || tag != 0x30) return NULL; pos += (size_t)l;
    l = der_read(d, n, &pos, &tag); if (l < 0 || tag != 0x03 || l < 1) return NULL;
    *outn = (size_t)l - 1;
    return d + pos + 1;
}

/* ---- PEM ---- */
static char *pem_encode(const char *label, const unsigned char *d, size_t n) {
    char *b64 = b64_encode(d, n);
    if (!b64) return NULL;
    buf b = {0};
    buf_fmt(&b, "-----BEGIN %s-----\n", label);
    size_t len = strlen(b64);
    for (size_t i = 0; i < len; i += 64) {
        size_t k = len - i < 64 ? len - i : 64;
        buf_add(&b, b64 + i, k);
        buf_str(&b, "\n");
    }
    buf_fmt(&b, "-----END %s-----\n", label);
    free(b64);
    return (char *)b.d;
}

static unsigned char *pem_decode(const char *pem, size_t *outn) {
    const char *s = strstr(pem, "-----BEGIN");
    if (!s) return NULL;
    s = strstr(s + 10, "-----");
    if (!s) return NULL;
    s += 5;
    const char *e = strstr(s, "-----END");
    if (!e) return NULL;
    size_t n = (size_t)(e - s);
    char *body = malloc(n + 1);
    if (!body) return NULL;
    size_t k = 0;
    for (size_t i = 0; i < n; i++) if (!isspace((unsigned char)s[i])) body[k++] = s[i];
    body[k] = 0;
    unsigned char *out = b64_decode(body, outn);
    free(body);
    return out;
}

#if SM_APPLE
static void rsa_free(rsakey *k) {
    if (k->priv) CFRelease(k->priv);
    if (k->pub) CFRelease(k->pub);
    k->priv = k->pub = NULL;
}

static int rsa_generate(rsakey *k, char **priv_pem, char **pub_b64, char err[256]) {
    int rc = SM_ERR_CRYPTO;
    CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(NULL, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    int bits = 4096;
    CFNumberRef nbits = CFNumberCreate(NULL, kCFNumberIntType, &bits);
    CFDictionarySetValue(attrs, kSecAttrKeyType, kSecAttrKeyTypeRSA);
    CFDictionarySetValue(attrs, kSecAttrKeySizeInBits, nbits);
    CFErrorRef e = NULL;
    SecKeyRef priv = SecKeyCreateRandomKey(attrs, &e);
    CFRelease(nbits); CFRelease(attrs);
    if (!priv) { snprintf(err, 256, "RSA key generation failed"); if (e) CFRelease(e); return rc; }
    SecKeyRef pub = SecKeyCopyPublicKey(priv);
    CFDataRef p1priv = SecKeyCopyExternalRepresentation(priv, &e);
    CFDataRef p1pub = pub ? SecKeyCopyExternalRepresentation(pub, &e) : NULL;
    if (!p1priv || !p1pub) { snprintf(err, 256, "cannot export RSA key"); goto out; }
    size_t n8;
    unsigned char *p8 = pkcs1_to_pkcs8(CFDataGetBytePtr(p1priv), (size_t)CFDataGetLength(p1priv), &n8);
    size_t nspki;
    unsigned char *spki = pkcs1_to_spki(CFDataGetBytePtr(p1pub), (size_t)CFDataGetLength(p1pub), &nspki);
    *priv_pem = pem_encode("PRIVATE KEY", p8, n8);
    *pub_b64 = b64_encode(spki, nspki);
    free(p8); free(spki);
    k->priv = priv; k->pub = pub;
    priv = NULL; pub = NULL;
    rc = 0;
out:
    if (p1priv) CFRelease(p1priv);
    if (p1pub) CFRelease(p1pub);
    if (priv) CFRelease(priv);
    if (pub) CFRelease(pub);
    if (e) CFRelease(e);
    return rc;
}

static SecKeyRef seckey_from(const unsigned char *pkcs1, size_t n, int private_key) {
    CFDataRef data = CFDataCreate(NULL, pkcs1, (CFIndex)n);
    CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(NULL, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(attrs, kSecAttrKeyType, kSecAttrKeyTypeRSA);
    CFDictionarySetValue(attrs, kSecAttrKeyClass, private_key ? kSecAttrKeyClassPrivate : kSecAttrKeyClassPublic);
    CFErrorRef e = NULL;
    SecKeyRef key = SecKeyCreateWithData(data, attrs, &e);
    if (e) CFRelease(e);
    CFRelease(attrs); CFRelease(data);
    return key;
}

static int rsa_load_priv(rsakey *k, const char *pem, char err[256]) {
    size_t n;
    unsigned char *der = pem_decode(pem, &n);
    if (!der) { snprintf(err, 256, "private key is not PEM"); return SM_ERR_IDENTITY; }
    size_t n1;
    const unsigned char *p1 = pkcs8_to_pkcs1(der, n, &n1);
    if (!p1) { /* maybe stored as bare PKCS#1 */
        p1 = der; n1 = n;
    }
    k->priv = seckey_from(p1, n1, 1);
    free(der);
    if (!k->priv) { snprintf(err, 256, "cannot import private key"); return SM_ERR_IDENTITY; }
    k->pub = SecKeyCopyPublicKey(k->priv);
    return 0;
}

static int rsa_oaep_decrypt(rsakey *k, const unsigned char *in, size_t n, unsigned char **out, size_t *outn) {
    CFDataRef d = CFDataCreate(NULL, in, (CFIndex)n);
    CFErrorRef e = NULL;
    CFDataRef p = SecKeyCreateDecryptedData(k->priv, kSecKeyAlgorithmRSAEncryptionOAEPSHA256, d, &e);
    CFRelease(d);
    if (e) CFRelease(e);
    if (!p) return -1;
    *outn = (size_t)CFDataGetLength(p);
    *out = malloc(*outn);
    memcpy(*out, CFDataGetBytePtr(p), *outn);
    CFRelease(p);
    return 0;
}

static int rsa_oaep_encrypt_spki(const char *pub_b64, const unsigned char *in, size_t n, unsigned char **out, size_t *outn) {
    size_t dn;
    unsigned char *der = b64_decode(pub_b64, &dn);
    if (!der) return -1;
    size_t n1;
    const unsigned char *p1 = spki_to_pkcs1(der, dn, &n1);
    SecKeyRef key = p1 ? seckey_from(p1, n1, 0) : NULL;
    free(der);
    if (!key) return -1;
    CFDataRef d = CFDataCreate(NULL, in, (CFIndex)n);
    CFErrorRef e = NULL;
    CFDataRef c = SecKeyCreateEncryptedData(key, kSecKeyAlgorithmRSAEncryptionOAEPSHA256, d, &e);
    CFRelease(d); CFRelease(key);
    if (e) CFRelease(e);
    if (!c) return -1;
    *outn = (size_t)CFDataGetLength(c);
    *out = malloc(*outn);
    memcpy(*out, CFDataGetBytePtr(c), *outn);
    CFRelease(c);
    return 0;
}
#else
static void rsa_free(rsakey *k) { if (k->pkey) EVP_PKEY_free(k->pkey); k->pkey = NULL; }

static int rsa_generate(rsakey *k, char **priv_pem, char **pub_b64, char err[256]) {
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new_id(EVP_PKEY_RSA, NULL);
    EVP_PKEY *pkey = NULL;
    if (!ctx || EVP_PKEY_keygen_init(ctx) <= 0 || EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, 4096) <= 0 ||
        EVP_PKEY_keygen(ctx, &pkey) <= 0) {
        snprintf(err, 256, "RSA key generation failed");
        if (ctx) EVP_PKEY_CTX_free(ctx);
        return SM_ERR_CRYPTO;
    }
    EVP_PKEY_CTX_free(ctx);
    BIO *b = BIO_new(BIO_s_mem());
    PEM_write_bio_PKCS8PrivateKey(b, pkey, NULL, NULL, 0, NULL, NULL);
    BUF_MEM *m;
    BIO_get_mem_ptr(b, &m);
    *priv_pem = malloc(m->length + 1);
    memcpy(*priv_pem, m->data, m->length);
    (*priv_pem)[m->length] = 0;
    BIO_free(b);
    int n = i2d_PUBKEY(pkey, NULL);
    unsigned char *spki = malloc((size_t)n), *p = spki;
    i2d_PUBKEY(pkey, &p);
    *pub_b64 = b64_encode(spki, (size_t)n);
    free(spki);
    k->pkey = pkey;
    return 0;
}

static int rsa_load_priv(rsakey *k, const char *pem, char err[256]) {
    BIO *b = BIO_new_mem_buf(pem, -1);
    k->pkey = PEM_read_bio_PrivateKey(b, NULL, NULL, NULL);
    BIO_free(b);
    if (!k->pkey) { snprintf(err, 256, "cannot import private key"); return SM_ERR_IDENTITY; }
    return 0;
}

static int rsa_oaep_decrypt(rsakey *k, const unsigned char *in, size_t n, unsigned char **out, size_t *outn) {
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(k->pkey, NULL);
    int rc = -1;
    if (ctx && EVP_PKEY_decrypt_init(ctx) > 0 &&
        EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_OAEP_PADDING) > 0 &&
        EVP_PKEY_CTX_set_rsa_oaep_md(ctx, EVP_sha256()) > 0 &&
        EVP_PKEY_CTX_set_rsa_mgf1_md(ctx, EVP_sha256()) > 0 &&
        EVP_PKEY_decrypt(ctx, NULL, outn, in, n) > 0) {
        *out = malloc(*outn);
        if (EVP_PKEY_decrypt(ctx, *out, outn, in, n) > 0) rc = 0;
    }
    if (ctx) EVP_PKEY_CTX_free(ctx);
    return rc;
}

static int rsa_oaep_encrypt_spki(const char *pub_b64, const unsigned char *in, size_t n, unsigned char **out, size_t *outn) {
    size_t dn;
    unsigned char *der = b64_decode(pub_b64, &dn);
    if (!der) return -1;
    const unsigned char *p = der;
    EVP_PKEY *key = d2i_PUBKEY(NULL, &p, (long)dn);
    free(der);
    if (!key) return -1;
    EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(key, NULL);
    int rc = -1;
    if (ctx && EVP_PKEY_encrypt_init(ctx) > 0 &&
        EVP_PKEY_CTX_set_rsa_padding(ctx, RSA_PKCS1_OAEP_PADDING) > 0 &&
        EVP_PKEY_CTX_set_rsa_oaep_md(ctx, EVP_sha256()) > 0 &&
        EVP_PKEY_CTX_set_rsa_mgf1_md(ctx, EVP_sha256()) > 0 &&
        EVP_PKEY_encrypt(ctx, NULL, outn, in, n) > 0) {
        *out = malloc(*outn);
        if (EVP_PKEY_encrypt(ctx, *out, outn, in, n) > 0) rc = 0;
    }
    if (ctx) EVP_PKEY_CTX_free(ctx);
    EVP_PKEY_free(key);
    return rc;
}
#endif

/* ======================================================================
 * HTTP client (plain http)
 * ==================================================================== */
typedef struct {
    int status;
    unsigned char *body;
    size_t body_len;
} http_resp;


/* True once headers and the full Content-Length body are in the buffer.
   Chunked replies are left until the connection closes, since the end marker
   is not checked here. */
static int http_response_complete(const buf *in) {
    if (!in->d || in->n < 4) return 0;
    char *hdr_end = strstr((char *)in->d, "\r\n\r\n");
    if (!hdr_end) return 0;
    size_t hlen = (size_t)(hdr_end - (char *)in->d) + 4;
    long clen = -1;
    int chunked = 0;
    char *hdrs = strndup((char *)in->d, hlen);
    if (!hdrs) return 0;
    for (char *line = hdrs; line && *line;) {
        char *nl = strstr(line, "\r\n");
        if (nl) *nl = 0;
        if (!strncasecmp(line, "Transfer-Encoding:", 18) && strcasestr(line, "chunked")) chunked = 1;
        if (!strncasecmp(line, "Content-Length:", 15)) clen = atol(line + 15);
        line = nl ? nl + 2 : NULL;
    }
    free(hdrs);
    if (chunked || clen < 0) return 0;
    return in->n >= hlen + (size_t)clen;
}

/* connect() with a time limit. A plain blocking connect waits for the kernel timeout
   (net.inet.tcp.keepinit, 75 s) when the SYN gets no answer, so one unreachable relay
   stalled the long poll, and the sends queued behind it, for more than a minute. */
static int connect_bounded(int fd, const struct sockaddr *addr, socklen_t len, double seconds) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return connect(fd, addr, len);
    int rc = connect(fd, addr, len);
    if (rc != 0 && errno == EINPROGRESS) {
        struct pollfd p; p.fd = fd; p.events = POLLOUT; p.revents = 0;
        int pr;
        do { pr = poll(&p, 1, (int)(seconds * 1000)); } while (pr < 0 && errno == EINTR);
        if (pr > 0) {
            int err = 0; socklen_t el = sizeof err;
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) == 0 && err == 0) rc = 0;
            else { errno = err ? err : ECONNREFUSED; rc = -1; }
        } else {
            errno = pr == 0 ? ETIMEDOUT : errno;
            rc = -1;
        }
    }
    int saved = errno;
    fcntl(fd, F_SETFL, flags);
    errno = saved;
    return rc;
}

static int http_request(const char *base, const char *method, const char *path,
                        const char *ctype, const unsigned char *body, size_t body_len,
                        double timeout_s, http_resp *resp, char err[256]) {
    memset(resp, 0, sizeof *resp);
    char host[256] = {0}, port[16] = "80";
    const char *h = base;
    if (!strncmp(h, "http://", 7)) h += 7;
    else if (!strncmp(h, "https://", 8)) { snprintf(err, 256, "https relay is not supported"); return SM_ERR_NETWORK; }
    size_t i = 0;
    while (h[i] && h[i] != ':' && h[i] != '/' && i < sizeof host - 1) { host[i] = h[i]; i++; }
    host[i] = 0;
    if (h[i] == ':') {
        size_t j = 0; i++;
        while (h[i] && h[i] != '/' && j < sizeof port - 1) port[j++] = h[i++];
        port[j] = 0;
    }
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_family = AF_UNSPEC;
    int gai = getaddrinfo(host, port, &hints, &res);
    if (gai) { snprintf(err, 256, "cannot resolve %s: %s", host, gai_strerror(gai)); return SM_ERR_NETWORK; }
    int fd = -1;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) continue;
        if (connect_bounded(fd, ai->ai_addr, ai->ai_addrlen, 8.0) == 0) break;
        close(fd); fd = -1;
    }
    freeaddrinfo(res);
    if (fd < 0) { snprintf(err, 256, "cannot connect to %s:%s", host, port); return SM_ERR_NETWORK; }
#ifdef SO_NOSIGPIPE
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
    struct timeval tv;
    tv.tv_sec = (time_t)timeout_s;
    tv.tv_usec = (suseconds_t)((timeout_s - (double)tv.tv_sec) * 1e6);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);

    buf req = {0};
    buf_fmt(&req, "%s %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: shortmessage-c/%s\r\nAccept: */*\r\nConnection: close\r\n",
            method, path, host, SM_VERSION);
    if (body) {
        buf_fmt(&req, "Content-Type: %s\r\nContent-Length: %zu\r\n", ctype, body_len);
    }
    buf_str(&req, "\r\n");
    if (body) buf_add(&req, body, body_len);

    size_t sent = 0;
    while (sent < req.n) {
#ifdef MSG_NOSIGNAL
        ssize_t w = send(fd, req.d + sent, req.n - sent, MSG_NOSIGNAL);
#else
        ssize_t w = send(fd, req.d + sent, req.n - sent, 0);
#endif
        if (w <= 0) { snprintf(err, 256, "send failed: %s", strerror(errno)); buf_free(&req); close(fd); return SM_ERR_NETWORK; }
        sent += (size_t)w;
    }
    buf_free(&req);

    buf in = {0};
    unsigned char tmp[16384];
    for (;;) {
        ssize_t r = recv(fd, tmp, sizeof tmp, 0);
        if (r > 0) {
            if (buf_add(&in, tmp, (size_t)r)) { buf_free(&in); close(fd); return SM_ERR_NOMEM; }
            /* Stop as soon as the body is complete. Waiting for the peer to close
               can add seconds after the reply has already arrived. */
            if (http_response_complete(&in)) break;
            continue;
        }
        if (r == 0) break;
        if (errno == EINTR) continue;
        if (http_response_complete(&in)) break;
        snprintf(err, 256, "receive failed: %s", strerror(errno));
        buf_free(&in); close(fd);
        return SM_ERR_NETWORK;
    }
    close(fd);
    if (!in.d) { snprintf(err, 256, "empty reply from relay"); return SM_ERR_NETWORK; }

    char *hdr_end = strstr((char *)in.d, "\r\n\r\n");
    if (strncmp((char *)in.d, "HTTP/", 5) || !hdr_end) {
        snprintf(err, 256, "bad HTTP reply"); buf_free(&in); return SM_ERR_NETWORK;
    }
    resp->status = atoi((char *)in.d + 9);
    size_t hlen = (size_t)(hdr_end - (char *)in.d) + 4;
    int chunked = 0;
    long clen = -1;
    {
        char *hdrs = strndup((char *)in.d, hlen);
        for (char *line = hdrs; line && *line;) {
            char *nl = strstr(line, "\r\n");
            if (nl) *nl = 0;
            if (!strncasecmp(line, "Transfer-Encoding:", 18) && strcasestr(line, "chunked")) chunked = 1;
            if (!strncasecmp(line, "Content-Length:", 15)) clen = atol(line + 15);
            line = nl ? nl + 2 : NULL;
        }
        free(hdrs);
    }
    buf out = {0};
    if (chunked) {
        size_t p = hlen;
        for (;;) {
            char *line_end = strstr((char *)in.d + p, "\r\n");
            if (!line_end) break;
            long sz = strtol((char *)in.d + p, NULL, 16);
            p = (size_t)(line_end - (char *)in.d) + 2;
            if (sz <= 0) break;
            if (p + (size_t)sz > in.n) sz = (long)(in.n - p);
            buf_add(&out, in.d + p, (size_t)sz);
            p += (size_t)sz + 2;
        }
    } else {
        size_t avail = in.n - hlen;
        size_t take = (clen >= 0 && (size_t)clen <= avail) ? (size_t)clen : avail;
        buf_add(&out, in.d + hlen, take);
    }
    buf_free(&in);
    if (!out.d) { out.d = calloc(1, 1); }
    resp->body = out.d;
    resp->body_len = out.n;
    return 0;
}

/* ======================================================================
 * files
 * ==================================================================== */
static char *read_file(const char *path, size_t *n) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    buf b = {0};
    char tmp[8192];
    size_t r;
    while ((r = fread(tmp, 1, sizeof tmp, f)) > 0) buf_add(&b, tmp, r);
    fclose(f);
    if (!b.d) b.d = calloc(1, 1);
    if (n) *n = b.n;
    return (char *)b.d;
}

static int write_file_atomic(const char *path, const void *d, size_t n, int private_mode) {
    char tmp[4096];
    snprintf(tmp, sizeof tmp, "%s.tmp", path);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC, private_mode ? 0600 : 0644);
    if (fd < 0) return -1;
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, (const char *)d + off, n - off);
        if (w <= 0) { close(fd); unlink(tmp); return -1; }
        off += (size_t)w;
    }
    close(fd);
    if (rename(tmp, path)) { unlink(tmp); return -1; }
    return 0;
}

static int is_dir(const char *p) { struct stat st; return stat(p, &st) == 0 && S_ISDIR(st.st_mode); }
static int exists(const char *p) { struct stat st; return stat(p, &st) == 0; }

static int mkdirs(const char *path) {
    char tmp[4096];
    snprintf(tmp, sizeof tmp, "%s", path);
    size_t len = strlen(tmp);
    if (len && tmp[len - 1] == '/') tmp[len - 1] = 0;
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, 0700) && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(tmp, 0700) && errno != EEXIST) return -1;
    return 0;
}

static char *expand_path(const char *p) {
    if (p[0] == '~' && (p[1] == '/' || p[1] == 0)) {
        const char *home = getenv("HOME");
        if (home) {
            char *o = malloc(strlen(home) + strlen(p) + 1);
            sprintf(o, "%s%s", home, p + 1);
            return o;
        }
    }
    return strdup(p);
}

static char *path_join(const char *a, const char *b) {
    char *o = malloc(strlen(a) + strlen(b) + 2);
    sprintf(o, "%s/%s", a, b);
    return o;
}

/* ======================================================================
 * client
 * ==================================================================== */
struct sm_client {
    char *dir;
    char *id_path;
    char *state_path;
    char *relay;
    char *name;
    char *md5;
    char *pub;
    rsakey key;
    pthread_mutex_t lock;
    char err[256];
};

static int seterr(sm_client *c, int code, const char *fmt, ...) {
    if (c) {
        va_list ap; va_start(ap, fmt);
        vsnprintf(c->err, sizeof c->err, fmt, ap);
        va_end(ap);
    }
    return code;
}

static int state_load(sm_client *c, jval **out) {
    size_t n;
    char *txt = read_file(c->state_path, &n);
    jval *s = txt ? jparse(txt) : NULL;
    free(txt);
    if (!s || s->type != J_OBJ) { jfree(s); s = jnew(J_OBJ); }
    *out = s;
    return 0;
}

/* serialise state preserving unknown keys; contacts/groups/seen kept as parsed */
static void jdump(buf *b, const jval *v);

static void jdump(buf *b, const jval *v) {
    switch (v->type) {
        case J_NULL: buf_str(b, "null"); break;
        case J_BOOL: buf_str(b, v->boolean ? "true" : "false"); break;
        case J_NUM: {
            if (v->num == floor(v->num) && fabs(v->num) < 1e15) buf_fmt(b, "%lld", (long long)v->num);
            else buf_fmt(b, "%.17g", v->num);
            break;
        }
        case J_STR: jquote(b, v->str); break;
        case J_ARR:
            buf_str(b, "[");
            for (size_t i = 0; i < v->count; i++) { if (i) buf_str(b, ", "); jdump(b, v->items[i]); }
            buf_str(b, "]");
            break;
        case J_OBJ:
            buf_str(b, "{");
            for (size_t i = 0; i < v->count; i++) {
                if (i) buf_str(b, ", ");
                jquote(b, v->keys[i]); buf_str(b, ": ");
                jdump(b, v->items[i]);
            }
            buf_str(b, "}");
            break;
    }
}

static jval *obj_ensure(jval *o, const char *key, int type) {
    jval *v = jget(o, key);
    if (v && v->type == type) return v;
    if (v) { /* wrong type: replace in place */
        jval *nv = jnew(type);
        for (size_t i = 0; i < o->count; i++)
            if (o->items[i] == v) { jfree(v); o->items[i] = nv; }
        return nv;
    }
    jval *nv = jnew(type);
    jappend(o, strdup(key), nv);
    return nv;
}

static void obj_set(jval *o, const char *key, jval *val) {
    for (size_t i = 0; i < o->count; i++) {
        if (!strcmp(o->keys[i], key)) { jfree(o->items[i]); o->items[i] = val; return; }
    }
    jappend(o, strdup(key), val);
}

static jval *jstr_new(const char *s) { jval *v = jnew(J_STR); v->str = strdup(s ? s : ""); return v; }

static int state_save(sm_client *c, jval *s) {
    buf b = {0};
    jdump(&b, s);
    int rc = write_file_atomic(c->state_path, b.d, b.n, 0);
    buf_free(&b);
    return rc;
}

static int md5_matches(const char *pub_b64, const char *md5) {
    if (!pub_b64 || !md5) return 0;
    size_t n;
    unsigned char *der = b64_decode(pub_b64, &n);
    if (!der) return 0;
    char hex[33];
    md5_hex(der, n, hex);
    free(der);
    return strcasecmp(hex, md5) == 0;
}

static void mailbox_path(const char *md5, char out[64]) {
    char in[64];
    snprintf(in, sizeof in, "mb:%s", md5);
    char hex[65];
    sha256_hex((const unsigned char *)in, strlen(in), hex);
    snprintf(out, 64, "/d/%.16s/%.12s.bin", hex, hex + 16);
}

static void random_blob_path(char out[64]) {
    unsigned char r[16];
    rnd_bytes(r, 16);
    char h1[65];
    sha256_hex(r, 16, h1);
    unsigned char u[6];
    rnd_bytes(u, 6);
    snprintf(out, 64, "/d/%.16s/%02x%02x%02x%02x%02x%02x.bin", h1, u[0], u[1], u[2], u[3], u[4], u[5]);
}

static char *uuid_hex(void) {
    unsigned char u[16];
    rnd_bytes(u, 16);
    u[6] = (unsigned char)((u[6] & 0x0f) | 0x40);
    u[8] = (unsigned char)((u[8] & 0x3f) | 0x80);
    char *o = malloc(33);
    for (int i = 0; i < 16; i++) sprintf(o + 2 * i, "%02x", u[i]);
    return o;
}

static int client_from_identity(const char *dir, const char *id_path, sm_client **out) {
    size_t n;
    char *txt = read_file(id_path, &n);
    if (!txt) return SM_ERR_IDENTITY;
    jval *id = jparse(txt);
    free(txt);
    if (!id) return SM_ERR_IDENTITY;
    const char *md5 = jstr(id, "md5"), *pub = jstr(id, "pub"), *pem = jstr(id, "priv_pem"), *name = jstr(id, "name");
    if (!md5 || !pub || !pem) { jfree(id); return SM_ERR_IDENTITY; }
    sm_client *c = calloc(1, sizeof *c);
    c->dir = strdup(dir);
    c->id_path = strdup(id_path);
    c->state_path = path_join(dir, "state.json");
    c->relay = strdup(SM_DEFAULT_RELAY);
    c->name = strdup(name ? name : "");
    c->md5 = strdup(md5);
    c->pub = strdup(pub);
    pthread_mutex_init(&c->lock, NULL);
    int rc = rsa_load_priv(&c->key, pem, c->err);
    jfree(id);
    if (rc) { sm_close(c); return rc; }
    *out = c;
    return 0;
}

static void resolve_identity_path(const char *path, char **dir, char **id_path) {
    char *p = expand_path(path);
    size_t l = strlen(p);
    while (l > 1 && p[l - 1] == '/') p[--l] = 0;
    if (is_dir(p) || !exists(p)) {
        *dir = p;
        *id_path = path_join(p, "identity.json");
    } else {
        *id_path = p;
        char *slash = strrchr(p, '/');
        *dir = slash ? strndup(p, slash == p ? 1 : (size_t)(slash - p)) : strdup(".");
    }
}

int sm_load(const char *path, sm_client **out) {
    if (!path || !out) return SM_ERR_ARG;
    *out = NULL;
    char *dir, *idp;
    resolve_identity_path(path, &dir, &idp);
    int rc = client_from_identity(dir, idp, out);
    free(dir); free(idp);
    return rc;
}

int sm_register(const char *identity_dir, const char *name, int reuse, sm_client **out, int *created) {
    if (!identity_dir || !name || !out) return SM_ERR_ARG;
    *out = NULL;
    if (created) *created = 0;
    char *dir = expand_path(identity_dir);
    char *idp = path_join(dir, "identity.json");
    int rc;
    if (exists(idp)) {
        free(dir); free(idp);
        if (!reuse) return SM_ERR_EXISTS;
        return sm_load(identity_dir, out);
    }
    rsakey key = {0};
    char *pem = NULL, *pub = NULL, err[256] = "";
    rc = rsa_generate(&key, &pem, &pub, err);
    if (rc) { free(dir); free(idp); return rc; }
    size_t dn;
    unsigned char *der = b64_decode(pub, &dn);
    char md5[33];
    md5_hex(der, dn, md5);
    free(der);
    buf b = {0};
    buf_str(&b, "{\"name\": "); jquote(&b, name);
    buf_str(&b, ", \"md5\": "); jquote(&b, md5);
    buf_str(&b, ", \"pub\": "); jquote(&b, pub);
    buf_str(&b, ", \"priv_pem\": "); jquote(&b, pem);
    buf_str(&b, "}");
    if (mkdirs(dir) || write_file_atomic(idp, b.d, b.n, 1)) rc = SM_ERR_IO;
    buf_free(&b);
    rsa_free(&key);
    free(pem); free(pub);
    if (!rc) {
        rc = client_from_identity(dir, idp, out);
        if (!rc && created) *created = 1;
    }
    free(dir); free(idp);
    return rc;
}

int sm_open(const char *path, const char *name, sm_client **out, int *created) {
    if (!path || !out) return SM_ERR_ARG;
    char *dir, *idp;
    resolve_identity_path(path, &dir, &idp);
    int have = exists(idp);
    free(dir); free(idp);
    if (created) *created = 0;
    if (have) return sm_load(path, out);
    if (!name) return SM_ERR_IDENTITY;
    return sm_register(path, name, 1, out, created);
}

void sm_close(sm_client *c) {
    if (!c) return;
    rsa_free(&c->key);
    pthread_mutex_destroy(&c->lock);
    free(c->dir); free(c->id_path); free(c->state_path); free(c->relay);
    free(c->name); free(c->md5); free(c->pub);
    free(c);
}

int sm_set_relay(sm_client *c, const char *base_url) {
    if (!c || !base_url) return SM_ERR_ARG;
    free(c->relay);
    c->relay = strdup(base_url);
    size_t l = strlen(c->relay);
    while (l && c->relay[l - 1] == '/') c->relay[--l] = 0;
    return 0;
}

const char *sm_name(const sm_client *c) { return c ? c->name : NULL; }
const char *sm_md5(const sm_client *c) { return c ? c->md5 : NULL; }
const char *sm_pub(const sm_client *c) { return c ? c->pub : NULL; }
const char *sm_identity_dir(const sm_client *c) { return c ? c->dir : NULL; }
const char *sm_last_error(const sm_client *c) { return c ? c->err : ""; }

/* ---- QR ---- */
int sm_qr_payload(sm_client *c, char **out) {
    if (!c || !out) return SM_ERR_ARG;
    buf b = {0};
    buf_str(&b, "{\"share\":\"contact\",\"v\":1,\"contact\":{\"name\":");
    jquote(&b, c->name);
    buf_str(&b, ",\"md5\":");
    jquote(&b, c->md5);
    buf_str(&b, ",\"pub\":");
    jquote(&b, c->pub);
    buf_str(&b, "}}");
    *out = (char *)b.d;
    return 0;
}

static uint32_t crc_table[256];
static void crc_init(void) {
    for (uint32_t n = 0; n < 256; n++) {
        uint32_t c = n;
        for (int k = 0; k < 8; k++) c = (c & 1) ? 0xedb88320u ^ (c >> 1) : c >> 1;
        crc_table[n] = c;
    }
}
static uint32_t crc32_calc(uint32_t crc, const unsigned char *d, size_t n) {
    static int init = 0;
    if (!init) { crc_init(); init = 1; }
    crc ^= 0xffffffffu;
    for (size_t i = 0; i < n; i++) crc = crc_table[(crc ^ d[i]) & 0xff] ^ (crc >> 8);
    return crc ^ 0xffffffffu;
}
static void put32(buf *b, uint32_t v) {
    unsigned char t[4] = { (unsigned char)(v >> 24), (unsigned char)(v >> 16), (unsigned char)(v >> 8), (unsigned char)v };
    buf_add(b, t, 4);
}
static void png_chunk(buf *b, const char *type, const unsigned char *d, size_t n) {
    put32(b, (uint32_t)n);
    size_t start = b->n;
    buf_add(b, type, 4);
    if (n) buf_add(b, d, n);
    put32(b, crc32_calc(0, b->d + start, 4 + n));
}
static uint32_t adler32_calc(const unsigned char *d, size_t n) {
    uint32_t a = 1, s = 0;
    for (size_t i = 0; i < n; i++) { a = (a + d[i]) % 65521; s = (s + a) % 65521; }
    return (s << 16) | a;
}

int sm_qr_png_bytes(sm_client *c, unsigned char **out, size_t *len) {
    if (!c || !out || !len) return SM_ERR_ARG;
    char *payload = NULL;
    sm_qr_payload(c, &payload);
    uint8_t qr[qrcodegen_BUFFER_LEN_MAX], tmp[qrcodegen_BUFFER_LEN_MAX];
    /* byte mode explicitly, like python qrcode does for this JSON */
    size_t plen = strlen(payload);
    struct qrcodegen_Segment seg = qrcodegen_makeBytes((const uint8_t *)payload, plen, tmp);
    int ok = plen <= qrcodegen_BUFFER_LEN_MAX &&
             qrcodegen_encodeSegmentsAdvanced(&seg, 1, qrcodegen_Ecc_LOW, 1, 40, qrcodegen_Mask_AUTO, true, tmp, qr);
    free(payload);
    if (!ok) return seterr(c, SM_ERR_QR, "QR encoding failed");
    int size = qrcodegen_getSize(qr);
    int border = 2, scale = 10;
    int dim = (size + 2 * border) * scale;
    /* raw scanlines: filter byte 0 + 8-bit grayscale pixels */
    size_t stride = 1 + (size_t)dim;
    size_t raw_n = stride * (size_t)dim;
    unsigned char *raw = malloc(raw_n);
    if (!raw) return SM_ERR_NOMEM;
    for (int y = 0; y < dim; y++) {
        unsigned char *row = raw + (size_t)y * stride;
        row[0] = 0;
        int my = y / scale - border;
        for (int x = 0; x < dim; x++) {
            int mx = x / scale - border;
            int dark = mx >= 0 && my >= 0 && mx < size && my < size && qrcodegen_getModule(qr, mx, my);
            row[1 + x] = dark ? 0 : 255;
        }
    }
    buf z = {0};
    unsigned char zh[2] = {0x78, 0x01};
    buf_add(&z, zh, 2);
    size_t off = 0;
    do {
        size_t k = raw_n - off > 65535 ? 65535 : raw_n - off;
        unsigned char bh = (off + k >= raw_n) ? 1 : 0;
        unsigned char hd[5] = { bh, (unsigned char)(k & 0xff), (unsigned char)(k >> 8),
                                (unsigned char)(~k & 0xff), (unsigned char)((~k >> 8) & 0xff) };
        buf_add(&z, hd, 5);
        buf_add(&z, raw + off, k);
        off += k;
    } while (off < raw_n);
    put32(&z, adler32_calc(raw, raw_n));
    free(raw);

    buf png = {0};
    const unsigned char sig[8] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
    buf_add(&png, sig, 8);
    unsigned char ihdr[13];
    ihdr[0] = (unsigned char)(dim >> 24); ihdr[1] = (unsigned char)(dim >> 16); ihdr[2] = (unsigned char)(dim >> 8); ihdr[3] = (unsigned char)dim;
    ihdr[4] = ihdr[0]; ihdr[5] = ihdr[1]; ihdr[6] = ihdr[2]; ihdr[7] = ihdr[3];
    ihdr[8] = 8; ihdr[9] = 0; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
    png_chunk(&png, "IHDR", ihdr, 13);
    png_chunk(&png, "IDAT", z.d, z.n);
    png_chunk(&png, "IEND", NULL, 0);
    buf_free(&z);
    *out = png.d;
    *len = png.n;
    return 0;
}

int sm_qr_png_file(sm_client *c, const char *path) {
    if (!c) return SM_ERR_ARG;
    unsigned char *png = NULL; size_t n = 0;
    int rc = sm_qr_png_bytes(c, &png, &n);
    if (rc) return rc;
    char *p = path ? expand_path(path) : path_join(c->dir, "contact_qr.png");
    rc = write_file_atomic(p, png, n, 0) ? seterr(c, SM_ERR_IO, "cannot write %s", p) : 0;
    free(p); free(png);
    return rc;
}

/* ---- contacts ---- */
static int add_contact_locked(sm_client *c, const char *md5, const char *name, const char *pub) {
    if (!md5 || !pub || !md5_matches(pub, md5))
        return seterr(c, SM_ERR_CONTACT, "contact public key does not match its md5");
    char lower[64];
    snprintf(lower, sizeof lower, "%s", md5);
    for (char *p = lower; *p; p++) *p = (char)tolower((unsigned char)*p);
    jval *s;
    state_load(c, &s);
    jval *contacts = obj_ensure(s, "contacts", J_OBJ);
    jval *entry = jnew(J_OBJ);
    obj_set(entry, "name", jstr_new(name ? name : ""));
    obj_set(entry, "pub", jstr_new(pub));
    obj_set(contacts, lower, entry);
    int rc = state_save(c, s) ? seterr(c, SM_ERR_IO, "cannot write state.json") : 0;
    jfree(s);
    return rc;
}

int sm_add_contact(sm_client *c, const char *md5, const char *name, const char *pub) {
    if (!c) return SM_ERR_ARG;
    pthread_mutex_lock(&c->lock);
    int rc = add_contact_locked(c, md5, name, pub);
    pthread_mutex_unlock(&c->lock);
    return rc;
}

int sm_add_contact_qr(sm_client *c, const char *qr_payload) {
    if (!c || !qr_payload) return SM_ERR_ARG;
    jval *v = jparse(qr_payload);
    if (!v) return seterr(c, SM_ERR_CONTACT, "bad contact QR payload");
    jval *ct = jget(v, "contact");
    if (!ct) ct = v;
    const char *md5 = jstr(ct, "md5"), *name = jstr(ct, "name"), *pub = jstr(ct, "pub");
    int rc = sm_add_contact(c, md5, name, pub);
    jfree(v);
    return rc;
}

int sm_contacts(sm_client *c, sm_contact **out, size_t *count) {
    if (!c || !out || !count) return SM_ERR_ARG;
    pthread_mutex_lock(&c->lock);
    jval *s;
    state_load(c, &s);
    jval *cs = jget(s, "contacts");
    size_t n = (cs && cs->type == J_OBJ) ? cs->count : 0;
    sm_contact *list = calloc(n ? n : 1, sizeof *list);
    for (size_t i = 0; i < n; i++) {
        list[i].md5 = xstrdup(cs->keys[i]);
        list[i].name = xstrdup(jstr(cs->items[i], "name") ? jstr(cs->items[i], "name") : "");
        list[i].pub = xstrdup(jstr(cs->items[i], "pub") ? jstr(cs->items[i], "pub") : "");
    }
    jfree(s);
    pthread_mutex_unlock(&c->lock);
    *out = list; *count = n;
    return 0;
}

void sm_contacts_free(sm_contact *list, size_t count) {
    if (!list) return;
    for (size_t i = 0; i < count; i++) { free(list[i].md5); free(list[i].name); free(list[i].pub); }
    free(list);
}

/* ---- crypto blobs ---- */
static int encrypt_payload(const char *payload_json, const char *recipient_pub, buf *blob_out) {
    unsigned char aes_key[32], nonce[12];
    if (rnd_bytes(aes_key, 32) || rnd_bytes(nonce, 12)) return SM_ERR_CRYPTO;
    size_t n = strlen(payload_json);
    unsigned char *ct = malloc(n + 16), tag[16];
    aesgcm_encrypt(aes_key, nonce, (const unsigned char *)payload_json, n, ct, tag);
    memcpy(ct + n, tag, 16);
    unsigned char *ek = NULL; size_t ekn = 0;
    if (rsa_oaep_encrypt_spki(recipient_pub, aes_key, 32, &ek, &ekn)) { free(ct); return SM_ERR_CRYPTO; }
    char *ekb = b64_encode(ek, ekn), *ivb = b64_encode(nonce, 12), *ctb = b64_encode(ct, n + 16);
    buf_fmt(blob_out, "{\"v\": 1, \"ek\": \"%s\", \"iv\": \"%s\", \"ct\": \"%s\"}", ekb, ivb, ctb);
    free(ek); free(ekb); free(ivb); free(ctb); free(ct);
    return 0;
}

static jval *decrypt_blob(sm_client *c, const unsigned char *blob, size_t n) {
    char *txt = malloc(n + 1);
    memcpy(txt, blob, n); txt[n] = 0;
    jval *o = jparse(txt);
    free(txt);
    if (!o) return NULL;
    const char *ek = jstr(o, "ek"), *iv = jstr(o, "iv"), *ct = jstr(o, "ct");
    jval *res = NULL;
    if (ek && iv && ct) {
        size_t ekn, ivn, ctn;
        unsigned char *ekd = b64_decode(ek, &ekn), *ivd = b64_decode(iv, &ivn), *ctd = b64_decode(ct, &ctn);
        unsigned char *key = NULL; size_t keyn = 0;
        if (ekd && ivd && ctd && ivn == 12 && ctn >= 16 &&
            rsa_oaep_decrypt(&c->key, ekd, ekn, &key, &keyn) == 0 && keyn == 32) {
            size_t ptn = ctn - 16;
            unsigned char *pt = malloc(ptn + 1);
            if (aesgcm_decrypt(key, ivd, ctd, ptn, ctd + ptn, pt) == 0) {
                pt[ptn] = 0;
                res = jparse((char *)pt);
            }
            free(pt);
        }
        free(ekd); free(ivd); free(ctd); free(key);
    }
    jfree(o);
    return res;
}

/* ---- relay ops ---- */
static char *relay_path_url(sm_client *c, const char *path) {
    char *u = malloc(strlen(c->relay) + strlen(path) + 1);
    sprintf(u, "%s%s", c->relay, path);
    return u;
}

static int relay_get_blob(sm_client *c, const char *path, unsigned char **out, size_t *n) {
    char *url = relay_path_url(c, path);
    http_resp r;
    int rc = http_request(c->relay, "GET", url, NULL, NULL, 0, 20, &r, c->err);
    free(url);
    if (rc) return rc;
    if (r.status != 200) { free(r.body); return seterr(c, SM_ERR_NETWORK, "blob GET HTTP %d", r.status); }
    *out = r.body; *n = r.body_len;
    return 0;
}

static void relay_delete(sm_client *c, const char *path) {
    char *url = relay_path_url(c, path);
    http_resp r;
    char err[256];
    if (http_request(c->relay, "DELETE", url, NULL, NULL, 0, 20, &r, err) == 0) free(r.body);
    free(url);
}

/* returns malloc'd array of path strings */
static int relay_mailbox(sm_client *c, double wait, char ***paths, size_t *count) {
    char mp[64];
    mailbox_path(c->md5, mp);
    char url[256];
    double timeout;
    if (wait > 0) {
        snprintf(url, sizeof url, "%s%s?wait=%d", c->relay, mp, (int)lround(wait));
        timeout = wait + 30;
    } else {
        snprintf(url, sizeof url, "%s%s", c->relay, mp);
        timeout = 20;
    }
    http_resp r;
    int rc = http_request(c->relay, "GET", url, NULL, NULL, 0, timeout, &r, c->err);
    if (rc) return rc;
    *paths = NULL; *count = 0;
    if (r.status == 404) { free(r.body); return 0; }   /* nothing waiting / mailbox never seen */
    if (r.status != 200) { int s = r.status; free(r.body); return seterr(c, SM_ERR_NETWORK, "relay HTTP %d", s); }
    jval *arr = jparse((char *)r.body);
    free(r.body);
    if (arr && arr->type == J_ARR) {
        char **list = calloc(arr->count ? arr->count : 1, sizeof *list);
        size_t n = 0;
        for (size_t i = 0; i < arr->count; i++)
            if (arr->items[i]->type == J_STR) list[n++] = strdup(arr->items[i]->str);
        *paths = list; *count = n;
    }
    jfree(arr);
    return 0;
}

static int relay_post_blob(sm_client *c, const char *to_md5, const unsigned char *blob, size_t n) {
    char boundary[64];
    unsigned char rb[8];
    rnd_bytes(rb, 8);
    snprintf(boundary, sizeof boundary, "----smgcli%02x%02x%02x%02x%02x%02x%02x%02x",
             rb[0], rb[1], rb[2], rb[3], rb[4], rb[5], rb[6], rb[7]);
    buf b = {0};
    buf_fmt(&b, "--%s\r\nContent-Disposition: form-data; name=\"to\"\r\n\r\n%s\r\n", boundary, to_md5);
    buf_fmt(&b, "--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"m.bin\"\r\n", boundary);
    buf_str(&b, "Content-Type: application/octet-stream\r\n\r\n");
    buf_add(&b, blob, n);
    buf_fmt(&b, "\r\n--%s--\r\n", boundary);
    char ctype[128];
    snprintf(ctype, sizeof ctype, "multipart/form-data; boundary=%s", boundary);
    char bp[64];
    random_blob_path(bp);
    char *url = relay_path_url(c, bp);
    http_resp r;
    int rc = http_request(c->relay, "POST", url, ctype, b.d, b.n, 30, &r, c->err);
    free(url); buf_free(&b);
    if (rc) return rc;
    int st = r.status;
    free(r.body);
    if (st != 200) return seterr(c, SM_ERR_NETWORK, "relay refused send: HTTP %d", st);
    return 0;
}

/* ---- send ---- */
int sm_send_text(sm_client *c, const char *to_md5, const char *text, char **mid_out) {
    if (!c || !to_md5 || !text) return SM_ERR_ARG;
    pthread_mutex_lock(&c->lock);
    char lower[64];
    snprintf(lower, sizeof lower, "%s", to_md5);
    for (char *p = lower; *p; p++) *p = (char)tolower((unsigned char)*p);
    jval *s;
    state_load(c, &s);
    jval *cs = jget(s, "contacts");
    const char *pub = jstr(jget(cs, lower), "pub");
    if (!pub || !*pub) {
        jfree(s);
        pthread_mutex_unlock(&c->lock);
        return seterr(c, SM_ERR_CONTACT, "unknown contact %s; add it first", lower);
    }
    char *pub_copy = strdup(pub);
    jfree(s);

    char *mid = uuid_hex();
    buf pj = {0};
    struct timeval tv;
    gettimeofday(&tv, NULL);
    double ts = (double)tv.tv_sec + (double)tv.tv_usec / 1e6;
    buf_str(&pj, "{\"v\": 1, \"from\": "); jquote(&pj, c->md5);
    buf_str(&pj, ", \"name\": "); jquote(&pj, c->name);
    buf_str(&pj, ", \"pub\": "); jquote(&pj, c->pub);
    buf_str(&pj, ", \"text\": "); jquote(&pj, text);
    buf_str(&pj, ", \"image\": null, \"avatar\": null, \"audio\": null, \"dur\": null, \"mid\": ");
    jquote(&pj, mid);
    buf_fmt(&pj, ", \"kind\": null, \"ts\": %.6f, \"gid\": null, \"gname\": null, \"members\": null, \"ask\": null}", ts);

    buf blob = {0};
    int rc = encrypt_payload((char *)pj.d, pub_copy, &blob);
    if (rc) seterr(c, rc, "encryption failed");
    else rc = relay_post_blob(c, lower, blob.d, blob.n);
    buf_free(&pj); buf_free(&blob); free(pub_copy);
    if (!rc && mid_out) *mid_out = strdup(mid);
    free(mid);
    pthread_mutex_unlock(&c->lock);
    return rc;
}

/* ---- receive ---- */
static int seen_has(jval *seen, const char *p) {
    if (!seen || seen->type != J_ARR) return 0;
    for (size_t i = 0; i < seen->count; i++)
        if (seen->items[i]->type == J_STR && !strcmp(seen->items[i]->str, p)) return 1;
    return 0;
}

static int is_control_kind(const char *k) {
    if (!k) return 0;
    return !strcmp(k, "avatar") || !strcmp(k, "avatar-request") || !strcmp(k, "contact-request") ||
           !strcmp(k, "contact-info") || !strcmp(k, "recall");
}

static void learn(jval *s, jval *p) {
    const char *frm = jstr(p, "from"), *name = jstr(p, "name"), *pub = jstr(p, "pub");
    if (pub && frm && *frm && md5_matches(pub, frm)) {
        jval *cs = obj_ensure(s, "contacts", J_OBJ);
        jval *e = jnew(J_OBJ);
        obj_set(e, "name", jstr_new(name ? name : "?"));
        obj_set(e, "pub", jstr_new(pub));
        obj_set(cs, frm, e);
    }
    const char *gid = jstr(p, "gid");
    if (gid) {
        jval *gs = obj_ensure(s, "groups", J_OBJ);
        jval *g = jget(gs, gid);
        if (!g || g->type != J_OBJ) {
            g = jnew(J_OBJ);
            const char *gn = jstr(p, "gname");
            obj_set(g, "name", jstr_new(gn ? gn : "Group"));
            obj_set(g, "members", jnew(J_OBJ));
            obj_set(gs, gid, g);
        }
        const char *gn = jstr(p, "gname");
        if (gn) obj_set(g, "name", jstr_new(gn));
        jval *mem = obj_ensure(g, "members", J_OBJ);
        jval *ms = jget(p, "members");
        if (ms && ms->type == J_ARR) {
            for (size_t i = 0; i < ms->count; i++) {
                jval *m = ms->items[i];
                const char *mm = jstr(m, "md5"), *mp = jstr(m, "pub"), *mn = jstr(m, "name");
                if (!mm) continue;
                if (mp && md5_matches(mp, mm)) {
                    jval *e = jnew(J_OBJ);
                    obj_set(e, "name", jstr_new(mn ? mn : ""));
                    obj_set(e, "pub", jstr_new(mp));
                    obj_set(mem, mm, e);
                } else if (!jget(mem, mm)) {
                    jval *e = jnew(J_OBJ);
                    obj_set(e, "name", jstr_new(mn ? mn : ""));
                    obj_set(e, "pub", jstr_new(mp ? mp : ""));
                    obj_set(mem, mm, e);
                }
            }
        }
    }
}


typedef struct {
    char *relay;
    char **paths;
    size_t n;
} delete_job;

static void *delete_worker(void *arg) {
    delete_job *job = arg;
    for (size_t i = 0; i < job->n; i++) {
        char *url = malloc(strlen(job->relay) + strlen(job->paths[i]) + 1);
        if (url) {
            sprintf(url, "%s%s", job->relay, job->paths[i]);
            http_resp r;
            char err[256];
            if (http_request(job->relay, "DELETE", url, NULL, NULL, 0, 20, &r, err) == 0) free(r.body);
            free(url);
        }
        free(job->paths[i]);
    }
    free(job->paths);
    free(job->relay);
    free(job);
    return NULL;
}

int sm_poll(sm_client *c, double wait_seconds, sm_message **out, size_t *count) {
    if (!c || !out || !count) return SM_ERR_ARG;
    *out = NULL; *count = 0;
    if (wait_seconds < 0) wait_seconds = 0;
    char **paths = NULL; size_t np = 0;
    /* The long poll waits on the network. Do not hold the client lock then,
       or a hit/miss reply can sit behind this wait for up to about 2 seconds. */
    int rc = relay_mailbox(c, wait_seconds, &paths, &np);
    pthread_mutex_lock(&c->lock);
    if (rc || np == 0) {
        free(paths);
        pthread_mutex_unlock(&c->lock);
        return rc;
    }
    jval *s;
    state_load(c, &s);
    jval *seen = obj_ensure(s, "seen", J_ARR);
    sm_message *msgs = calloc(np, sizeof *msgs);
    size_t nm = 0;
    char **done = calloc(np, sizeof *done);
    size_t nd = 0;
    for (size_t i = 0; i < np; i++) {
        const char *path = paths[i];
        if (seen_has(seen, path)) {
            done[nd++] = strdup(path);
            continue;
        }
        unsigned char *blob = NULL; size_t bn = 0;
        if (relay_get_blob(c, path, &blob, &bn)) continue;   /* leave queued */
        jval *p = decrypt_blob(c, blob, bn);
        free(blob);
        jappend(seen, NULL, jstr_new(path));
        done[nd++] = strdup(path);
        if (!p) continue;
        if (p->type == J_OBJ) {
            learn(s, p);
            sm_message *m = &msgs[nm++];
            const char *t;
            m->sender = xstrdup((t = jstr(p, "from")) ? t : "");
            m->sender_name = xstrdup((t = jstr(p, "name")) ? t : "?");
            m->text = xstrdup((t = jstr(p, "text")) ? t : "");
            m->kind = xstrdup(jstr(p, "kind"));
            m->mid = xstrdup(jstr(p, "mid"));
            m->gid = xstrdup(jstr(p, "gid"));
            m->gname = xstrdup(jstr(p, "gname"));
            m->path = xstrdup(path);
            jval *ts = jget(p, "ts");
            m->ts = (ts && ts->type == J_NUM) ? ts->num : 0;
            m->is_control = is_control_kind(m->kind);
            buf rb = {0}; jdump(&rb, p); m->raw_json = (char *)rb.d;
        }
        jfree(p);
    }
    /* cap seen list like a reasonable bound */
    if (seen->count > 2000) {
        size_t drop = seen->count - 2000;
        for (size_t i = 0; i < drop; i++) jfree(seen->items[i]);
        memmove(seen->items, seen->items + drop, 2000 * sizeof *seen->items);
        seen->count = 2000;
    }
    state_save(c, s);
    jfree(s);
    /* Return the decoded messages before deleting them from the relay.
       The delete is a separate round trip and must not hold up the caller. */
    if (nd > 0) {
        delete_job *job = calloc(1, sizeof *job);
        if (job) {
            job->relay = strdup(c->relay);
            job->paths = done;
            job->n = nd;
            pthread_t th;
            pthread_attr_t attr;
            pthread_attr_init(&attr);
            pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
            if (!job->relay || pthread_create(&th, &attr, delete_worker, job) != 0) {
                for (size_t i = 0; i < nd; i++) { relay_delete(c, done[i]); free(done[i]); }
                free(done);
                free(job->relay);
                free(job);
            }
            pthread_attr_destroy(&attr);
        } else {
            for (size_t i = 0; i < nd; i++) { relay_delete(c, done[i]); free(done[i]); }
            free(done);
        }
    } else {
        free(done);
    }
    for (size_t i = 0; i < np; i++) free(paths[i]);
    free(paths);
    pthread_mutex_unlock(&c->lock);
    if (nm == 0) { free(msgs); msgs = NULL; }
    *out = msgs; *count = nm;
    return 0;
}

void sm_messages_free(sm_message *list, size_t count) {
    if (!list) return;
    for (size_t i = 0; i < count; i++) {
        sm_message *m = &list[i];
        free(m->sender); free(m->sender_name); free(m->text); free(m->kind);
        free(m->mid); free(m->gid); free(m->gname); free(m->path); free(m->raw_json);
    }
    free(list);
}

int sm_listen(sm_client *c, double wait_seconds, sm_message_cb cb, sm_error_cb on_error, double retry_delay, void *user) {
    if (!c || !cb) return SM_ERR_ARG;
    if (retry_delay <= 0) retry_delay = 5.0;
    for (;;) {
        sm_message *msgs = NULL; size_t n = 0;
        int rc = sm_poll(c, wait_seconds, &msgs, &n);
        if (rc) {
            if (on_error) on_error(rc, sm_last_error(c), user);
            usleep((useconds_t)(retry_delay * 1e6));
            continue;
        }
        for (size_t i = 0; i < n; i++) {
            if (cb(&msgs[i], user)) { sm_messages_free(msgs, n); return 0; }
        }
        sm_messages_free(msgs, n);
    }
}

void sm_string_free(char *s) { free(s); }
void sm_bytes_free(unsigned char *p) { free(p); }
