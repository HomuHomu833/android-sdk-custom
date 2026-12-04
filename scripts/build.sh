#!/usr/bin/env bash
# Cross-build the SDK host tools for one target from the project builder/
# generates out of the sources' Android.bp. Run fetch-source.sh first.
# Env: PLATFORM (linux|bionic|macos|windows|bsd), TARGET, ARCH, ROOTDIR, OUT,
# JOBS, NDK_VERSION/NDK_REVISION, ANDROID_PLATFORM, PLATFORM_TOOLS_VERSION.
set -euo pipefail

ROOTDIR="${ROOTDIR:-$PWD}"
: "${PLATFORM:?set PLATFORM}" "${TARGET:?set TARGET}"
ARCH="${ARCH:-${TARGET%%-*}}"
OUT="${OUT:-$ROOTDIR/out}"
JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
BUILD_DIR="${BUILD_DIR:-$ROOTDIR/build}"
cd "$ROOTDIR"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

# cargo fetches crates for the Rust parts; its default 2 retries give up on a
# brief crates.io outage.
export CARGO_NET_RETRY="${CARGO_NET_RETRY:-10}"

# Re-run aria2c on any failure so transient GitHub 5xx recover (older aria2 lacks
# --retry-on-unknown). Args pass through, e.g. fetch --dir=/tmp -o f.zip URL.
fetch() {
  local i=0
  until aria2c --console-log-level=error --check-certificate=false \
               --max-tries=5 --retry-wait=2 --connect-timeout=15 \
               --allow-overwrite=true --auto-file-renaming=false "$@"; do
    i=$((i + 1)); [ "$i" -ge 5 ] && { echo "fetch: giving up after $i attempts" >&2; return 1; }
    echo "fetch: aria2c failed, retry $i/5 in 2s..." >&2; sleep 2
  done
}

# Unpack ARCHIVE into DEST, picking the tool from the extension.
unpack() {
  case "$1" in
    *.tar.gz|*.tgz) tar -xzf "$1" -C "$2" ;;
    *.tar.xz)       tar -xJf "$1" -C "$2" ;;
    *.tar.bz2)      tar -xjf "$1" -C "$2" ;;
    *.zip)          unzip -qq -o "$1" -d "$2" ;;
    *) echo "unpack: don't know how to unpack $1" >&2; return 1 ;;
  esac
}

# Download URL to ARCHIVE and unpack it into DEST (default: .). aria2c can't
# spot a truncated chunked download (it exits 0), and unpacking is the only
# integrity check, so the retry wraps both. Usage: fetch_unpack URL ARCHIVE [DEST]
fetch_unpack() {
  local url="$1" archive="$2" dest="${3:-.}" i=0
  mkdir -p "$dest"
  while :; do
    rm -f "$archive" "$archive.aria2"
    if fetch --dir="$(dirname "$archive")" -o "$(basename "$archive")" "$url" \
       && unpack "$archive" "$dest"; then
      rm -f "$archive"
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge 5 ] && { echo "fetch_unpack: $url still incomplete after $i attempts" >&2; return 1; }
    echo "fetch_unpack: $(basename "$archive") came down incomplete, retry $i/5 in $((5 * i))s..." >&2
    sleep $((5 * i))
  done
}

# --- toolchain selection (linux/bsd zig, bionic NDK clang, macos osxcross,
# windows llvm-mingw) --------------------------------------------------------
CROSS_CMAKE_EXTRA=()   # extra -D flags a platform may need (e.g. macOS sysroot)
SOONG_VARS=()          # --var flags for the builder's select()s
EXE_LDFLAGS_EXTRA=""   # appended to CMAKE_EXE_LINKER_FLAGS only (not shared libs)
CROSS_ASMFLAGS=""      # CMAKE_ASM_FLAGS (the C flags force-include C headers)
CROSS_CXXFLAGS_EXTRA=""  # appended to CMAKE_CXX_FLAGS only
# zig (linux/bsd): see patches/misc/libcxx_transitive.h.
case "$PLATFORM" in linux|bsd) CROSS_CXXFLAGS_EXTRA="-include $ROOTDIR/patches/misc/libcxx_transitive.h" ;; esac
case "$PLATFORM" in
  linux)
    TC=/opt/zig-as-llvm
    export ZIG_TARGET="$TARGET"
    # ppc64le glibc: clang's IEEE-128 long double makes libc++ call
    # glibc's __*ieee128 printf entries, which arrived in 2.32.
    case "$TARGET" in powerpc64le-*-gnu*) export ZIG_TARGET="$TARGET.2.32" ;; esac
    # overlay the musl libc source fixes onto zig's bundled musl (lib is a+w)
    [ -d "$ROOTDIR/patches/musl/zig" ] && cp -R "$ROOTDIR/patches/musl/zig/." /opt/zig/ || true
    # hexagon: in a static executable, thread-locals compiled with a dynamic
    # TLS model crash, and zig builds libc++abi as PIC. Its exception state
    # (__cxa_get_globals) is one, so every throw, std::uncaught_exceptions()
    # and std::cerr write (unitbuf) died. Give libc++abi's thread-locals the
    # initial-exec model there, which is what a static link resolves them to.
    for f in /opt/zig/lib/libcxxabi/src/cxa_exception_storage.cpp /opt/zig/lib/libcxxabi/src/cxa_thread_atexit.cpp; do
      [ -f "$f" ] && ! grep -q _SDK_TLS_IE "$f" || continue
      sed -i -e 's/^\(\s*\)static thread_local __cxa_eh_globals eh_globals;/\1_SDK_TLS_IE static thread_local __cxa_eh_globals eh_globals;/' \
             -e 's/^\(\s*\)__thread \(DtorList\* dtors = nullptr;\|bool dtors_alive = false;\)/\1_SDK_TLS_IE __thread \2/' \
             -e '0,/^#include/s//#if defined(__hexagon__)\n#define _SDK_TLS_IE __attribute__((tls_model("initial-exec")))\n#else\n#define _SDK_TLS_IE\n#endif\n#include/' "$f"
    done
    CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_LD="$TC/bin/ld"
    CROSS_AR="$TC/bin/ar"; CROSS_RANLIB="$TC/bin/ranlib"
    CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"
    SYSTEM_NAME=Linux
    # musl: fully static, needs the LFS aliases + ANDROID_HOST_MUSL. glibc: LFS
    # native, dynamic.
    case "$TARGET" in
      *musl*)
        # host_compat.h supplies GNU/bionic-isms musl omits (e.g. TEMP_FAILURE_RETRY);
        # patches/compat/musl has the <sys/cdefs.h> musl doesn't ship.
        CROSS_CFLAGS="-Wno-error=date-time -isystem $ROOTDIR/patches/compat/musl -include $ROOTDIR/patches/misc/host_compat.h -Doff64_t=off_t -Dmmap64=mmap -Dlseek64=lseek -Dpread64=pread -Dpwrite64=pwrite -Dftruncate64=ftruncate -Dfseeko64=fseeko -Dftello64=ftello -DANDROID_HOST_MUSL -static"
        CROSS_LDFLAGS="-static" ;;
      *)
        # strlcpy/strlcat: glibc declares them only from 2.38; force-include a shim
        # (HAVE_STRLCPY/HAVE_STRLCAT make deps yield to it).
        CROSS_CFLAGS="-Wno-error=date-time -D_GNU_SOURCE=1 -DHAVE_STRLCPY -DHAVE_STRLCAT -include $ROOTDIR/patches/misc/strl_compat.h"
        CROSS_LDFLAGS="-static-libstdc++ -static-libgcc" ;;
    esac
    # Thumb is converted as Soong's arm but has no Neon and takes no assembly;
    # the assembler needs the same defines, or BoringSSL's ARM-mode .S files
    # assemble as Thumb. (The CPUs Soong lacks altogether are handled in
    # builder/overlay/global.bp.)
    case "$TARGET" in
      thumb-*|thumbeb-*)
        CROSS_CFLAGS="$CROSS_CFLAGS -DPNG_ARM_NEON_OPT=0 -DOPENSSL_NO_ASM"
        CROSS_ASMFLAGS="-DPNG_ARM_NEON_OPT=0 -DOPENSSL_NO_ASM" ;;
    esac
    # mips64 n64 and powerpc64 pick asm-generic/int-l64.h, typing __s64/__u64 as
    # 'long' and clashing with e2fsprogs. See patches/misc/force-int-ll64.h.
    case "$TARGET" in
      mips64-*abi64|mips64el-*abi64|powerpc64-*|powerpc64le-*)
        CROSS_CFLAGS="$CROSS_CFLAGS -include $ROOTDIR/patches/misc/force-int-ll64.h" ;;
    esac
    # x32: force local-exec TLS (lld can't relax R_X86_64_GOTTPOFF here; static so it fits).
    # hexagon: a dynamic-model thread_local calls __tls_get_addr through a PLT slot
    # nothing fills in a static executable, so abseil's hash seed jumped to 0.
    case "$TARGET" in
      *x32|hexagon-*) CROSS_CFLAGS="$CROSS_CFLAGS -ftls-model=local-exec" ;;
    esac
    ;;
  bionic)
    # Android host tools against bionic via the official NDK clang (own sysroot).
    # SYSTEM_NAME stays Linux so CMake uses our clang, not its NDK machinery.
    : "${NDK_VERSION:?set NDK_VERSION for the bionic build}"
    NDK_REVISION="${NDK_REVISION:-}"
    API="${ANDROID_PLATFORM:-24}"; [ "$TARGET" = riscv64-linux-android ] && API=35
    if [ "$API" -lt 24 ]; then
      echo "bionic build requires ANDROID_PLATFORM >= 24 (got $API)." >&2
      exit 1
    fi
    NDK_NAME="android-ndk-r${NDK_VERSION}${NDK_REVISION}"
    NDK_DIR="$ROOTDIR/$NDK_NAME"
    if [ ! -d "$NDK_DIR" ]; then
      log "Downloading official NDK ($NDK_NAME)"
      fetch_unpack "https://dl.google.com/android/repository/${NDK_NAME}-linux.zip" "$ROOTDIR/ndk.zip" "$ROOTDIR"
    fi
    TC="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64"
    CROSS_CC="$TC/bin/${TARGET}${API}-clang"; CROSS_CXX="${CROSS_CC}++"
    CROSS_LD="$TC/bin/ld"; CROSS_AR="$TC/bin/llvm-ar"; CROSS_RANLIB="$TC/bin/llvm-ranlib"
    CROSS_STRIP="$TC/bin/llvm-strip"; CROSS_OBJCOPY="$TC/bin/llvm-objcopy"
    SYSTEM_NAME=Linux
    # host_compat.h fills in what bionic below the newest API level lacks.
    CROSS_CFLAGS="-Wno-error=date-time -fno-sanitize=undefined -include $ROOTDIR/patches/misc/host_compat.h -static"
    # r30's libc.a carries Rust's libstd, so rust_eh_personality arrives both
    # from there and from our own Rust shim in libtermuxadb.a. Both are the same
    # routine out of two toolchains; let the linker keep the first.
    CROSS_LDFLAGS="-static -Wl,-z,max-page-size=16384 -Wl,--allow-multiple-definition"
    # arm/arm64 executables need an 8-word-aligned PT_TLS to clear bionic's TCB
    # slots, or the loader aborts with "executable's TLS segment is underaligned".
    # crtbegin only supplies that from API 29, so link our own copy into every
    # tool. Preprocessor-guarded, hence built unconditionally.
    log "Building bionic TLS alignment stub"
    mkdir -p "$BUILD_DIR"
    "$CROSS_CC" -c "$ROOTDIR/patches/misc/bionic_tls_align.S" -o "$BUILD_DIR/bionic_tls_align.o"
    EXE_LDFLAGS_EXTRA="$BUILD_DIR/bionic_tls_align.o"
    log "Building bionic madvise wrap for older kernel compatibility"
    "$CROSS_CC" -O2 -c "$ROOTDIR/patches/misc/bionic_wipeonfork_compat.c" -o "$BUILD_DIR/bionic_wipeonfork_compat.o"
    EXE_LDFLAGS_EXTRA="$EXE_LDFLAGS_EXTRA $BUILD_DIR/bionic_wipeonfork_compat.o -Wl,--wrap=madvise"
    # termux-usb shim: built into bionic adb/fastboot, inert until LIBUSB_TERMUX_IMPL=1.
    case "$TARGET" in
      aarch64-linux-android)    RUST_TARGET=aarch64-linux-android ;;
      armv7a-linux-androideabi) RUST_TARGET=armv7-linux-androideabi ;;
      i686-linux-android)       RUST_TARGET=i686-linux-android ;;
      x86_64-linux-android)     RUST_TARGET=x86_64-linux-android ;;
      *)                        RUST_TARGET="" ;;   # e.g. riscv64: no shim
    esac
    if [ -n "$RUST_TARGET" ]; then
      # CARGO_HOME must be writable (Rust is read-only under /opt).
      export CARGO_HOME="${CARGO_HOME:-$ROOTDIR/.cargo}"
      export "CARGO_TARGET_$(echo "$RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER=$CROSS_CC"
      log "Building libtermuxadb ($RUST_TARGET)"
      ( cd "$ROOTDIR/patches/termux/libtermuxadb" && cargo build --release --target "$RUST_TARGET" )
      TERMUXADB_A="$ROOTDIR/patches/termux/libtermuxadb/target/$RUST_TARGET/release/libtermuxadb.a"
      [ -f "$TERMUXADB_A" ] || { echo "termux shim: $TERMUXADB_A not built" >&2; exit 1; }
      SOONG_VARS+=(--var sdk:termux_usb=true)
      CROSS_CMAKE_EXTRA+=("-DTERMUXADB_LIB=$TERMUXADB_A")
    fi
    ;;
  bsd)
    # BSD host tools via zig-as-llvm (same wrappers as linux), all BSD targets.
    TC=/opt/zig-as-llvm
    export ZIG_TARGET="$TARGET"
    # ppc64le glibc: clang's IEEE-128 long double makes libc++ call
    # glibc's __*ieee128 printf entries, which arrived in 2.32.
    case "$TARGET" in powerpc64le-*-gnu*) export ZIG_TARGET="$TARGET.2.32" ;; esac
    [ -d "$ROOTDIR/patches/musl/zig" ] && cp -R "$ROOTDIR/patches/musl/zig/." /opt/zig/ || true
    CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_LD="$TC/bin/ld"
    CROSS_AR="$TC/bin/ar"; CROSS_RANLIB="$TC/bin/ranlib"
    CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"
    case "$(echo "$TARGET" | cut -d- -f2)" in
      freebsd) SYSTEM_NAME=FreeBSD ;;
      netbsd)  SYSTEM_NAME=NetBSD ;;
      openbsd) SYSTEM_NAME=OpenBSD ;;
    esac
    # host_compat.h supplies glibc/bionic-isms BSDs omit. XML_DEV_URANDOM: expat
    # can't link-test arc4random_buf under the zig BSD sysroots, so use /dev/urandom.
    CROSS_CFLAGS="-Wno-error=date-time -include $ROOTDIR/patches/misc/host_compat.h -isystem $ROOTDIR/patches/bsd-compat -DXML_DEV_URANDOM -Dfseeko64=fseeko -Dftello64=ftello"
    CROSS_LDFLAGS="-static-libstdc++ -static-libgcc"
    # OpenBSD's zig sysroot lacks <dev/usb/*>, so libusb's openbsd_usb.c needs the
    # vendored usb.h -- scoped, or it would shadow FreeBSD's/NetBSD's real one.
    case "$TARGET" in
      *-openbsd-*|*-openbsd) CROSS_CFLAGS="$CROSS_CFLAGS -isystem $ROOTDIR/patches/bsd-compat/openbsd" ;;
    esac
    # Per-arch SIMD/TLS, same as linux.
    case "$TARGET" in
      thumb-*|thumbeb-*)
        CROSS_CFLAGS="$CROSS_CFLAGS -DPNG_ARM_NEON_OPT=0 -DOPENSSL_NO_ASM"
        CROSS_ASMFLAGS="-DPNG_ARM_NEON_OPT=0 -DOPENSSL_NO_ASM" ;;
    esac
    case "$TARGET" in
      *x32) CROSS_CFLAGS="$CROSS_CFLAGS -ftls-model=local-exec" ;;
      # NetBSD's i386 libc (gcc-built, dynamic) assumes 16-byte stacks; LLVM gives 4
      # there, and SSE code in libc (arc4random) faults on it. Realign on entry too,
      # zig's startup code does not hand main a 16-byte stack.
      x86-netbsd-*) CROSS_CFLAGS="$CROSS_CFLAGS -mstack-alignment=16 -mstackrealign" ;;
    esac
    ;;
  macos)
    # macOS host tools via osxcross (cctools + clang wrappers); zig segfaults on Darwin.
    TC=/opt/osxcross
    export PATH="$TC/bin:$PATH"
    case "$TARGET" in
      arm64e-*)          OSX_ARCH=arm64e ;;   # distinct PAC ABI, not arm64
      aarch64-*|arm64-*) OSX_ARCH=arm64 ;;
      x86_64h-*)         OSX_ARCH=x86_64h ;;  # Haswell+ x86_64 slice
      x86_64-*)          OSX_ARCH=x86_64 ;;
      *) echo "Unsupported macOS arch in TARGET='$TARGET'" >&2; exit 1 ;;
    esac
    # wrapper names carry the SDK's darwin version; glob the prefix.
    CCWRAP="$(ls "$TC/bin/${OSX_ARCH}-apple-darwin"*-clang 2>/dev/null | head -n1 || true)"
    [ -n "$CCWRAP" ] || { echo "osxcross clang wrapper for $OSX_ARCH not found in $TC/bin" >&2; exit 1; }
    HOST="$(basename "${CCWRAP%-clang}")"
    CROSS_CC="$TC/bin/${HOST}-clang"; CROSS_CXX="$TC/bin/${HOST}-clang++"
    CROSS_LD="$TC/bin/${HOST}-ld"; CROSS_AR="$TC/bin/${HOST}-ar"
    CROSS_RANLIB="$TC/bin/${HOST}-ranlib"; CROSS_STRIP="$TC/bin/${HOST}-strip"
    CROSS_OBJCOPY=""                  # cctools ships no objcopy; unused here
    SYSTEM_NAME=Darwin
    CROSS_CFLAGS="-Wno-error=date-time -include $ROOTDIR/patches/misc/host_compat.h -D_LIBCPP_DISABLE_AVAILABILITY"
    CROSS_LDFLAGS=""
    # osxcross' LLVM leaves arm64e objects without a pointer-auth ABI version,
    # which ld64 notes for every object it links against the SDK's versioned
    # libraries; the result is the same unversioned binary either way.
    [ "$OSX_ARCH" = arm64e ] && CROSS_LDFLAGS="-Wl,-w"
    # Point CMake's Apple support at the osxcross SDK + pin arch/deployment target.
    SDKROOT="$(ls -d "$TC/SDK/MacOSX"*.sdk 2>/dev/null | head -n1 || true)"
    CROSS_CMAKE_EXTRA=(-DCMAKE_OSX_ARCHITECTURES="$OSX_ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
    [ -n "$SDKROOT" ] && CROSS_CMAKE_EXTRA+=(-DCMAKE_OSX_SYSROOT="$SDKROOT")
    # shim cctools libtool under the plain name, in case a step shells out to it.
    LIBTOOLBIN="$(ls "$TC/bin/${OSX_ARCH}-apple-darwin"*-libtool 2>/dev/null | head -n1 || true)"
    if [ -n "$LIBTOOLBIN" ]; then
      mkdir -p "$BUILD_DIR/.macos-shims"; ln -sf "$LIBTOOLBIN" "$BUILD_DIR/.macos-shims/libtool"
      export PATH="$BUILD_DIR/.macos-shims:$PATH"
    fi
    ;;
  windows)
    # Windows host tools via llvm-mingw (clang + lld targeting ucrt mingw-w64).
    TC=/opt/llvm-mingw
    CROSS_CC="$TC/bin/${TARGET}-clang"; CROSS_CXX="$TC/bin/${TARGET}-clang++"
    CROSS_LD="$TC/bin/${TARGET}-ld"; CROSS_AR="$TC/bin/${TARGET}-ar"
    CROSS_RANLIB="$TC/bin/${TARGET}-ranlib"; CROSS_STRIP="$TC/bin/${TARGET}-strip"
    CROSS_OBJCOPY="$TC/bin/${TARGET}-objcopy"
    SYSTEM_NAME=Windows
    CROSS_CFLAGS="-Wno-error=date-time -include $ROOTDIR/patches/misc/host_compat.h"
    # arm64ec carries x86_64's macros, so bundled libraries reach for x86 intrinsics
    # and asm the ARM backend cannot build; take each one's own opt-out.
    case "$TARGET" in
      arm64ec-*) CROSS_CFLAGS="$CROSS_CFLAGS -DOPENSSL_NO_SSE2_FOR_TESTING -DZSTD_NO_INTRINSICS" ;;
    esac
    # Static libstdc++/libgcc + whole-archive libwinpthread (keeps its TLS/thread-exit
    # callbacks) so the .exe tools need no mingw DLLs.
    CROSS_LDFLAGS="-static-libstdc++ -static-libgcc"
    # aarch64/arm64ec drop only --whole-archive: llvm-mingw builds that winpthreads
    # -marm64x and lld rejects the ARM64X members it force-loads. -Bstatic stays, or
    # -lwinpthread would pick libwinpthread.dll.a and make-sdk.sh deletes that DLL.
    # It also stays on to the end: modules linked with -static (mke2fs, make_f2fs,
    # newer aapt2) make clang drop its own -Bstatic around -lc++, which under a
    # trailing -Bdynamic picked libc++.dll.a. Windows' own libraries are .a
    # import archives, so they link the same either way.
    case "$TARGET" in
      aarch64-*|arm64ec-*) CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-Bstatic -lwinpthread" ;;
      *) CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-Bstatic,--whole-archive -lwinpthread -Wl,--no-whole-archive" ;;
    esac
    # Reserve an 8 MiB main-thread stack, as Linux gives, instead of Windows'
    # 1 MiB. dmtracedump keeps two or three TraceData structs on the stack
    # (32768-entry arrays each), which is over 1 MiB with 64-bit pointers: the
    # x86_64 build overflowed on every trace. Official only shipped it 32-bit.
    CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,--stack,8388608"
    ;;
  *) echo "Unknown/unsupported PLATFORM='$PLATFORM'" >&2; exit 1 ;;
esac
# zig cc turns UBSan on for unoptimized code, and some upstream modules build
# at -O0 (dmtracedump), so they trapped where the official tools run fine
# ("left shift of negative value" in read2LE). Keep it off, as bionic does.
case "$PLATFORM" in
  linux|bsd) CROSS_CFLAGS="$CROSS_CFLAGS -fno-sanitize=undefined" ;;
esac
export CROSS_CC CROSS_CXX CROSS_LD CROSS_AR CROSS_RANLIB CROSS_STRIP CROSS_OBJCOPY CROSS_LDFLAGS

# Linux and BSD: replace libc's malloc with mimalloc in every executable. musl's
# takes a global lock, so threaded tools like aapt2 crawl on it.
MIMALLOC_VERSION=2.2.4
case "$PLATFORM-${TARGET%%-*}" in
  *-sparc64) ;;
  linux-*|bsd-*)
    MI_SRC="$BUILD_DIR/mimalloc-$MIMALLOC_VERSION"
    if [ ! -f "$MI_SRC/src/static.c" ]; then
      log "Fetching mimalloc $MIMALLOC_VERSION"
      fetch_unpack "https://github.com/microsoft/mimalloc/archive/refs/tags/v$MIMALLOC_VERSION.tar.gz" \
        "$BUILD_DIR/mimalloc.tar.gz" "$BUILD_DIR"
    fi
    log "Building mimalloc"
    "$CROSS_CC" -O2 -DNDEBUG -DMI_MALLOC_OVERRIDE -Wno-date-time -fno-sanitize=undefined -ftls-model=local-exec \
      -I"$MI_SRC/include" -c "$MI_SRC/src/static.c" -o "$BUILD_DIR/mimalloc.o"
    EXE_LDFLAGS_EXTRA="$EXE_LDFLAGS_EXTRA $BUILD_DIR/mimalloc.o" ;;
esac

ADBMDNS_RUST_TARGET=""
case "$PLATFORM" in
  bionic)
    case "$TARGET" in
      aarch64-linux-android)    ADBMDNS_RUST_TARGET=aarch64-linux-android ;;
      armv7a-linux-androideabi) ADBMDNS_RUST_TARGET=armv7-linux-androideabi ;;
      i686-linux-android)       ADBMDNS_RUST_TARGET=i686-linux-android ;;
      x86_64-linux-android)     ADBMDNS_RUST_TARGET=x86_64-linux-android ;;
    esac ;;
  macos)
    case "$TARGET" in
      x86_64-*|x86_64h-*)  ADBMDNS_RUST_TARGET=x86_64-apple-darwin ;;
      arm64-*|aarch64-*)   ADBMDNS_RUST_TARGET=aarch64-apple-darwin ;;
      # arm64e: no rust-std (distinct PAC ABI); falls through to openscreen.
    esac ;;
  windows)
    case "$TARGET" in
      x86_64-w64-mingw32)  ADBMDNS_RUST_TARGET=x86_64-pc-windows-gnu ;;
      i686-w64-mingw32)    ADBMDNS_RUST_TARGET=i686-pc-windows-gnu ;;
      aarch64-w64-mingw32) ADBMDNS_RUST_TARGET=aarch64-pc-windows-gnullvm ;;
    esac ;;
  linux)
    case "$TARGET" in
      x86_64-linux-gnu)       ADBMDNS_RUST_TARGET=x86_64-unknown-linux-gnu ;;
      x86_64-linux-musl)      ADBMDNS_RUST_TARGET=x86_64-unknown-linux-musl ;;
      aarch64-linux-gnu)      ADBMDNS_RUST_TARGET=aarch64-unknown-linux-gnu ;;
      aarch64-linux-musl)     ADBMDNS_RUST_TARGET=aarch64-unknown-linux-musl ;;
      x86-linux-gnu)          ADBMDNS_RUST_TARGET=i686-unknown-linux-gnu ;;
      x86-linux-musl)         ADBMDNS_RUST_TARGET=i686-unknown-linux-musl ;;
      riscv64-linux-gnu)      ADBMDNS_RUST_TARGET=riscv64gc-unknown-linux-gnu ;;
      riscv64-linux-musl)     ADBMDNS_RUST_TARGET=riscv64gc-unknown-linux-musl ;;
      s390x-linux-gnu)        ADBMDNS_RUST_TARGET=s390x-unknown-linux-gnu ;;
      powerpc64le-linux-musl) ADBMDNS_RUST_TARGET=powerpc64le-unknown-linux-musl ;;
      loongarch64-linux-gnu)  ADBMDNS_RUST_TARGET=loongarch64-unknown-linux-gnu ;;
      loongarch64-linux-musl) ADBMDNS_RUST_TARGET=loongarch64-unknown-linux-musl ;;
      arm-linux-gnueabi)      ADBMDNS_RUST_TARGET=arm-unknown-linux-gnueabi ;;
      arm-linux-gnueabihf)    ADBMDNS_RUST_TARGET=arm-unknown-linux-gnueabihf ;;
      arm-linux-musleabi)     ADBMDNS_RUST_TARGET=arm-unknown-linux-musleabi ;;
      arm-linux-musleabihf)   ADBMDNS_RUST_TARGET=arm-unknown-linux-musleabihf ;;
    esac ;;
esac

# Older adb releases predate the Rust bridge.
MDNS_CRATE="$ROOTDIR/src/adb/client/adbmdns"
if [ -n "$ADBMDNS_RUST_TARGET" ] && [ ! -f "$MDNS_CRATE/Cargo.toml" ]; then
  log "adb mDNS: no Rust bridge in these sources -> openscreen"
  ADBMDNS_RUST_TARGET=""
fi

if [ -n "$ADBMDNS_RUST_TARGET" ]; then
  RUST_SYSROOT="$(rustc --print sysroot 2>/dev/null || echo /opt/rust)"
  if [ ! -d "$RUST_SYSROOT/lib/rustlib/$ADBMDNS_RUST_TARGET" ]; then
    log "adb mDNS: rust-std for $ADBMDNS_RUST_TARGET not installed -> openscreen fallback"
    ADBMDNS_RUST_TARGET=""
  fi
fi

if [ -n "$ADBMDNS_RUST_TARGET" ]; then
  export CARGO_HOME="${CARGO_HOME:-$ROOTDIR/.cargo}"
  export "CARGO_TARGET_$(echo "$ADBMDNS_RUST_TARGET" | tr 'a-z-' 'A-Z_')_LINKER=$CROSS_CC"
  log "Building adb mDNS bridge / libzeroconf ($ADBMDNS_RUST_TARGET)"
  # *-pc-windows-gnu needs <triple>-dlltool on PATH. Only prepend for windows:
  # zig-as-llvm's bare cc/c++ would otherwise shadow the host compiler cargo uses
  # for proc-macros.
  MDNS_PATH="$PATH"; [ "$PLATFORM" = windows ] && MDNS_PATH="$TC/bin:$PATH"
  ( cd "$MDNS_CRATE" && PATH="$MDNS_PATH" cargo rustc --release --target "$ADBMDNS_RUST_TARGET" --crate-type staticlib )
  ADBMDNS_A="$MDNS_CRATE/target/$ADBMDNS_RUST_TARGET/release/libzeroconf.a"
  [ -f "$ADBMDNS_A" ] || { echo "adb mDNS bridge: $ADBMDNS_A not built" >&2; exit 1; }
  SOONG_VARS+=(--var sdk:rust_mdns=true)
  CROSS_CMAKE_EXTRA+=("-DADBMDNS_LIB=$ADBMDNS_A")
else
  log "adb mDNS: no Rust std for $TARGET -> openscreen fallback"
fi

# --- host protoc: AOSP's own aprotoc from the same protobuf tree -------------
# Generated code must match the libprotobuf it links against, so build the
# protoc of these very sources, with the build machine's clang.
HOST_BUILD="$BUILD_DIR/host"
PROTOC="$HOST_BUILD/cmake/bin/aprotoc"
if [ ! -x "$PROTOC" ]; then
  log "Building host protoc (aprotoc)"
  case "$(uname -m)" in
    x86_64)        HOST_ARCH=x86_64 ;;
    aarch64|arm64) HOST_ARCH=arm64 ;;
    *)             HOST_ARCH="$(uname -m)" ;;
  esac
  python3 -m builder --root "$ROOTDIR" --os linux_glibc --arch "$HOST_ARCH" \
    --tools aprotoc --var sdk:host_protoc=true --out "$HOST_BUILD/generated"
  cmake -GNinja -S "$HOST_BUILD/generated" -B "$HOST_BUILD/cmake" \
    -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
    -DCMAKE_ASM_COMPILER=clang
  ninja -C "$HOST_BUILD/cmake" -j"$JOBS" aprotoc
fi

# --- the SDK host tools -----------------------------------------------------
[ -n "${PLATFORM_TOOLS_VERSION:-}" ] && SOONG_VARS+=(--var "sdk:platform_tools_version=$PLATFORM_TOOLS_VERSION")

log "Generating CMake from Android.bp ($PLATFORM / $TARGET)"
python3 -m builder --root "$ROOTDIR" --platform "$PLATFORM" --triple "$TARGET" \
  "${SOONG_VARS[@]}" --out "$BUILD_DIR/generated"

log "Configuring SDK ($PLATFORM / $TARGET)"
# No CMAKE_BUILD_TYPE: the generated project carries Soong's -O2 and
# hardening flags (builder/overlay/global.bp).
cmake -GNinja \
  -S "$BUILD_DIR/generated" \
  -B "$BUILD_DIR/cmake" \
  -DCMAKE_SYSTEM_NAME="$SYSTEM_NAME" \
  -DCMAKE_CROSSCOMPILING=True \
  -DCMAKE_SYSTEM_PROCESSOR="$ARCH" \
  -DCMAKE_C_COMPILER="$CROSS_CC" \
  -DCMAKE_CXX_COMPILER="$CROSS_CXX" \
  -DCMAKE_ASM_COMPILER="$CROSS_CC" \
  -DCMAKE_LINKER="$CROSS_LD" \
  -DCMAKE_OBJCOPY="$CROSS_OBJCOPY" \
  -DCMAKE_AR="$CROSS_AR" \
  -DCMAKE_RANLIB="$CROSS_RANLIB" \
  -DCMAKE_STRIP="$CROSS_STRIP" \
  -DCMAKE_C_FLAGS="$CROSS_CFLAGS" \
  -DCMAKE_CXX_FLAGS="$CROSS_CFLAGS $CROSS_CXXFLAGS_EXTRA" \
  -DCMAKE_ASM_FLAGS="$CROSS_ASMFLAGS" \
  -DCMAKE_EXE_LINKER_FLAGS="$CROSS_LDFLAGS $EXE_LDFLAGS_EXTRA" \
  -DCMAKE_SHARED_LINKER_FLAGS="$CROSS_LDFLAGS" \
  -DPROTOC="$PROTOC" \
  "${CROSS_CMAKE_EXTRA[@]}"

log "Building"
ninja -C "$BUILD_DIR/cmake" -j"$JOBS"

# --- strip + stage ----------------------------------------------------------
# Every executable lands flat in bin/ (aapt2, adb, adb.exe, ...), which is
# where make-sdk.sh looks for them.
log "Stripping host tools"
for f in "$BUILD_DIR/cmake/bin"/*; do
  # cctools strip notes that stripping invalidates the (ad-hoc) code signature
  # of every Mach-O it touches; drop just that line.
  [ -f "$f" ] && "$CROSS_STRIP" "$f" 2> >(grep -v 'invalidate the code signature' >&2) || true
done

mkdir -p "$OUT"
rm -rf "$OUT/bin-$TARGET"
cp -R "$BUILD_DIR/cmake/bin" "$OUT/bin-$TARGET"
log "Done -> $OUT/bin-$TARGET"
