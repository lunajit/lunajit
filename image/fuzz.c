// Safety test for compile/unpack.c: random and mutated images, and all truncations.
//   clang -g -O1 -fsanitize=address,undefined -I../src -I. fuzz.c ../src/compile/unpack.c -o fuzz
//   ASAN_OPTIONS=detect_leaks=0 ./fuzz seed cases dump image [dump image ...]
// Every buffer is its own allocation of the exact size, so that ASan sees each
// access outside. The images also have to unpack to their dumps, and every
// truncation of the first one has to return an error, which is done instead if cases is 0.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "compile/unpack.h"

typedef struct File {
	uint8_t *p;
	uint32_t len;
} File;
static uint64_t state;
static uint16_t *work;

static uint32_t rnd(uint32_t n) {
	state ^= state << 13;
	state ^= state >> 7;
	state ^= state << 17;
	return (uint32_t)(state >> 20) % n;
}

static File load(const char *name) {
	File f;
	FILE *fp = fopen(name, "rb");
	if (!fp) {
		perror(name);
		exit(2);
	}
	fseek(fp, 0, SEEK_END);
	f.len = (uint32_t)ftell(fp);
	rewind(fp);
	f.p = malloc(f.len);
	if (fread(f.p, 1, f.len, fp) != f.len)
		exit(2);
	fclose(fp);
	return f;
}

static int run(const uint8_t *in, uint32_t inlen, uint32_t outlen, uint8_t *copy) {
	uint8_t *i = malloc(inlen), *o = malloc(outlen);
	if (inlen)
		memcpy(i, in, inlen);
	int res = lj_unpack(o, outlen, i, inlen, work);
	if (copy)
		memcpy(copy, o, outlen);
	free(i);
	free(o);
	return res;
}

int main(int argc, char **argv) {
	int nfiles = (argc - 3) / 2, k;
	long n, cases = argc > 4 ? atol(argv[2]) : 0, ok = 0, missed = 0;
	uint32_t i, max = 0;
	if (argc < 5)
		return 2;
	state = (uint64_t)atol(argv[1]) * 0x9e3779b97f4a7c15u + 1;
	work = malloc(65536);
	File *dump = malloc((size_t)nfiles * sizeof(File));
	File *image = malloc((size_t)nfiles * sizeof(File));
	for (k = 0; k < nfiles; k++) {
		dump[k] = load(argv[3 + 2 * k]);
		image[k] = load(argv[4 + 2 * k]);
		uint8_t *copy = malloc(dump[k].len);
		if (run(image[k].p, image[k].len, dump[k].len, copy) ||
			memcmp(copy, dump[k].p, dump[k].len)) {
			printf("BAD %s\n", argv[3 + 2 * k]);
			return 1;
		}
		free(copy);
		if (image[k].len > max)
			max = image[k].len;
	}
	if (cases == 0) { // Truncations only.
		for (i = 0; i < image[0].len; i++)
			if (!run(image[0].p, i, dump[0].len, NULL))
				missed++;
		printf("%u truncations, %ld without an error\n", image[0].len, missed);
		return missed != 0;
	}
	uint8_t *buf = malloc(max + 64);
	for (n = 0; n < cases; n++) {
		k = (int)rnd((uint32_t)nfiles);
		uint32_t len = image[k].len;
		uint32_t outlen = dump[k].len;
		memcpy(buf, image[k].p, len);
		if (rnd(8) == 0) { // Random data.
			len = rnd(len + 64);
			for (i = 0; i < len; i++)
				buf[i] = (uint8_t)rnd(256);
		} else {
			uint32_t m = 1 + rnd(6);
			while (m--) {
				uint32_t at = rnd(len), num = 1 + rnd(8);
				switch (rnd(6)) {
				case 0: buf[at] ^= (uint8_t)(1u << rnd(8)); break;
				case 1: buf[at] = (uint8_t)rnd(256); break;
				case 2:
					for (i = at; i < len && i < at + num; i++)
						buf[i] = (uint8_t)rnd(256);
					break;
				case 3:
					for (i = at; i < len && i < at + num; i++)
						buf[i] = rnd(2) ? 0 : 255;
					break;
				case 4: len = at + 1; break;
				default: memmove(buf + at, buf + at / 2, len - at); break;
				}
			}
		}
		if (rnd(4) == 0)
			outlen = rnd(4) ? rnd(2 * outlen + 8) : rnd(12);
		if (!run(buf, len, outlen, NULL))
			ok++;
	}
	printf("%ld cases, %ld accepted\n", cases, ok);
	return 0;
}
