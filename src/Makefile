# Makefile of lj. Needs GNU make, a POSIX shell and a C compiler.
#
#   make                 luajit, libluajit.a and libluajit.so
#   make amalg           the same, with the core as one compilation unit
#   make clean           needed after every change of an option
#   make privatebc       compile the parts written in Lua again
#   make checkbc         check that their committed bytecode is current
#
# Everything except for the results goes to build/.
#
# Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See ../COPYRIGHT.

MAJVER = 2
MINVER = 1
ABIVER = 5.1

# -- Options -------------------------------------------------------------------

# The interpreter is fastest with Clang 19 or later.
CC = clang
CCOPT = -O2 -fomit-frame-pointer
CCDEBUG =
CCWARN = -Wall

# mixed:   static and shared library, executable with the static one
# static:  static library and executable
# dynamic: shared library, executable which needs it
BUILDMODE = mixed

# Features:
#   -DLUAJIT_DISABLE_FFI          no FFI library
#   -DLUAJIT_ENABLE_LUA52COMPAT   Lua 5.2 features which may break Lua 5.1 code
#   -DLUAJIT_DISABLE_HOOKS        no debug.sethook(), no profiler. Only makes the
#                                 executable smaller without tail calls
#   -DLUAJIT_UNPACKED_IMAGES      do not compress the parts written in Lua: larger,
#                                 but the first chunk compiles some ms earlier
#   -DLUAJIT_CALLBACK_SLOTS=n     FFI callbacks of a process: 32, 64, 128 or 256
# Debugging:
#   -DLUAJIT_USE_SYSMALLOC        realloc() instead of the built-in allocator
#   -DLUAJIT_USE_VALGRIND         support for Valgrind, needs its headers
#   -DLUA_USE_APICHECK            check the arguments of the Lua/C API
#   -DLUA_USE_ASSERT              check everything
XCFLAGS =

# WebAssembly: size of the C stack in linear memory. LJ_MAX_CCALLS depends on it.
# Link programs which use libluajit.a with the same size or more.
WASM_STACK_SIZE = 1048576

# Cross compilation:
#   make HOST_CC=gcc CC=gcc CROSS=aarch64-linux-gnu-
#   make HOST_CC=clang CC=clang CROSS=x86_64-w64-mingw32- TARGET_SYS=Windows
#   make HOST_CC=clang CC=emcc
#   make HOST_CC=clang CC="clang --target=wasm32-wasip1 --sysroot=..."
CROSS =
HOST_CC = $(CC)

# Further flags: CFLAGS LDFLAGS LIBS for both, HOST_* and TARGET_* for one side:
# TARGET_CFLAGS TARGET_LDFLAGS TARGET_SHLDFLAGS TARGET_LIBS TARGET_FLAGS (all steps).

# V=1 shows the commands.
Q = $(if $(V),,@)
E = @echo

# -- Host and target -----------------------------------------------------------

HOST_SYS := $(shell uname -s)
ifneq (,$(findstring MINGW,$(HOST_SYS))$(findstring MSYS,$(HOST_SYS)))
  HOST_SYS := Windows
endif

INCLUDES = -I. -Iinclude -Ibuild
CCOPTIONS = $(CCDEBUG) $(CCOPT) $(CCWARN) $(XCFLAGS) $(CFLAGS)
LDOPTIONS = $(CCDEBUG) $(LDFLAGS)

STATIC_CC = $(CROSS)$(CC)
DYNAMIC_CC = $(CROSS)$(CC) -fPIC
TARGET_CC = $(STATIC_CC)
# Compiler for the objects of the shared library. Empty: they are the same.
TARGET_DYNCC = $(DYNAMIC_CC)
TARGET_LD = $(CROSS)$(CC)
TARGET_AR = $(CROSS)ar rcs
TARGET_STRIP = $(CROSS)strip

TARGET_LIBPATH = $(or $(PREFIX),/usr/local)/$(or $(MULTILIB),lib)
TARGET_SONAME = libluajit-$(ABIVER).so.$(MAJVER)
TARGET_DYLIBPATH = $(TARGET_LIBPATH)/libluajit-$(ABIVER).$(MAJVER).dylib

TARGET_XCFLAGS = $(INCLUDES) -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE -U_FORTIFY_SOURCE
TARGET_XLDFLAGS =
TARGET_XSHLDFLAGS = -shared -fPIC -Wl,-soname,$(TARGET_SONAME)
TARGET_XLIBS = -lm
TARGET_ACFLAGS = $(CCOPTIONS) $(TARGET_XCFLAGS) $(TARGET_FLAGS) $(TARGET_CFLAGS)
TARGET_ALDFLAGS = $(LDOPTIONS) $(TARGET_XLDFLAGS) $(TARGET_FLAGS) $(TARGET_LDFLAGS)
TARGET_ASHLDFLAGS = $(LDOPTIONS) $(TARGET_XSHLDFLAGS) $(TARGET_FLAGS) $(TARGET_SHLDFLAGS)
TARGET_ALIBS = $(TARGET_XLIBS) $(LIBS) $(TARGET_LIBS)

# The defines in core/arch.h tell what the target is.
TARGET_DEFS := $(shell $(TARGET_CC) $(TARGET_ACFLAGS) -E core/arch.h -dM)
ifneq (,$(findstring LJ_TARGET_X64 1,$(TARGET_DEFS)))
  TARGET_ARCH = x64
else ifneq (,$(findstring LJ_TARGET_ARM64 1,$(TARGET_DEFS)))
  TARGET_ARCH = arm64
else ifneq (,$(findstring LJ_TARGET_WASM 1,$(TARGET_DEFS)))
  TARGET_ARCH = wasm32
else
  $(error Unsupported target architecture)
endif

# $(call ccflag,flags): the flags, if the target compiler supports them.
ccflag = $(shell $(TARGET_CC) -Werror $(1) -o /dev/null -c -x c /dev/null 2>/dev/null && echo '$(1)')

ifeq (arm64,$(TARGET_ARCH))
  # Out-of-range FP to integer conversions must do what the hardware does.
  FLOAT_CFLAGS := -ffp-contract=off $(call ccflag,-fno-strict-float-cast-overflow)
  TARGET_XCFLAGS += $(FLOAT_CFLAGS)
endif
ifeq (wasm32,$(TARGET_ARCH))
  TARGET_XCFLAGS += -mbulk-memory -mnontrapping-fptoint -msign-ext
endif

ifneq (,$(filter-out /usr/local,$(PREFIX)))
  TARGET_XCFLAGS += -DLUA_ROOT=\"$(PREFIX)\"
endif
ifneq (,$(MULTILIB))
  TARGET_XCFLAGS += -DLUA_MULTILIB=\"$(MULTILIB)\"
endif
ifneq (,$(LMULTILIB))
  TARGET_XCFLAGS += -DLUA_LMULTILIB=\"$(LMULTILIB)\"
endif
ifneq (,$(INSTALL_LJLIBD))
  TARGET_XCFLAGS += -DLUA_LJDIR=\"$(INSTALL_LJLIBD)\"
endif

LUAJIT_T = luajit
LUAJIT_A = libluajit.a
LUAJIT_SO = libluajit.so

ifeq (wasm32,$(TARGET_ARCH))
  TARGET_SYS = Wasm
else
  TARGET_SYS ?= $(HOST_SYS)
endif

ifeq (Wasm,$(TARGET_SYS))
  TARGET_STRIP = @:
  BUILDMODE = static
  TARGET_XCFLAGS += -DLUAJIT_WASM_STACK_SIZE=$(WASM_STACK_SIZE)
  # Use native exception handling for setjmp() and longjmp().
  ifneq (,$(findstring __EMSCRIPTEN__ ,$(TARGET_DEFS)))
    TARGET_AR = emar rcs
    TARGET_XCFLAGS += -sSUPPORT_LONGJMP=wasm
    # The optimization level of the linker also controls wasm-opt.
    TARGET_XLDFLAGS += -sSUPPORT_LONGJMP=wasm -sSTACK_SIZE=$(WASM_STACK_SIZE) \
      -sALLOW_MEMORY_GROWTH -sMAXIMUM_MEMORY=4GB -sEXIT_RUNTIME $(filter -O%,$(CCOPT))
    # The luajit executable is a script for Node.js.
    LUAJIT_XLDFLAGS = -sEXECUTABLE -sALLOW_TABLE_GROWTH -sENVIRONMENT=node -sNODERAWFS -sNODE_HOST_ENV
  else
    TARGET_AR = llvm-ar rcs
    TARGET_XCFLAGS += -mllvm -wasm-enable-sjlj -D_WASI_EMULATED_SIGNAL
    TARGET_XLDFLAGS += -Wl,--stack-first -Wl,-z,stack-size=$(WASM_STACK_SIZE)
    TARGET_XLIBS += -lsetjmp -lwasi-emulated-signal
    LUAJIT_T = luajit.wasm
  endif
else ifeq (Windows,$(TARGET_SYS))
  TARGET_STRIP += --strip-unneeded
  TARGET_XSHLDFLAGS = -shared -Wl,--out-implib,libluajit-$(ABIVER).dll.a
  # Room for the same nesting of calls as on other systems. Only used for the
  # executable. Programs using the DLL get errors sooner with a smaller stack.
  TARGET_XLDFLAGS += -Wl,--stack,16777216
  TARGET_DYNCC =
  LUAJIT_T = luajit.exe
  LUAJIT_SO = lua51.dll
  # C modules need lua51.dll, so an executable without it cannot load them.
  ifneq (static,$(BUILDMODE))
    BUILDMODE = dynamic
    TARGET_XCFLAGS += -DLUA_BUILD_AS_DLL
  endif
else
  TARGET_XCFLAGS += $(call ccflag,-fno-stack-protector)
  ifneq (,$(filter Darwin iOS,$(TARGET_SYS)))
    TARGET_STRIP += -x
    TARGET_XSHLDFLAGS = -dynamiclib -undefined dynamic_lookup -fPIC -install_name $(TARGET_DYLIBPATH) \
      -compatibility_version $(MAJVER).$(MINVER) -current_version $(MAJVER).$(MINVER).255
    TARGET_DYNCC =
    ifeq (Darwin,$(TARGET_SYS))
      ifeq (,$(MACOSX_DEPLOYMENT_TARGET))
        $(error missing: export MACOSX_DEPLOYMENT_TARGET=XX.YY)
      endif
      TARGET_XCFLAGS += -DLUAJIT_UNWIND_EXTERNAL
    else ifeq (arm64,$(TARGET_ARCH))
      TARGET_XCFLAGS += -fno-omit-frame-pointer
    endif
  else
    ifeq (,$(findstring LJ_NO_UNWIND 1,$(TARGET_DEFS)))
      # Does the compiler always make unwind tables? Must look at machine code,
      # even with link-time optimization.
      TARGET_UNWIND := $(shell exec 2>/dev/null; mkdir -p build; \
        echo 'extern void b(void);int a(void){b();return 0;}' | \
        $(TARGET_CC) -fno-lto -c -x c - -o build/unwind.o && \
        grep -qa -e eh_frame -e __unwind_info build/unwind.o && echo yes)
      ifeq (yes,$(TARGET_UNWIND))
        TARGET_XCFLAGS += -DLUAJIT_UNWIND_EXTERNAL
      endif
    endif
    TARGET_XLDFLAGS += -Wl,-E
    ifeq (Linux,$(TARGET_SYS))
      # Don't pad the code to page boundaries in the file.
      TARGET_XLDFLAGS += -Wl,-z,noseparate-code
      TARGET_XSHLDFLAGS += -Wl,-z,noseparate-code
      TARGET_XLIBS += -ldl
    endif
  endif
endif

ifneq (,$(CCDEBUG))
  TARGET_STRIP = @:
endif

ifeq (static,$(BUILDMODE))
  TARGET_DYNCC =
  LUAJIT_DEP = $(LUAJIT_A)
else ifeq (dynamic,$(BUILDMODE))
  ifneq (Windows,$(TARGET_SYS))
    TARGET_CC = $(DYNAMIC_CC)
    ifeq (,$(filter Darwin iOS,$(TARGET_SYS)))
      ifneq (,$(filter-out /usr /usr/local,$(PREFIX)))
        TARGET_XLDFLAGS += -Wl,-rpath,$(TARGET_LIBPATH)
      endif
    endif
  endif
  TARGET_DYNCC =
  LUAJIT_DEP = $(LUAJIT_SO)
else
  LUAJIT_DEP = $(LUAJIT_A) $(LUAJIT_SO)
endif

HOST_ACFLAGS = $(CCOPTIONS) $(INCLUDES) $(HOST_XCFLAGS) $(HOST_CFLAGS) \
  -DLUAJIT_TARGET=LUAJIT_ARCH_$(TARGET_ARCH)
HOST_ALDFLAGS = $(LDOPTIONS) $(HOST_LDFLAGS)
ifneq ($(HOST_SYS),$(TARGET_SYS))
  HOST_OS_Windows = WINDOWS
  HOST_OS_Linux = LINUX
  HOST_OS_Darwin = OSX
  HOST_OS_iOS = OSX -DLUAJIT_TARGET_IPHONE=1
  HOST_XCFLAGS = -DLUAJIT_OS=LUAJIT_OS_$(or $(HOST_OS_$(TARGET_SYS)),OTHER)
endif

# -- Files ---------------------------------------------------------------------

# The order gives the IDs of the library functions.
LIB_C = $(patsubst %,lib/%.c,base math bit string table io os package debug jit ffi buffer)

# These need special flags and are not part of the amalgamation.
VM_C = vm/interp.c vm/vmcall.c ffi/ccallback_entry.c
WASM_C = ffi/ccall_wasm.c ffi/ccall_wasm_none.c

CORE_C := $(filter-out $(VM_C) $(WASM_C),$(sort $(wildcard $(patsubst %,%/*.c,core vm compile ffi text api lib))))
CORE_O = $(CORE_C:%.c=build/%.o)
LUAJIT_LIB_O = $(VM_C:%.c=build/%.o) $(CORE_O)
ifeq (Wasm,$(TARGET_SYS))
  LUAJIT_LIB_O += $(WASM_C:%.c=build/%.o)
endif
LUAJIT_O = build/cli/luajit.o
ALL_O = $(LUAJIT_LIB_O) $(LUAJIT_O)

BUILDVM = build/host/buildvm
BUILDVM_O = build/host/buildvm.o
GEN_H = $(patsubst %,build/gen/%.h,bcdef ffdef libdef rawbc)

# -- Commands ------------------------------------------------------------------

# The interpreter relies on type punning. The other options only improve its
# speed. The ones for Clang are ignored by other compilers:
# - No vectorizing or unrolling of loops, since they are usually very short.
# - No merging of 32 bit stores to TValues, since this stalls later loads.
# - No merging of the instruction dispatch at the end of handlers.
# - Alignment of handlers and branches.
# Always optimize for speed, even if CCOPT is set to -Os or -Oz.
VM_CFLAGS := -O2 -fno-strict-aliasing -fomit-frame-pointer
ifneq (,$(findstring clang,$(shell $(TARGET_CC) --version 2>/dev/null)))
  VM_CFLAGS += $(call ccflag,-fno-vectorize -fno-slp-vectorize)
  VM_CFLAGS += $(call ccflag,-fno-unroll-loops)
  VM_CFLAGS += $(call ccflag,-mllvm -disable-loop-idiom-memset -mllvm -disable-loop-idiom-memcpy)
  VM_CFLAGS += $(call ccflag,-mllvm -combiner-store-merging=false)
  VM_CFLAGS += $(call ccflag,-mllvm -enable-tail-merge=0)
endif
VM_CFLAGS += $(call ccflag,-falign-functions=32)
VM_CFLAGS += $(call ccflag,-fcf-protection=none)
ifeq (x64,$(TARGET_ARCH))
  VM_CFLAGS += $(call ccflag,-mbranches-within-32B-boundaries)
endif
# The flags above are lost with link-time optimization.
VM_CFLAGS += -fno-lto

# The entry points for FFI callbacks access the stack of the caller, so
# sanitizers must be off.
CALLBACK_CFLAGS = -fno-sanitize=all
ifeq (Windows,$(TARGET_SYS))
  CALLBACK_CFLAGS += -fms-extensions
endif

DEPFLAGS = -MMD -MP -MF $(1:.o=.d) -MT $(1)
CC_ASM = $(TARGET_ACFLAGS) -Wno-unused-command-line-argument -c

# $(call compile,compiler,output,input,extra flags)
compile = $(1) $(TARGET_ACFLAGS) $(4) $(call DEPFLAGS,$(2)) -c -o $(2) $(3)
compile_enter = $(call compile,$(1),$(2),$(3),$(4) -fno-lto)

UNWIND_EXTERNAL := $(findstring LUAJIT_UNWIND_EXTERNAL,$(TARGET_XCFLAGS))

# External unwinding: replace the unwind tables of the compiler with much
# smaller ones. See host/ehpack.awk. Turn this off with EHPACK= to get exact
# backtraces from a debugger or a profiler for every instruction.
AWK ?= awk
ifneq (,$(UNWIND_EXTERNAL))
ifneq (Darwin,$(TARGET_SYS))
ifeq (x64,$(TARGET_ARCH)$(CCDEBUG))
  EHPACK ?= $(if $(shell $(AWK) 'BEGIN { print 1 }' 2>/dev/null),host/ehpack.awk)
  EHPACK := $(EHPACK)
endif
endif
endif
ifneq (,$(EHPACK))
  compile = $(1) $(TARGET_ACFLAGS) $(4) $(call DEPFLAGS,$(2)) -fno-lto -S -o $(2:.o=.s.tmp) $(3) && \
    $(AWK) -f $(EHPACK) $(2:.o=.s.tmp) >$(2:.o=.s) && \
    $(1) $(CC_ASM) $(4) -o $(2) $(2:.o=.s)
endif

# External unwinding: replace the personality routine in the output of the
# compiler. This also covers the DW.ref.* symbols (ELF) and the additional
# underscore (Mach-O). See the comments in vm/vmcall.c.
ifneq (,$(UNWIND_EXTERNAL))
ifeq (,$(findstring LUAJIT_UNWIND_INTERNAL,$(TARGET_ACFLAGS)))
  compile_enter = $(1) $(TARGET_ACFLAGS) $(4) $(call DEPFLAGS,$(2)) -fexceptions -fno-lto -S -o $(2:.o=.s.tmp) $(3) && \
    sed -e 's/__gcc_personality_v0/lj_err_unwind_dwarf/g' $(2:.o=.s.tmp) >$(2:.o=.s) && \
    { grep -q lj_err_unwind_dwarf $(2:.o=.s) || \
      { echo "Error: no personality routine in the compiler output for $(3)." \
             "Try XCFLAGS=-DLUAJIT_UNWIND_INTERNAL" >&2; false; }; } && \
    $(1) $(CC_ASM) -fno-lto -o $(2) $(2:.o=.s)
endif
endif
# Structured exception handling is an extension.
ifeq (Windows,$(TARGET_SYS))
  compile_enter = $(call compile,$(1),$(2),$(3),$(4) -fms-extensions -fno-lto)
endif

# $(call compile_all,compile,flags): the object files for both libraries.
define compile_all
$(E) "CC        $@"
$(Q)mkdir -p $(@D)
$(if $(TARGET_DYNCC),$(Q)$(call $(1),$(TARGET_DYNCC),$(@:.o=_dyn.o),$<,-DLUA_CORE $(2)))
$(Q)$(call $(1),$(TARGET_CC),$@,$<,-DLUA_CORE $(2))
endef

# -- Targets -------------------------------------------------------------------

all: $(LUAJIT_T)

amalg:
	$(MAKE) all CORE_O=build/amalg.o

clean:
	rm -rf build
	rm -f luajit luajit.exe luajit.wasm libluajit.a libluajit.so lua51.dll libluajit-*.dll.a \
	  include/luajit.h jit/vmdef.lua

# Compile the parts of the libraries which are written in Lua.
libbc:
	./$(LUAJIT_T) host/genlibbc.lua host/buildvm_libbc.h $(LIB_C)
	$(MAKE) all

# The bytecode of the parts written in Lua is committed, so that a C compiler is
# enough for a build. Use "make privatebc" after changing the Lua source. Set
# PRIVATE_LUA to another LuaJIT 2.1 if the current compiler is broken.
PRIVATE_LUA = ./$(LUAJIT_T)

privatebc:
	$(PRIVATE_LUA) ../compiler/build.lua compile/compile_bc.h
	$(PRIVATE_LUA) ../cparse/build.lua ffi/cparse_bc.h
	$(MAKE) all

checkbc:
	./$(LUAJIT_T) ../compiler/build.lua build/check.h
	cmp build/check.h compile/compile_bc.h
	./$(LUAJIT_T) ../cparse/build.lua build/check.h
	cmp build/check.h ffi/cparse_bc.h

.PHONY: all amalg clean libbc privatebc checkbc
.DELETE_ON_ERROR:

$(LUAJIT_A): $(LUAJIT_LIB_O)
	$(E) "AR        $@"
	$(Q)rm -f $@
	$(Q)$(TARGET_AR) $@ $^

$(LUAJIT_SO): $(LUAJIT_LIB_O)
	$(E) "DYNLINK   $@"
	$(Q)$(TARGET_LD) $(TARGET_ASHLDFLAGS) -o $@ $(if $(TARGET_DYNCC),$(^:.o=_dyn.o),$^) $(TARGET_ALIBS)
	$(Q)$(TARGET_STRIP) $@

$(LUAJIT_T): $(LUAJIT_O) $(LUAJIT_DEP) jit/vmdef.lua
	$(E) "LINK      $@"
	$(Q)$(TARGET_LD) $(TARGET_ALDFLAGS) $(LUAJIT_XLDFLAGS) -o $@ $(LUAJIT_O) $(firstword $(LUAJIT_DEP)) $(TARGET_ALIBS)
	$(Q)$(TARGET_STRIP) $@

# -- Objects -------------------------------------------------------------------

build/vm/interp.o: vm/interp.c
	$(call compile_all,compile,$(VM_CFLAGS))

build/vm/vmcall.o: vm/vmcall.c
	$(call compile_all,compile_enter)

build/ffi/ccallback_entry.o: ffi/ccallback_entry.c
	$(call compile_all,compile,$(CALLBACK_CFLAGS))

$(LUAJIT_O): cli/luajit.c
	$(E) "CC        $@"
	$(Q)mkdir -p $(@D)
	$(Q)$(call compile,$(STATIC_CC),$@,$<)

$(BUILDVM_O): build/%.o: %.c include/luajit.h
	$(E) "HOSTCC    $@"
	$(Q)mkdir -p $(@D)
	$(Q)$(HOST_CC) $(HOST_ACFLAGS) $(call DEPFLAGS,$@) -c -o $@ $<

build/%.o: %.c
	$(call compile_all,compile)

build/amalg.o: build/amalg.c
	$(call compile_all,compile)

$(ALL_O) build/amalg.o: | $(GEN_H) include/luajit.h

-include $(patsubst %.o,%.d,$(ALL_O) $(BUILDVM_O))

# -- Generated files -----------------------------------------------------------

GIT = git
GIT_DEP = $(wildcard ../.git/HEAD ../.git/refs/heads/*)

# Embed the time of the last commit as the version. Only touch luajit.h if it
# changes.
include/luajit.h: include/luajit.h.in $(GIT_DEP)
	$(E) "VERSION   $@"
	$(Q)mkdir -p build
	$(Q){ [ -e ../.git ] && $(GIT) show -s --format=%ct || cat ../.relver; } >build/relver.txt 2>/dev/null || :
	$(Q)grep -q '^[0-9][0-9]*$$' build/relver.txt || { \
	  echo "warning: no version, since there is neither a git log nor a .relver file" >&2; \
	  echo ROLLING >build/relver.txt; }
	$(Q)sed -e '/^#error/d' -e "s/ROLLING/$$(cat build/relver.txt)/g" $< >build/luajit.h
	$(Q)cmp -s build/luajit.h $@ || cp build/luajit.h $@

build/amalg.c: $(CORE_C)
	$(E) "GEN       $@"
	$(Q)mkdir -p $(@D)
	$(Q){ echo '#define LJ_AMALG'; echo '#define _GNU_SOURCE'; printf '#include "%s"\n' $(CORE_C); } >$@

$(BUILDVM): $(BUILDVM_O)
	$(E) "HOSTLINK  $@"
	$(Q)$(HOST_CC) $(HOST_ALDFLAGS) -o $@ $^ $(LIBS) $(HOST_LIBS)

$(GEN_H): build/gen/%.h: $(BUILDVM) $(LIB_C)
	$(E) "BUILDVM   $@"
	$(Q)mkdir -p $(@D)
	$(Q)$(BUILDVM) $* $@ $(LIB_C)

jit/vmdef.lua: $(BUILDVM) $(LIB_C)
	$(E) "BUILDVM   $@"
	$(Q)$(BUILDVM) vmdef $@ $(LIB_C)
