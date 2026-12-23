#include <cstdio>
extern "C" int t_depth;
int cxx_dtors, cxx_catch;
struct G {
	~G() { cxx_dtors++; }
};
extern "C" int t_cxx(int (*cb)(int), int n) {
	G g;
	try {
		return cb(n);
	} catch (...) {
		cxx_catch++;
		return -1;
	}
}
extern "C" int t_cxxstat(void) { return cxx_dtors * 10 + cxx_catch; }
