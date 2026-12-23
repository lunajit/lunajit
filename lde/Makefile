# Build the lde support libraries: the symbol registry linked into every
# lde-built executable (liblde.a) and the module import stub (liblde_stub.a).
#
# Works with GNU make on Linux/macOS/BSD and mingw32-make on Windows:
# recipes only invoke $(CC) and $(AR). `clean` uses rm(1), so run it on
# POSIX only; on Windows delete the .o/.a files by hand.

CC = cc
AR = ar rcs
CFLAGS = -O2 -fPIC
CPPFLAGS = -I../src/include

LDE_A = liblde.a
STUB_A = liblde_stub.a

all: $(LDE_A) $(STUB_A)

lde_sym.o: lde_sym.c lde_sym.h lde_api_list.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -c -o $@ lde_sym.c

lde_stub.o: lde_stub.c lde_api_list.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -fvisibility=hidden -c -o $@ lde_stub.c

$(LDE_A): lde_sym.o
	$(AR) $@ lde_sym.o

$(STUB_A): lde_stub.o
	$(AR) $@ lde_stub.o

clean:
	rm -f lde_sym.o lde_stub.o $(LDE_A) $(STUB_A)

.PHONY: all clean
