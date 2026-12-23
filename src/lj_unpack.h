/*
** Decoder for compressed bytecode images.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_UNPACK_H
#define _LJ_UNPACK_H

#include "lj_def.h"

#define LJ_UNPACK_WORK	65536  /* Size of the work memory, aligned to 2. */

/* Unpack an image of inlen bytes to exactly outlen bytes. Returns 0 if ok. */
LJ_FUNC int lj_unpack(uint8_t *out, uint32_t outlen, const uint8_t *in,
		      uint32_t inlen, void *work);

#endif
