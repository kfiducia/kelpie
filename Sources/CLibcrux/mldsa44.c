/*
 * ML-DSA-44 entry points over libcrux, following OpenSSH 10.5's
 * libcrux-mlkem-mldsa.c (Damien Miller, ISC licence): same calls, same sizes,
 * so the phone signs exactly as OpenSSH verifies.
 *
 * Portions follow OpenSSH's libcrux-mlkem-mldsa.c:
 * Copyright (c) 2026 Damien Miller <djm@mindrot.org>
 *
 * Permission to use, copy, modify, and distribute this software for any
 * purpose with or without fee is hereby granted, provided that the above
 * copyright notice and this permission notice appear in all copies.
 *
 * THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
 * WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
 * MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
 * ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
 * WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
 * ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
 * OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
 */

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* libcrux_internal.h calls OpenSSH's fatal_f on an internal error. */
#define fatal_f(msg) abort()

/* ...and OpenSSH's openbsd-compat byte order helper, which Darwin spells differently. */
#if defined(__APPLE__)
#include <libkern/OSByteOrder.h>
#define htobe32(x) OSSwapHostToBigInt32(x)
#endif

#include "libcrux_internal.h"
#include "herdr_mldsa.h"

static void wipe(void *p, size_t n)
{
	volatile uint8_t *v = p;
	while (n--)
		*v++ = 0;
}

int
herdr_mldsa44_keypair_seeded(uint8_t pk[HERDR_MLDSA44_PUBLICKEYBYTES],
    uint8_t sk[HERDR_MLDSA44_SECRETKEYBYTES],
    const uint8_t seed[HERDR_MLDSA44_SEEDBYTES])
{
	libcrux_mldsa44_keypair_rnd rnd;
	libcrux_mldsa44_keypair keypair;

	memcpy(rnd.data, seed, sizeof(rnd.data));
	keypair = libcrux_ml_dsa_ml_dsa_44_portable_generate_key_pair(rnd);
	memcpy(pk, keypair.verification_key.data, HERDR_MLDSA44_PUBLICKEYBYTES);
	memcpy(sk, keypair.signing_key.data, HERDR_MLDSA44_SECRETKEYBYTES);

	wipe(&keypair, sizeof(keypair));
	wipe(&rnd, sizeof(rnd));
	return 0;
}

int
herdr_mldsa44_sign(uint8_t sig[HERDR_MLDSA44_SIGBYTES],
    const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen,
    const uint8_t sk[HERDR_MLDSA44_SECRETKEYBYTES],
    const uint8_t seed[HERDR_MLDSA44_SEEDBYTES])
{
	libcrux_mldsa44_sign_rnd rnd;
	libcrux_mldsa44_sk sk_internal;
	libcrux_mldsa44_message message = { msg, msglen };
	libcrux_mldsa44_message context = { ctx, ctxlen };
	libcrux_mldsa44_sign_result res;
	int r = -1;

	if (ctxlen > 255)
		return -1;
	memcpy(sk_internal.data, sk, HERDR_MLDSA44_SECRETKEYBYTES);
	memcpy(rnd.data, seed, sizeof(rnd.data));
	res = libcrux_ml_dsa_ml_dsa_44_portable_sign(&sk_internal, message, context, rnd);
	if (res.tag == LIBCRUX_RESULT_OK) {
		memcpy(sig, res.val.case_Ok.data, HERDR_MLDSA44_SIGBYTES);
		r = 0;
	}

	wipe(&sk_internal, sizeof(sk_internal));
	wipe(&res, sizeof(res));
	wipe(&rnd, sizeof(rnd));
	return r;
}

int
herdr_mldsa44_verify(const uint8_t sig[HERDR_MLDSA44_SIGBYTES],
    const uint8_t *msg, size_t msglen, const uint8_t *ctx, size_t ctxlen,
    const uint8_t pk[HERDR_MLDSA44_PUBLICKEYBYTES])
{
	libcrux_mldsa44_pk pk_internal;
	libcrux_mldsa44_signature sig_internal;
	libcrux_mldsa44_message message = { msg, msglen };
	libcrux_mldsa44_message context = { ctx, ctxlen };
	libcrux_mldsa44_verify_result res;

	memcpy(pk_internal.data, pk, HERDR_MLDSA44_PUBLICKEYBYTES);
	memcpy(sig_internal.data, sig, HERDR_MLDSA44_SIGBYTES);
	res = libcrux_ml_dsa_ml_dsa_44_portable_verify(&pk_internal, message, context, &sig_internal);
	return (res.tag == LIBCRUX_RESULT_OK) ? 0 : -1;
}
