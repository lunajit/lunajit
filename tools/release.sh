#!/bin/sh
# Build the files of a release for one platform: release.sh <platform> <arch> [libc]
#   linux   x86-64|aarch64 gnu|musl   on such a machine
#   linux   x86-64|aarch64 android    needs ANDROID_NDK_HOME
#   windows x86-64|aarch64 gnu        needs llvm-mingw in PATH
#   freebsd x86-64|aarch64            needs SYSROOT, an unpacked base.txz, and lld
#   macos, ios, ios-simulator  x86-64|aarch64   on a Mac
#   web     wasm32                    needs what web/dist.sh needs
# CC is the compiler, clang by default. Leaves libluajit-<name>.tar.gz and
# luajit-<name>.tar.gz in dist/.
set -eu
[ $# -ge 2 ] || { sed -n '2,11s/^# //p' "$0" >&2; exit 2; }
platform=$1 arch=$2 libc=${3:-}
cd "$(dirname "$0")/.."
name=$platform-$arch${libc:+-$libc}
jobs=$(getconf _NPROCESSORS_ONLN)
host=${CC:-clang} cc=${CC:-clang} ar="ar rcs" pic=-fPIC bin=luajit
mkdir -p dist

package() {  # directory in dist/
  tar -C dist -czf "dist/$1.tar.gz" "$1"
  rm -rf "dist/$1"
}

# The Makefile wants the version on a Mac, for each target.
MACOSX_DEPLOYMENT_TARGET=11.0 make -C src clean
rm -rf "dist/libluajit-$name" "dist/luajit-$name"
mkdir -p "dist/luajit-$name"

if [ "$platform" = web ]; then
  make -C src -j"$jobs" HOST_CC="$host" CC=emcc
  # A script for Node.js, to use the VM without a browser.
  cp src/luajit "dist/luajit-$name/luajit.js"
  cp src/luajit.wasm "dist/luajit-$name/"
  cp -R src/jit "dist/luajit-$name/"
  sh web/dist.sh --vm "$PWD/src" "dist/libluajit-$name"
  package "libluajit-$name"
  package "luajit-$name"
  exit
fi

case $arch in
  x86-64) cpu=x86_64;;
  aarch64) cpu=aarch64;;
  *) echo "unknown architecture $arch" >&2; exit 2;;
esac
set -- BUILDMODE=static
case $platform-$libc in
  linux-gnu|linux-musl) ;;
  linux-android)
    ndk=$(echo "$ANDROID_NDK_HOME"/toolchains/llvm/prebuilt/*/bin)
    cc=$ndk/$cpu-linux-android21-clang ar="$ndk/llvm-ar rcs"
    set -- "$@" TARGET_SYS=Linux TARGET_STRIP="$ndk/llvm-strip";;
  windows-gnu)
    cc=$cpu-w64-mingw32-clang ar="$cpu-w64-mingw32-ar rcs" pic= bin=luajit.exe
    # Programs find the Lua API in the executable with GetProcAddress().
    set -- "$@" TARGET_SYS=Windows TARGET_STRIP="$cpu-w64-mingw32-strip" TARGET_LDFLAGS=-Wl,--export-all-symbols;;
  freebsd-)
    cc="$cc --target=$cpu-unknown-freebsd14 --sysroot=$SYSROOT -fuse-ld=lld" ar="${AR:-llvm-ar} rcs"
    set -- "$@" TARGET_SYS=FreeBSD TARGET_STRIP="${STRIP:-llvm-strip}";;
  macos-)
    export MACOSX_DEPLOYMENT_TARGET=11.0;;
  ios-|ios-simulator-)
    sdk=iphoneos triple=arm64-apple-ios13.0
    [ "$platform" = ios ] || sdk=iphonesimulator triple=$triple-simulator
    [ "$arch" = aarch64 ] || triple=x86_64-apple-ios13.0-simulator
    cc="xcrun --sdk $sdk clang -target $triple -isysroot $(xcrun --sdk "$sdk" --show-sdk-path)"
    set -- "$@" TARGET_SYS=iOS;;
  *) echo "unknown platform $platform $libc" >&2; exit 2;;
esac

make -C src -j"$jobs" HOST_CC="$host" CC="$host" STATIC_CC="$cc" TARGET_LD="$cc" TARGET_AR="$ar" CFLAGS=$pic "$@"
make -C lde clean
make -C lde CC="$cc" AR="$ar" CFLAGS="-O2 $pic"

lib=dist/libluajit-$name
mkdir -p "$lib/include" "$lib/lib"
cp src/include/*.h src/include/lua.hpp lde/lde_sym.h "$lib/include/"
cp src/libluajit.a lde/liblde.a lde/liblde_stub.a "$lib/lib/"
package "libluajit-$name"
case $platform in ios*) rm -rf "dist/luajit-$name"; exit;; esac
cp "src/$bin" "dist/luajit-$name/"
package "luajit-$name"
