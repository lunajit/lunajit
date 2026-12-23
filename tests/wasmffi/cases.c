#include <complex.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef struct {
	double x, y;
} V2;
typedef struct {
	uint64_t id;
} Future;
typedef struct {
	float f[1];
} F1;
typedef union {
	int i;
	float f;
} U;
typedef struct {
	char s[3];
} C3;
typedef struct {
	int a[200];
} Big;
typedef struct {
} Empty;
typedef struct {
	const char *data;
	size_t len;
} StrView;
int64_t t_i64(int64_t a, uint64_t b) { return a - (int64_t)b; }
uint64_t t_u64(void) { return 0xfedcba9876543210ull; }
int t_mix(int a, int64_t b, float c, double d, int64_t e) {
	return a == 1 && b == -(1ll << 62) && c == 0.5f && d == 1e300 && e == 7;
}
float t_f(float a) { return a * 2; }
double t_d(double a, float b) { return a - b; }
V2 t_v2(V2 a, double k) {
	a.x *= k;
	a.y *= k;
	return a;
}
Future t_future(Future f) {
	f.id = ~f.id;
	return f;
}
F1 t_f1(F1 a) {
	a.f[0] += 1;
	return a;
}
U t_u(U a) {
	a.i++;
	return a;
}
C3 t_c3(C3 a) {
	char t = a.s[0];
	a.s[0] = a.s[2];
	a.s[2] = t;
	return a;
}
int t_big(Big b, Big c, Empty e, int k) {
	int i, s = k;
	(void)e;
	for (i = 0; i < 200; i++)
		s += b.a[i] - c.a[i];
	memset(&b, 0, sizeof b);
	return s;
}
double _Complex t_cplx(double _Complex a, float _Complex b) { return a * b; }
int8_t t_i8(int8_t a) { return a - 1; }
uint16_t t_u16(uint16_t a) { return a + 1; }
bool t_not(bool a) { return !a; }
void *t_ptr(void *p) { return p; }
int t_va(const char *types, ...) {
	va_list ap;
	int ok = 1;
	va_start(ap, types);
	for (; *types; types++)
		switch (*types) {
		case 'i': ok &= va_arg(ap, int) == -5; break;
		case 'l': ok &= va_arg(ap, int64_t) == -5000000000ll; break;
		case 'd': ok &= va_arg(ap, double) == 0.25; break;
		case 's': ok &= !strcmp(va_arg(ap, const char *), "hey"); break;
		case 'v': {
			V2 *v = va_arg(ap, V2 *);
			ok &= v->x == 1 && v->y == 2;
			break;
		}
		}
	va_end(ap);
	return ok;
}
int t_cb(int (*cb)(int, void *), int i, void *ud) { return cb(i, ud) + 1; }
int64_t t_cb64(int64_t (*cb)(int64_t, float, double, uint8_t), int64_t a) {
	return cb(a, 1.5f, -2.25, 200) + 1;
}
double t_cbd(double (*cb)(float, int8_t), float a) { return cb(a, -3) * 2; }
void t_cbv(void (*cb)(const StrView *), StrView s) { cb(&s); }
int t_depth;
int t_unwind(int (*cb)(int), int n) {
	int r;
	t_depth++;
	r = cb(n);
	t_depth--;
	return r;
}
int t_cbbig(Big b, int (*cb)(void)) {
	int r = cb();
	return r + b.a[199];
}
// What webgpu.h does: a callback with a struct by value.
typedef void (*SvCb)(int status, StrView msg, void *ud);
void t_svcb(SvCb cb) {
	StrView s = {"hello", 5};
	cb(3, s, (void *)8);
}
static int cmpint(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }
void *t_getcmp(void) { return (void *)cmpint; }
typedef struct {
	const char *s[4];
} Names;
typedef struct {
	const char *s[4];
	int pad[200];
} BigNames;
static int names(const char **s) {
	return (s[0][0] - '0') * 1000 + (s[1][0] - '0') * 100 + (s[2][0] - '0') * 10 + s[3][0] - '0';
}
int t_names(Names n, int (*cb)(void)) {
	cb();
	return names(n.s);
}
int t_bignames(BigNames n, int (*cb)(void)) {
	cb();
	return names(n.s);
}
int t_bigmany(Big a, Big b, Big c, Big d, Big e, Big f, Big g, Big h, Big i, Big j, Big k, Big l,
	Big m, Big n, Big o, Big p, Big q, Big r, Big s, Big t, Big u, Big v, Big w, Big x,
	int (*cb)(void)) {
	int z = cb();
	return z + a.a[0] + b.a[0] + c.a[0] + d.a[0] + e.a[0] + f.a[0] + g.a[0] + h.a[0] + i.a[0] +
	       j.a[0] + k.a[0] + l.a[0] + m.a[0] + n.a[0] + o.a[0] + p.a[0] + q.a[0] + r.a[0] + s.a[0] +
	       t.a[0] + u.a[0] + v.a[0] + w.a[0] + x.a[0];
}
