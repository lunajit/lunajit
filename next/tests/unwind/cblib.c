typedef struct CBStruct {
  int x;
  double y;
} CBStruct;

static int (*stored_cb)(int);

int call_int(int (*cb)(int), int x)
{
  return cb(x);
}

double call_double(double (*cb)(double), double x)
{
  return cb(x);
}

void *call_ptr(void *(*cb)(void *), void *p)
{
  return cb(p);
}

CBStruct *call_struct(CBStruct *(*cb)(CBStruct *), CBStruct *p)
{
  return cb(p);
}

void set_cb(int (*cb)(int))
{
  stored_cb = cb;
}

int invoke_stored(int x)
{
  return stored_cb ? stored_cb(x) : -12345;
}

/* Structs of this size are passed by reference on some platforms. */
typedef struct CBBig {
  double a[5];
} CBBig;

typedef struct CBNames {
  const char *s[4];
} CBNames;

double call_big(CBBig s, void (*cb)(void), CBBig t)
{
  double r = 0;
  int i;
  cb();
  for (i = 0; i < 5; i++) r += s.a[i]*10 + t.a[i];
  return r;
}

CBBig call_bigret(CBBig s, void (*cb)(void), CBBig t)
{
  int i;
  cb();
  for (i = 0; i < 5; i++) s.a[i] += t.a[i];
  return s;
}

int call_names(CBNames n, void (*cb)(void))
{
  int i, r = 0;
  cb();
  for (i = 0; i < 4; i++) r = r*10 + (n.s[i][0] - '0');
  return r;
}

double call_bigmany(void (*cb)(void), CBBig a, CBBig b, CBBig c, CBBig d,
		    CBBig e, CBBig f, CBBig g, CBBig h, CBBig i, CBBig j,
		    CBBig k, CBBig l, CBBig m, CBBig n, CBBig o, CBBig p,
		    CBBig q, CBBig r, CBBig s, CBBig t, CBBig u, CBBig v,
		    CBBig w, CBBig x)
{
  cb();
  return a.a[0] + b.a[1] + c.a[2] + d.a[3] + e.a[4] + f.a[0] + g.a[1] +
	 h.a[2] + i.a[3] + j.a[4] + k.a[0] + l.a[1] + m.a[2] + n.a[3] +
	 o.a[4] + p.a[0] + q.a[1] + r.a[2] + s.a[3] + t.a[4] + u.a[0] +
	 v.a[1] + w.a[2] + x.a[3];
}
