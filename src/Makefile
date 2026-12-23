##############################################################################
# LuaJIT Makefile. Requires GNU Make.
#
# Please read doc/install.html before changing any variables!
#
# Suitable for POSIX platforms (Linux, *BSD, OSX etc.).
# Also works with MinGW on Windows.
#
# Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
##############################################################################

MAJVER=  2
MINVER=  1
ABIVER=  5.1
NODOTABIVER= 51

##############################################################################
#############################  COMPILER OPTIONS  #############################
##############################################################################
# Turn any of the optional settings on by removing the '#' in front of them.
# Make sure you force a full recompile with "make clean", followed by "make"
# if you change any options.
#
# The interpreter is fastest when compiled with Clang 19 or later.
DEFAULT_CC = clang
#
CC= $(DEFAULT_CC)
#
CCOPT= -O2 -fomit-frame-pointer
# Use this if you want to generate a smaller binary (but it's slower):
#CCOPT= -Os -fomit-frame-pointer
# Note: it's no longer recommended to use -O3 with GCC 4.x.
# The I-Cache bloat usually outweighs the benefits from aggressive inlining.
#
# Target-specific compiler options:
#
# x86/x64 only: For GCC 4.2 or higher and if you don't intend to distribute
# the binaries to a different machine you could also use: -march=native
#
CCOPT_x86= -march=i686 -msse -msse2 -mfpmath=sse
CCOPT_x64=
CCOPT_arm=
CCOPT_arm64= -ffp-contract=off
CCOPT_ppc=
CCOPT_mips=
CCOPT_wasm32= -mbulk-memory -mnontrapping-fptoint -msign-ext
#
CCDEBUG=
# Uncomment the next line to generate debug information:
#CCDEBUG= -g
#
CCWARN= -Wall
# Uncomment the next line to enable more warnings:
#CCWARN+= -Wextra -Wdeclaration-after-statement -Wredundant-decls -Wshadow -Wpointer-arith
#
##############################################################################

##############################################################################
################################  BUILD MODE  ################################
##############################################################################
# The default build mode is mixed mode on POSIX. On Windows this is the same
# as dynamic mode.
#
# Mixed mode creates a static + dynamic library and a statically linked luajit.
BUILDMODE= mixed
#
# Static mode creates a static library and a statically linked luajit.
#BUILDMODE= static
#
# Dynamic mode creates a dynamic library and a dynamically linked luajit.
# Note: this executable will only run when the library is installed!
#BUILDMODE= dynamic
#
##############################################################################

##############################################################################
#################################  FEATURES  #################################
##############################################################################
# Enable/disable these features as needed, but make sure you force a full
# recompile with "make clean", followed by "make".
XCFLAGS=
#
# Permanently disable the FFI extension to reduce the size of the LuaJIT
# executable. But please consider that the FFI library is compiled-in,
# but NOT loaded by default. It only allocates any memory, if you actually
# make use of it.
#XCFLAGS+= -DLUAJIT_DISABLE_FFI
#
# Features from Lua 5.2 that are unlikely to break existing code are
# enabled by default. Some other features that *might* break some existing
# code (e.g. __pairs or os.execute() return values) can be enabled here.
# Note: this does not provide full compatibility with Lua 5.2 at this time.
#XCFLAGS+= -DLUAJIT_ENABLE_LUA52COMPAT
#
# Leave out debug hooks: debug.sethook() raises an error and lua_sethook()
# returns 0. CTRL-C does not work and there's no profiler. This only makes the
# executable smaller, if the interpreter is compiled as one big switch
# (WebAssembly or compilers without musttail and preserve_none).
#XCFLAGS+= -DLUAJIT_DISABLE_HOOKS
#
# The parts of the VM written in Lua are embedded as compressed bytecode, which
# is unpacked at the first use. This stores it unpacked: a larger executable,
# but compiling the first chunk takes a few milliseconds less.
#XCFLAGS+= -DLUAJIT_UNPACKED_IMAGES
#
# WebAssembly only: size of the C stack in linear memory. The nesting limit
# for calls from C depends on it, see LJ_MAX_CCALLS. Link programs which use
# libluajit.a with the same size or more. The engine has another stack.
WASM_STACK_SIZE= 1048576
#
# Number of slots for FFI callbacks: 32, 64, 128 or 256 (default). They are
# shared by all Lua states of a process.
#XCFLAGS+= -DLUAJIT_CALLBACK_SLOTS=64
#
##############################################################################

##############################################################################
############################  DEBUGGING SUPPORT  #############################
##############################################################################
# Enable these options as needed, but make sure you force a full recompile
# with "make clean", followed by "make".
# Note that most of these are NOT suitable for benchmarking or release mode!
#
# Use the system provided memory allocator (realloc) instead of the
# bundled memory allocator. This is slower, but sometimes helpful for
# debugging. This option is the only way to get useful results from
# Valgrind's memcheck tool.
#XCFLAGS+= -DLUAJIT_USE_SYSMALLOC
#
# This define is required to run LuaJIT under Valgrind. The Valgrind
# header files must be installed. You should enable debug information, too.
#XCFLAGS+= -DLUAJIT_USE_VALGRIND
#
# Turn on assertions for the Lua/C API to debug problems with lua_* calls.
# This is rather slow -- use only while developing C libraries/embeddings.
#XCFLAGS+= -DLUA_USE_APICHECK
#
# Turn on assertions for the whole LuaJIT VM. This significantly slows down
# everything. Use only if you suspect a problem with LuaJIT itself.
#XCFLAGS+= -DLUA_USE_ASSERT
#
##############################################################################
# You probably don't need to change anything below this line!
##############################################################################

##############################################################################
# Host system detection.
##############################################################################

ifeq (Windows,$(findstring Windows,$(OS))$(MSYSTEM)$(TERM))
  HOST_SYS= Windows
else
  HOST_SYS:= $(shell uname -s)
  ifneq (,$(findstring MINGW,$(HOST_SYS)))
    HOST_SYS= Windows
    HOST_MSYS= mingw
  endif
  ifneq (,$(findstring MSYS,$(HOST_SYS)))
    HOST_SYS= Windows
    HOST_MSYS= mingw
  endif
endif

##############################################################################
# Flags and options for host and target.
##############################################################################

# You can override the following variables at the make command line:
#   CC       HOST_CC       STATIC_CC       DYNAMIC_CC
#   CFLAGS   HOST_CFLAGS   TARGET_CFLAGS
#   LDFLAGS  HOST_LDFLAGS  TARGET_LDFLAGS  TARGET_SHLDFLAGS
#   LIBS     HOST_LIBS     TARGET_LIBS
#   CROSS    HOST_SYS      TARGET_SYS      TARGET_FLAGS
#
# Cross-compilation example:
#   make HOST_CC=gcc CC=gcc CROSS=aarch64-linux-gnu-
#
# WebAssembly with Emscripten or with plain Clang and a WASI C library:
#   make HOST_CC=clang CC=emcc
#   make HOST_CC=clang CC="clang --target=wasm32-wasip1 --sysroot=..."

CCOPTIONS= $(CCDEBUG) $(CCOPT) $(CCWARN) $(XCFLAGS) $(CFLAGS)
LDOPTIONS= $(CCDEBUG) $(LDFLAGS)

HOST_CC= $(CC)
HOST_RM?= rm -f

HOST_XCFLAGS= -I.
HOST_XLDFLAGS=
HOST_XLIBS=
HOST_ACFLAGS= $(CCOPTIONS) $(HOST_XCFLAGS) $(TARGET_ARCH) $(HOST_CFLAGS)
HOST_ALDFLAGS= $(LDOPTIONS) $(HOST_XLDFLAGS) $(HOST_LDFLAGS)
HOST_ALIBS= $(HOST_XLIBS) $(LIBS) $(HOST_LIBS)

STATIC_CC = $(CROSS)$(CC)
DYNAMIC_CC = $(CROSS)$(CC) -fPIC
TARGET_CC= $(STATIC_CC)
TARGET_STCC= $(STATIC_CC)
TARGET_DYNCC= $(DYNAMIC_CC)
TARGET_LD= $(CROSS)$(CC)
TARGET_AR= $(CROSS)ar rcus
TARGET_STRIP= $(CROSS)strip

TARGET_LIBPATH= $(or $(PREFIX),/usr/local)/$(or $(MULTILIB),lib)
TARGET_SONAME= libluajit-$(ABIVER).so.$(MAJVER)
TARGET_DYLIBNAME= libluajit-$(ABIVER).$(MAJVER).dylib
TARGET_DYLIBPATH= $(TARGET_LIBPATH)/$(TARGET_DYLIBNAME)
TARGET_DLLNAME= lua$(NODOTABIVER).dll
TARGET_DLLDOTANAME= libluajit-$(ABIVER).dll.a
TARGET_XSHLDFLAGS= -shared -fPIC -Wl,-soname,$(TARGET_SONAME)
TARGET_DYNXLDOPTS=

TARGET_LFSFLAGS= -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE
TARGET_XCFLAGS= $(TARGET_LFSFLAGS) -U_FORTIFY_SOURCE
TARGET_XLDFLAGS=
TARGET_XLIBS= -lm
TARGET_TCFLAGS= $(CCOPTIONS) $(TARGET_XCFLAGS) $(TARGET_FLAGS) $(TARGET_CFLAGS)
TARGET_ACFLAGS= $(CCOPTIONS) $(TARGET_XCFLAGS) $(TARGET_FLAGS) $(TARGET_CFLAGS)
TARGET_ALDFLAGS= $(LDOPTIONS) $(TARGET_XLDFLAGS) $(TARGET_FLAGS) $(TARGET_LDFLAGS)
TARGET_ASHLDFLAGS= $(LDOPTIONS) $(TARGET_XSHLDFLAGS) $(TARGET_FLAGS) $(TARGET_SHLDFLAGS)
TARGET_ALIBS= $(TARGET_XLIBS) $(LIBS) $(TARGET_LIBS)

TARGET_TESTARCH:=$(shell $(TARGET_CC) $(TARGET_TCFLAGS) -E lj_arch.h -dM)
ifneq (,$(findstring LJ_TARGET_X64 ,$(TARGET_TESTARCH)))
  TARGET_LJARCH= x64
else
ifneq (,$(findstring LJ_TARGET_ARM64 ,$(TARGET_TESTARCH)))
  TARGET_LJARCH= arm64
else
ifneq (,$(findstring LJ_TARGET_WASM ,$(TARGET_TESTARCH)))
  TARGET_LJARCH= wasm32
else
  $(error Unsupported target architecture)
endif
endif
endif

TARGET_XCFLAGS+= $(CCOPT_$(TARGET_LJARCH))
ifeq (arm64,$(TARGET_LJARCH))
  # Out-of-range FP to integer conversions must do what the hardware does.
  TARGET_XCFLAGS+= $(TARGET_CAST_CFLAGS)
  TARGET_CAST_CFLAGS:= $(shell $(TARGET_CC) -Werror -fno-strict-float-cast-overflow -o /dev/null -c -x c /dev/null 2>/dev/null && echo '-fno-strict-float-cast-overflow')
endif
TARGET_ARCH+= $(patsubst %,-DLUAJIT_TARGET=LUAJIT_ARCH_%,$(TARGET_LJARCH))

ifneq (,$(PREFIX))
ifneq (/usr/local,$(PREFIX))
  TARGET_XCFLAGS+= -DLUA_ROOT=\"$(PREFIX)\"
  ifneq (/usr,$(PREFIX))
    TARGET_DYNXLDOPTS= -Wl,-rpath,$(TARGET_LIBPATH)
  endif
endif
endif
ifneq (,$(MULTILIB))
  TARGET_XCFLAGS+= -DLUA_MULTILIB=\"$(MULTILIB)\"
endif
ifneq (,$(LMULTILIB))
  TARGET_XCFLAGS+= -DLUA_LMULTILIB=\"$(LMULTILIB)\"
endif
ifneq (,$(INSTALL_LJLIBD))
  TARGET_XCFLAGS+= -DLUA_LJDIR=\"$(INSTALL_LJLIBD)\"
endif

##############################################################################
# Target system detection.
##############################################################################

ifeq (wasm32,$(TARGET_LJARCH))
  TARGET_SYS= Wasm
else
  TARGET_SYS?= $(HOST_SYS)
endif
ifeq (Wasm,$(TARGET_SYS))
  TARGET_STRIP= @:
  BUILDMODE= static
  ifeq ($(CC),$(HOST_CC))
    HOST_CC= cc
  endif
  TARGET_XCFLAGS+= -DLUAJIT_WASM_STACK_SIZE=$(WASM_STACK_SIZE)
  # Use native exception handling for setjmp() and longjmp().
  ifneq (,$(findstring __EMSCRIPTEN__ ,$(TARGET_TESTARCH)))
    TARGET_AR= emar rcus
    TARGET_XCFLAGS+= -sSUPPORT_LONGJMP=wasm
    TARGET_XLDFLAGS+= -sSUPPORT_LONGJMP=wasm -sSTACK_SIZE=$(WASM_STACK_SIZE) \
		      -sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=4GB -sEXIT_RUNTIME
    # The optimization level of the linker also controls wasm-opt.
    TARGET_XLDFLAGS+= $(filter -O%,$(CCOPT))
    # The luajit executable is a script for Node.js.
    LUAJIT_XLDFLAGS= -sEXECUTABLE -sALLOW_TABLE_GROWTH -sENVIRONMENT=node -sNODERAWFS -sNODE_HOST_ENV
  else
    TARGET_AR= llvm-ar rcus
    TARGET_XCFLAGS+= -mllvm -wasm-enable-sjlj -D_WASI_EMULATED_SIGNAL
    TARGET_XLDFLAGS+= -Wl,--stack-first -Wl,-z,stack-size=$(WASM_STACK_SIZE)
    TARGET_XLIBS+= -lsetjmp -lwasi-emulated-signal
    LUAJIT_T= luajit.wasm
  endif
else
ifeq (Windows,$(TARGET_SYS))
  TARGET_STRIP+= --strip-unneeded
  TARGET_XSHLDFLAGS= -shared -Wl,--out-implib,$(TARGET_DLLDOTANAME)
  TARGET_DYNXLDOPTS=
  # Room for the same nesting of calls as on other systems. Only used for the
  # executable. Programs using the DLL get errors sooner with a smaller stack.
  TARGET_XLDFLAGS+= -Wl,--stack,16777216
else
  TARGET_AR+= 2>/dev/null
ifeq (,$(shell $(TARGET_CC) -o /dev/null -c -x c /dev/null -fno-stack-protector 2>/dev/null || echo 1))
  TARGET_XCFLAGS+= -fno-stack-protector
endif
ifeq (Darwin,$(TARGET_SYS))
  ifeq (,$(MACOSX_DEPLOYMENT_TARGET))
    $(error missing: export MACOSX_DEPLOYMENT_TARGET=XX.YY)
  endif
  TARGET_STRIP+= -x
  TARGET_XCFLAGS+= -DLUAJIT_UNWIND_EXTERNAL
  TARGET_XSHLDFLAGS= -dynamiclib -undefined dynamic_lookup -fPIC
  TARGET_DYNXLDOPTS=
  TARGET_XSHLDFLAGS+= -install_name $(TARGET_DYLIBPATH) -compatibility_version $(MAJVER).$(MINVER) -current_version $(MAJVER).$(MINVER).255
else
ifeq (iOS,$(TARGET_SYS))
  TARGET_STRIP+= -x
  TARGET_XSHLDFLAGS= -dynamiclib -undefined dynamic_lookup -fPIC
  TARGET_DYNXLDOPTS=
  TARGET_XSHLDFLAGS+= -install_name $(TARGET_DYLIBPATH) -compatibility_version $(MAJVER).$(MINVER) -current_version $(MAJVER).$(MINVER).255
  ifeq (arm64,$(TARGET_LJARCH))
    TARGET_XCFLAGS+= -fno-omit-frame-pointer
  endif
else
  ifeq (,$(findstring LJ_NO_UNWIND 1,$(TARGET_TESTARCH)))
    # Find out whether the target toolchain always generates unwind tables.
    # Must look at machine code, even with link-time optimization.
    TARGET_TESTUNWIND=$(shell exec 2>/dev/null; echo 'extern void b(void);int a(void){b();return 0;}' | $(TARGET_CC) -fno-lto -c -x c - -o tmpunwind.o && { grep -qa -e eh_frame -e __unwind_info tmpunwind.o || grep -qU -e eh_frame -e __unwind_info tmpunwind.o; } && echo E; rm -f tmpunwind.o)
    ifneq (,$(findstring E,$(TARGET_TESTUNWIND)))
      TARGET_XCFLAGS+= -DLUAJIT_UNWIND_EXTERNAL
    endif
  endif
  TARGET_XLDFLAGS+= -Wl,-E
  ifeq (Linux,$(TARGET_SYS))
    # Don't pad the code to page boundaries in the file.
    TARGET_XLDFLAGS+= -Wl,-z,noseparate-code
    TARGET_XSHLDFLAGS+= -Wl,-z,noseparate-code
    TARGET_XLIBS+= -ldl
  endif
endif
endif
endif
endif

ifneq ($(HOST_SYS),$(TARGET_SYS))
  ifeq (Windows,$(TARGET_SYS))
    HOST_XCFLAGS+= -malign-double -DLUAJIT_OS=LUAJIT_OS_WINDOWS
  else
  ifeq (Linux,$(TARGET_SYS))
    HOST_XCFLAGS+= -DLUAJIT_OS=LUAJIT_OS_LINUX
  else
  ifeq (Darwin,$(TARGET_SYS))
    HOST_XCFLAGS+= -DLUAJIT_OS=LUAJIT_OS_OSX
  else
  ifeq (iOS,$(TARGET_SYS))
    HOST_XCFLAGS+= -DLUAJIT_OS=LUAJIT_OS_OSX -DLUAJIT_TARGET_IPHONE=1
  else
    HOST_XCFLAGS+= -DLUAJIT_OS=LUAJIT_OS_OTHER
  endif
  endif
  endif
  endif
endif

ifneq (,$(CCDEBUG))
  TARGET_STRIP= @:
endif

##############################################################################
# Files and pathnames.
##############################################################################

# The interpreter relies on type punning. The other options only improve its
# speed. The ones for Clang are ignored by other compilers:
# - No vectorizing or unrolling of loops, since they are usually very short.
# - No merging of 32 bit stores to TValues, since this stalls later loads.
# - No merging of the instruction dispatch at the end of handlers.
# - Alignment of handlers and branches.
# Always optimize for speed, even if CCOPT is set to -Os or -Oz.
LJVM_CFLAGS= -O2 -fno-strict-aliasing -fomit-frame-pointer
# Only use flags which are supported by the target compiler.
vmflag= $(shell $(TARGET_CC) -Werror $(1) -o /dev/null -c -x c /dev/null 2>/dev/null && echo '$(1)')
ifneq (,$(findstring clang,$(shell $(TARGET_CC) --version 2>/dev/null)))
  LJVM_CFLAGS+= $(call vmflag,-fno-vectorize -fno-slp-vectorize)
  LJVM_CFLAGS+= $(call vmflag,-fno-unroll-loops)
  LJVM_CFLAGS+= $(call vmflag,-mllvm -disable-loop-idiom-memset \
			-mllvm -disable-loop-idiom-memcpy)
  LJVM_CFLAGS+= $(call vmflag,-mllvm -combiner-store-merging=false)
  LJVM_CFLAGS+= $(call vmflag,-mllvm -enable-tail-merge=0)
endif
LJVM_CFLAGS+= $(call vmflag,-falign-functions=32)
LJVM_CFLAGS+= $(call vmflag,-fcf-protection=none)
ifeq (x64,$(TARGET_LJARCH))
  LJVM_CFLAGS+= $(call vmflag,-mbranches-within-32B-boundaries)
endif

# The flags above are lost with link-time optimization.
LJVM_CFLAGS+= -fno-lto

# Compile a C file: $(call target_cc,compiler,output,input,extra flags)
target_cc= $(1) $(TARGET_ACFLAGS) $(4) -c -o $(2) $(3)

# External unwinding: replace the unwind tables of the compiler with much
# smaller ones. See host/ehpack.awk. Turn this off with EHPACK= to get exact
# backtraces from a debugger or a profiler for every instruction.
ifneq (,$(findstring LUAJIT_UNWIND_EXTERNAL,$(TARGET_XCFLAGS)))
ifneq (Darwin,$(TARGET_SYS))
ifeq (x64,$(TARGET_LJARCH)$(CCDEBUG))
  AWK?= awk
  EHPACK?= host/ehpack.awk
  ifeq (,$(shell $(AWK) 'BEGIN { print 1 }' 2>/dev/null))
    EHPACK=
  endif
endif
endif
endif
ifneq (,$(EHPACK))
  target_cc= $(1) $(TARGET_ACFLAGS) $(4) -fno-lto -S -o $(2).tmp $(3) && \
    $(AWK) -f $(EHPACK) $(2).tmp >$(2).s && \
    $(1) $(TARGET_ACFLAGS) $(4) -Wno-unused-command-line-argument -c -o $(2) $(2).s && \
    rm -f $(2).tmp $(2).s
endif

# Compile the position-independent object file, too. Unless it's not needed.
target_dyncc= $(if $(filter @:,$(TARGET_DYNCC)),:,$(call target_cc,$(TARGET_DYNCC),$(1:.o=_dyn.o),$(2),$(3)))

# Compile lj_vmcall.c with the compiler $(1) to $(2).
# External unwinding: replace the personality routine in the output of the
# compiler. This also covers the DW.ref.* symbols (ELF) and the additional
# underscore (Mach-O). See the comments in lj_vmcall.c.
vmcall_cc= $(1) $(TARGET_ACFLAGS) -fno-lto -c -o $(2) lj_vmcall.c
ifneq (,$(findstring LUAJIT_UNWIND_EXTERNAL,$(TARGET_XCFLAGS)))
ifeq (,$(findstring LUAJIT_UNWIND_INTERNAL,$(TARGET_TCFLAGS)))
  vmcall_cc= $(1) $(TARGET_ACFLAGS) -fexceptions -fno-lto -S -o $(2).tmp lj_vmcall.c && \
    sed -e 's/__gcc_personality_v0/lj_err_unwind_dwarf/g' $(2).tmp >$(2).s && \
    { grep lj_err_unwind_dwarf $(2).s >/dev/null || \
      { echo "Error: no personality routine in the compiler output for lj_vmcall.c. Try XCFLAGS=-DLUAJIT_UNWIND_INTERNAL" >&2; false; }; } && \
    $(1) $(TARGET_ACFLAGS) -Wno-unused-command-line-argument -fno-lto -c -o $(2) $(2).s && \
    rm -f $(2).tmp $(2).s
endif
endif

# Structured exception handling is an extension.
ifeq (Windows,$(TARGET_SYS))
  vmcall_cc= $(1) $(TARGET_ACFLAGS) -fms-extensions -fno-lto -c -o $(2) lj_vmcall.c
endif

# The entry points for FFI callbacks access the stack of the caller, so
# sanitizers must be off.
CCALLBACK_CFLAGS= -fno-sanitize=all
ifeq (Windows,$(TARGET_SYS))
  CCALLBACK_CFLAGS+= -fms-extensions
endif

GIT= git
ifeq (Windows,$(HOST_SYS)$(HOST_MSYS))
  GIT_RELVER= if exist ..\.git ( $(GIT) show -s --format=%%ct >luajit_relver.txt ) else ( type ..\.relver >luajit_relver.txt )
else
  GIT_RELVER= [ -e ../.git ] && $(GIT) show -s --format=%ct >luajit_relver.txt 2>/dev/null || cat ../.relver >luajit_relver.txt 2>/dev/null || :
endif
GIT_DEP= $(wildcard ../.git/HEAD ../.git/refs/heads/*)

BUILDVM_O= host/buildvm.o host/buildvm_lib.o
BUILDVM_T= host/buildvm
BUILDVM_X= $(BUILDVM_T)

HOST_O= $(BUILDVM_O)
HOST_T= $(BUILDVM_T)

# These need special compiler flags and are not part of the amalgamation.
LJVM_O= lj_vm.o lj_vmcall.o lj_ccallback_entry.o

ifeq (Wasm,$(TARGET_SYS))
  LJVM_O+= lj_ccall_wasm.o lj_ccall_wasm_none.o
endif

LJLIB_O= lib_base.o lib_math.o lib_bit.o lib_string.o lib_table.o \
	 lib_io.o lib_os.o lib_package.o lib_debug.o lib_jit.o lib_ffi.o \
	 lib_buffer.o
LJLIB_C= $(LJLIB_O:.o=.c)

LJCORE_O= lj_assert.o lj_gc.o lj_err.o lj_char.o lj_bc.o lj_obj.o lj_buf.o \
	  lj_str.o lj_tab.o lj_func.o lj_udata.o lj_meta.o lj_debug.o \
	  lj_prng.o lj_state.o lj_dispatch.o lj_vmevent.o lj_vmmath.o \
	  lj_strscan.o lj_strfmt.o lj_strfmt_num.o lj_serialize.o \
	  lj_api.o lj_profile.o \
	  lj_private.o lj_unpack.o lj_compile.o lj_bcread.o lj_bcwrite.o lj_load.o \
	  lj_ctype.o lj_cdata.o lj_cconv.o lj_ccall.o lj_ccallback.o \
	  lj_carith.o lj_clib.o lj_cparse.o \
	  lj_lib.o lj_alloc.o lib_aux.o \
	  $(LJLIB_O) lib_init.o

LJVMCORE_O= $(LJVM_O) $(LJCORE_O)
LJVMCORE_DYNO= $(LJVMCORE_O:.o=_dyn.o)

LIB_VMDEF= jit/vmdef.lua
LIB_VMDEFP= $(LIB_VMDEF)

LUAJIT_O= luajit.o
LUAJIT_A= libluajit.a
LUAJIT_SO= libluajit.so
LUAJIT_T?= luajit

ALL_T= $(LUAJIT_T) $(LUAJIT_A) $(LUAJIT_SO) $(HOST_T)
ALL_HDRGEN= lj_bcdef.h lj_ffdef.h lj_libdef.h lj_rawbc.h luajit.h
ALL_GEN= $(ALL_HDRGEN) luajit_relver.txt $(LIB_VMDEFP)
WIN_RM= *.wasm *.obj *.lib *.exp *.dll *.exe *.manifest *.pdb *.ilk
ALL_RM= $(ALL_T) $(ALL_GEN) *.o host/*.o $(WIN_RM)

##############################################################################
# Build mode handling.
##############################################################################

# Mixed mode defaults.
TARGET_O= $(LUAJIT_A)
TARGET_T= $(LUAJIT_T) $(LUAJIT_SO)
TARGET_DEP= $(LIB_VMDEF) $(LUAJIT_SO)

ifeq (Windows,$(TARGET_SYS))
  TARGET_DYNCC= $(STATIC_CC)
  LUAJIT_T= luajit.exe
  LUAJIT_SO= $(TARGET_DLLNAME)
  # Mixed mode is not supported on Windows. And static mode doesn't work well.
  # C modules cannot be loaded, because they bind to lua51.dll.
  ifneq (static,$(BUILDMODE))
    BUILDMODE= dynamic
    TARGET_XCFLAGS+= -DLUA_BUILD_AS_DLL
  endif
endif
ifeq (Windows,$(HOST_SYS))
  BUILDVM_T= host/buildvm.exe
  ifeq (,$(HOST_MSYS))
    BUILDVM_X= host\buildvm
    ALL_RM:= $(subst /,\,$(ALL_RM))
    HOST_RM= del
  endif
endif

ifeq (static,$(BUILDMODE))
  TARGET_DYNCC= @:
  TARGET_T= $(LUAJIT_T)
  TARGET_DEP= $(LIB_VMDEF)
else
ifeq (dynamic,$(BUILDMODE))
  ifneq (Windows,$(TARGET_SYS))
    TARGET_CC= $(DYNAMIC_CC)
  endif
  TARGET_DYNCC= @:
  LJVMCORE_DYNO= $(LJVMCORE_O)
  TARGET_O= $(LUAJIT_SO)
  TARGET_XLDFLAGS+= $(TARGET_DYNXLDOPTS)
else
ifeq (Darwin,$(TARGET_SYS))
  TARGET_DYNCC= @:
  LJVMCORE_DYNO= $(LJVMCORE_O)
endif
ifeq (iOS,$(TARGET_SYS))
  TARGET_DYNCC= @:
  LJVMCORE_DYNO= $(LJVMCORE_O)
endif
endif
endif

Q= @
E= @echo
#Q=
#E= @:

##############################################################################
# Make targets.
##############################################################################

default all:	$(TARGET_T)

amalg:
	$(MAKE) all "LJCORE_O=ljamalg.o"

clean:
	$(HOST_RM) $(ALL_RM)

libbc:
	./$(LUAJIT_T) host/genlibbc.lua -o host/buildvm_libbc.h $(LJLIB_C)
	$(MAKE) all

# The bytecode of the parts written in Lua is committed, so that a C compiler is
# enough for a build. Use "make privatebc" after changing the Lua source. Set
# PRIVATE_LUA to another LuaJIT 2.1 if the current compiler is broken.
PRIVATE_LUA= ./$(LUAJIT_T)

privatebc:
	$(PRIVATE_LUA) ../compiler/build.lua lj_compile_bc.h
	$(PRIVATE_LUA) ../cparse/build.lua lj_cparse_bc.h
	$(MAKE) all

# Check that the compiler gives the committed bytecode for the parts in Lua.
checkbc:
	./$(LUAJIT_T) ../compiler/build.lua tmpbc.h
	cmp tmpbc.h lj_compile_bc.h
	./$(LUAJIT_T) ../cparse/build.lua tmpbc.h
	cmp tmpbc.h lj_cparse_bc.h
	$(HOST_RM) tmpbc.h

depend:
	@for file in $(ALL_HDRGEN); do \
	  test -f $$file || touch $$file; \
	  done
	@$(HOST_CC) $(HOST_ACFLAGS) -MM *.c host/*.c | \
	  sed -e "s|^\([^l ]\)|host/\1|" >Makefile.dep
	@for file in $(ALL_HDRGEN); do \
	  test -s $$file || $(HOST_RM) $$file; \
	  done

.PHONY: default all amalg clean libbc privatebc checkbc depend

##############################################################################
# Rules for generated files.
##############################################################################

# Embed the rolling release version. Only touch luajit.h if it changes.
luajit.h: $(GIT_DEP) luajit_rolling.h
	$(E) "VERSION   $@"
	$(Q)$(GIT_RELVER)
	$(Q)grep '^[0-9][0-9]*' luajit_relver.txt >/dev/null 2>&1 || { \
	  echo "**** WARNING Cannot determine rolling release version from git log." >&2; \
	  echo "**** WARNING The 'git' command must be available during the build." >&2; \
	  echo ROLLING >luajit_relver.txt; }
	$(Q)sed -e '/^#error/d' -e "s/ROLLING/`cat luajit_relver.txt`/g" luajit_rolling.h >$@.tmp
	$(Q)if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv -f $@.tmp $@; fi

$(BUILDVM_T): $(BUILDVM_O)
	$(E) "HOSTLINK  $@"
	$(Q)$(HOST_CC) $(HOST_ALDFLAGS) -o $@ $(BUILDVM_O) $(HOST_ALIBS)

lj_bcdef.h: $(BUILDVM_T) $(LJLIB_C)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM_X) -m bcdef -o $@ $(LJLIB_C)

lj_ffdef.h: $(BUILDVM_T) $(LJLIB_C)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM_X) -m ffdef -o $@ $(LJLIB_C)

lj_rawbc.h: $(BUILDVM_T)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM_X) -m rawbc -o $@

lj_libdef.h: $(BUILDVM_T) $(LJLIB_C)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM_X) -m libdef -o $@ $(LJLIB_C)

$(LIB_VMDEF): $(BUILDVM_T) $(LJLIB_C)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM_X) -m vmdef -o $(LIB_VMDEFP) $(LJLIB_C)

##############################################################################
# Object file rules.
##############################################################################

%.o: %.c
	$(E) "CC        $@"
	$(Q)$(call target_dyncc,$@,$<)
	$(Q)$(call target_cc,$(TARGET_CC),$@,$<)

lj_vm.o: lj_vm.c
	$(E) "CC        $@"
	$(Q)$(call target_dyncc,$@,$<,$(LJVM_CFLAGS))
	$(Q)$(call target_cc,$(TARGET_CC),$@,$<,$(LJVM_CFLAGS))

lj_vmcall.o: lj_vmcall.c
	$(E) "CC        $@"
	$(Q)$(if $(filter @:,$(TARGET_DYNCC)),:,$(call vmcall_cc,$(TARGET_DYNCC),$(@:.o=_dyn.o)))
	$(Q)$(call vmcall_cc,$(TARGET_CC),$@)

lj_ccallback_entry.o: lj_ccallback_entry.c
	$(E) "CC        $@"
	$(Q)$(call target_dyncc,$@,$<,$(CCALLBACK_CFLAGS))
	$(Q)$(call target_cc,$(TARGET_CC),$@,$<,$(CCALLBACK_CFLAGS))

$(LUAJIT_O):
	$(E) "CC        $@"
	$(Q)$(call target_cc,$(TARGET_STCC),$@,$<)

$(HOST_O): %.o: %.c
	$(E) "HOSTCC    $@"
	$(Q)$(HOST_CC) $(HOST_ACFLAGS) -c -o $@ $<

include Makefile.dep

##############################################################################
# Target file rules.
##############################################################################

$(LUAJIT_A): $(LJVMCORE_O)
	$(E) "AR        $@"
	$(Q)$(TARGET_AR) $@ $(LJVMCORE_O)

# The dependency on _O, but linking with _DYNO is intentional.
$(LUAJIT_SO): $(LJVMCORE_O)
	$(E) "DYNLINK   $@"
	$(Q)$(TARGET_LD) $(TARGET_ASHLDFLAGS) -o $@ $(LJVMCORE_DYNO) $(TARGET_ALIBS)
	$(Q)$(TARGET_STRIP) $@

$(LUAJIT_T): $(TARGET_O) $(LUAJIT_O) $(TARGET_DEP)
	$(E) "LINK      $@"
	$(Q)$(TARGET_LD) $(TARGET_ALDFLAGS) $(LUAJIT_XLDFLAGS) -o $@ $(LUAJIT_O) $(TARGET_O) $(TARGET_ALIBS)
	$(Q)$(TARGET_STRIP) $@
	$(E) "OK        Successfully built LuaJIT"

##############################################################################
