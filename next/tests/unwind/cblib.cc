#include <cstdio>

extern "C" {

typedef struct CBStruct {
  int x;
  double y;
} CBStruct;

static int (*stored_cb)(int);

int cpp_call_int(int (*cb)(int), int x)
{
  return cb(x);
}

double cpp_call_double(double (*cb)(double), double x)
{
  return cb(x);
}

void *cpp_call_ptr(void *(*cb)(void *), void *p)
{
  return cb(p);
}

CBStruct *cpp_call_struct(CBStruct *(*cb)(CBStruct *), CBStruct *p)
{
  return cb(p);
}

void cpp_set_cb(int (*cb)(int))
{
  stored_cb = cb;
}

int cpp_invoke_stored(int x)
{
  return stored_cb ? stored_cb(x) : -12345;
}

struct DtorPrint {
  ~DtorPrint()
  {
    std::puts("cblib:dtor");
    std::fflush(stdout);
  }
};

int cpp_call_dtor(int (*cb)(int), int x)
{
  DtorPrint guard;
  return cb(x);
}

int cpp_call_catch(int (*cb)(int), int x)
{
  try {
    return cb(x);
  } catch (...) {
    std::puts("cblib:caught");
    std::fflush(stdout);
    return -1;
  }
}

int cpp_throw_int(int x)
{
  throw x;
}

}
