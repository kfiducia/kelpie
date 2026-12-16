#ifndef HERDR_MLDSA_H
#define HERDR_MLDSA_H

/*
 * ML-DSA-44 (FIPS 204) from libcrux (Cryspen, MIT), the same extracted code
 * OpenSSH 10.5 builds its ssh-mldsa44-ed25519 keys on. See libcrux_internal.h
 * and NOTICE in this directory.
 */

#include <stddef.h>
#include <stdint.h>

#define HERDR_MLDSA44_PUBLICKEYBYTES 1312
#define HERDR_MLDSA44_SECRETKEYBYTES 2560
#define HERDR_MLDSA44_SIGBYTES 2420
#define HERDR_MLDSA44_SEEDBYTES 32

/* Derives a key pair from a 32-byte seed (xi). Returns 0. */
int herdr_mldsa44_keypair_seeded(uint8_t pk[HERDR_MLDSA44_PUBLICKEYBYTES],
    uint8_t sk[HERDR_MLDSA44_SECRETKEYBYTES],
    const uint8_t seed[HERDR_MLDSA44_SEEDBYTES]);

/* Signs msg with context ctx (at most 255 bytes); rnd makes it hedged. Returns 0 on success. */
int herdr_mldsa44_sign(uint8_t sig[HERDR_MLDSA44_SIGBYTES],
    const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen,
    const uint8_t sk[HERDR_MLDSA44_SECRETKEYBYTES],
    const uint8_t rnd[HERDR_MLDSA44_SEEDBYTES]);

/* Returns 0 if sig is a valid signature of msg under ctx. */
int herdr_mldsa44_verify(const uint8_t sig[HERDR_MLDSA44_SIGBYTES],
    const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen,
    const uint8_t pk[HERDR_MLDSA44_PUBLICKEYBYTES]);

#endif
