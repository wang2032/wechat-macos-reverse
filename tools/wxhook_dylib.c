/* wxhook.dylib: interpose CCKeyDerivationPBKDF inside WeChat and log args. */
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#include <CommonCrypto/CommonKeyDerivation.h>

static FILE *g_log;

static void lg(const char *s) {
    if (!g_log) {
        char p[512];
        const char *t = getenv("TMPDIR");
        snprintf(p, sizeof p, "%swxkeys.log", t ? t : "/tmp/");
        g_log = fopen(p, "a");
        if (!g_log) g_log = stderr;
    }
    fputs(s, g_log);
    fflush(g_log);
}

static void hexcat(char *out, const unsigned char *b, size_t n) {
    static const char *d = "0123456789abcdef";
    for (size_t i = 0; i < n; i++) { out[2*i] = d[b[i] >> 4]; out[2*i+1] = d[b[i] & 15]; }
    out[2*n] = 0;
}

int my_pbkdf(CCPBKDFAlgorithm algorithm,
             const char *password, size_t passwordLen,
             const uint8_t *salt, size_t saltLen,
             CCPseudoRandomAlgorithm prf, unsigned rounds,
             uint8_t *derivedKey, size_t derivedKeyLen);

static const struct { const void *replacement; const void *replacee; } interposers[]
    __attribute__((section("__DATA,__interpose"))) __attribute__((used)) = {
    { (const void *)my_pbkdf, (const void *)CCKeyDerivationPBKDF },
};

int my_pbkdf(CCPBKDFAlgorithm algorithm,
             const char *password, size_t passwordLen,
             const uint8_t *salt, size_t saltLen,
             CCPseudoRandomAlgorithm prf, unsigned rounds,
             uint8_t *derivedKey, size_t derivedKeyLen) {
    typedef int (*fn_t)(CCPBKDFAlgorithm, const char*, size_t, const uint8_t*, size_t,
                        CCPseudoRandomAlgorithm, unsigned, uint8_t*, size_t);
    fn_t real = (fn_t)interposers[0].replacee;
    int r = real(algorithm, password, passwordLen, salt, saltLen, prf, rounds, derivedKey, derivedKeyLen);

    char buf[4096];
    static char h1[4096], h2[4096];
    size_t n1 = passwordLen < 512 ? passwordLen : 512;
    size_t n2 = saltLen < 256 ? saltLen : 256;
    size_t n3 = derivedKeyLen < 512 ? derivedKeyLen : 512;
    hexcat(h1, (const unsigned char*)password, n1);
    hexcat(h2, salt, n2);
    int off = snprintf(buf, sizeof buf,
        "PBKDF2 alg=%d pwlen=%zu saltlen=%zu prf=%u rounds=%u ret=%d caller=%p\n  pw=%s\n  salt=%s\n",
        (int)algorithm, passwordLen, saltLen, (unsigned)prf, rounds, r, __builtin_return_address(0), h1, h2);
    char h3[1100];
    hexcat(h3, derivedKey, n3);
    snprintf(buf + off, sizeof buf - off, "  dk=%s\n", h3);
    lg(buf);
    return r;
}


/* ---- 第二路：截 AES 密钥（SQLCipher raw-key 模式下 enc_key 就是库密钥本身） ---- */
#include <CommonCrypto/CommonCryptor.h>
#include <pthread.h>

#define KEYMAX 4096
static unsigned char g_keys[KEYMAX][32];
static int g_kn = 0;
static pthread_mutex_t g_kl = PTHREAD_MUTEX_INITIALIZER;

static void note_key(const void *key, size_t len) {
    if (!key || len != 32) return;
    pthread_mutex_lock(&g_kl);
    for (int i = 0; i < g_kn; i++) if (!memcmp(g_keys[i], key, 32)) { pthread_mutex_unlock(&g_kl); return; }
    if (g_kn < KEYMAX) {
        memcpy(g_keys[g_kn], key, 32);
        char h[65]; hexcat(h, (const unsigned char *)key, 32);
        char b[128]; snprintf(b, sizeof b, "  aes=%s\n", h);
        lg(b);
        g_kn++;
    }
    pthread_mutex_unlock(&g_kl);
}

CCCryptorStatus my_cryptor_create(CCOperation op, CCAlgorithm alg, CCOptions options,
                                  const void *key, size_t keyLength, const void *iv,
                                  CCCryptorRef *cryptorRef);

static const struct { const void *replacement; const void *replacee; } interposers2[]
    __attribute__((section("__DATA,__interpose"))) __attribute__((used)) = {
    { (const void *)my_cryptor_create, (const void *)CCCryptorCreate },
};

CCCryptorStatus my_cryptor_create(CCOperation op, CCAlgorithm alg, CCOptions options,
                                  const void *key, size_t keyLength, const void *iv,
                                  CCCryptorRef *cryptorRef) {
    typedef CCCryptorStatus (*fn_t)(CCOperation, CCAlgorithm, CCOptions, const void *,
                                    size_t, const void *, CCCryptorRef *);
    fn_t real = (fn_t)interposers2[0].replacee;
    if (alg == kCCAlgorithmAES && keyLength == 32) note_key(key, keyLength);
    return real(op, alg, options, key, keyLength, iv, cryptorRef);
}


/* ---- 第三路：CCHmacInit —— 若 WCDB 自己实现 PBKDF2，密码会作为 HMAC key 出现 ---- */
#include <CommonCrypto/CommonHMAC.h>

static void note_mac(const void *key, size_t len) {
    if (!key || (len != 32 && len != 64 && len != 16)) return;
    char h[2 * 64 + 1];
    hexcat(h, (const unsigned char *)key, len);
    char b[160];
    snprintf(b, sizeof b, "  mac=%zu:%s\n", len, h);
    lg(b);
}

void my_hmac_init(CCHmacContext *ctx, CCHmacAlgorithm algorithm, const void *key, size_t keyLength);

static const struct { const void *replacement; const void *replacee; } interposers3[]
    __attribute__((section("__DATA,__interpose"))) __attribute__((used)) = {
    { (const void *)my_hmac_init, (const void *)CCHmacInit },
};

void my_hmac_init(CCHmacContext *ctx, CCHmacAlgorithm algorithm, const void *key, size_t keyLength) {
    typedef void (*fn_t)(CCHmacContext *, CCHmacAlgorithm, const void *, size_t);
    fn_t real = (fn_t)interposers3[0].replacee;
    note_mac(key, keyLength);
    real(ctx, algorithm, key, keyLength);
}


/* ---- 第四路：CCCrypt（一次性 AES）—— key_info 解密走这里，输出即含 db key ---- */
#include <CommonCrypto/CommonCryptor.h>

CCCryptorStatus my_cccrypt(CCOperation op, CCAlgorithm alg, CCOptions options,
                const void *key, size_t keyLength, const void *iv,
                const void *dataIn, size_t dataInLength,
                void *dataOut, size_t dataOutAvailable, size_t *dataOutMoved);

static const struct { const void *replacement; const void *replacee; } interposers4[]
    __attribute__((section("__DATA,__interpose"))) __attribute__((used)) = {
    { (const void *)my_cccrypt, (const void *)CCCrypt },
};

CCCryptorStatus my_cccrypt(CCOperation op, CCAlgorithm alg, CCOptions options,
                const void *key, size_t keyLength, const void *iv,
                const void *dataIn, size_t dataInLength,
                void *dataOut, size_t dataOutAvailable, size_t *dataOutMoved) {
    typedef CCCryptorStatus (*fn_t)(CCOperation, CCAlgorithm, CCOptions, const void *, size_t,
                                    const void *, const void *, size_t, void *, size_t, size_t *);
    fn_t real = (fn_t)interposers4[0].replacee;
    CCCryptorStatus st = real(op, alg, options, key, keyLength, iv, dataIn, dataInLength,
                              dataOut, dataOutAvailable, dataOutMoved);
    if (key && (keyLength == 16 || keyLength == 32)) {
        char kh[2 * 32 + 1]; hexcat(kh, (const unsigned char *)key, keyLength);
        size_t n = (dataOutMoved && *dataOutMoved) ? *dataOutMoved : 0;
        if (!n && dataOut && dataOutAvailable) {
            n = dataInLength < dataOutAvailable ? dataInLength : dataOutAvailable;
        }
        if (n > 256) n = 256;
        char oh[2 * 256 + 1]; oh[0] = 0;
        if (dataOut && n) hexcat(oh, (const unsigned char *)dataOut, n);
        char ih[2 * 64 + 1]; ih[0] = 0;
        if (dataIn) hexcat(ih, (const unsigned char *)dataIn, dataInLength < 64 ? dataInLength : 64);
        char b[1600];
        snprintf(b, sizeof b, "  crypt=op:%d alg:%d klen:%zu k:%s n:%zu out:%s in:%s rc:%d\n",
                 (int)op, (int)alg, keyLength, kh, n, oh, ih, (int)st);
        lg(b);
    }
    return st;
}

__attribute__((constructor)) static void init(void) {
    char b[256];
    snprintf(b, sizeof b, "== wxhook loaded pid=%d ==\n", (int)getpid());
    lg(b);
}
