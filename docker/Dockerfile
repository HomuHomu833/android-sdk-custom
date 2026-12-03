# CI's build image: the toolchains for every platform (zig for linux/bsd,
# llvm-mingw, osxcross; the NDK is fetched at run time). Scripts come from the
# bind-mounted checkout: docker run -v "$PWD:/work" -w /work -e PLATFORM=...
# -e TARGET=... -e TAG=... <image> bash -c 'scripts/fetch-source.sh && ...'
FROM ubuntu:24.04

ARG ZIG_VERSION=0.18.0-dev.349+d924f83bf
ARG LLVM_MINGW_VERSION=20261006
ARG REPO_OWNER=HomuHomu833
ARG MACOS_SDK_VERSION=26.1

ENV DEBIAN_FRONTEND=noninteractive
# python3: builder and genrules; clang/lld: the host aprotoc and cargo;
# bison/flex/m4: aidl; patch: patch-source.sh; autotools and the -dev libs
# (zlib1g-dev too): osxcross; file/unzip/xz/p7zip: make-sdk.sh; JRE: sdkmanager.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates aria2 xz-utils unzip zip p7zip-full git make cmake ninja-build \
        build-essential clang lld file tree patch openjdk-21-jre-headless \
        bison flex m4 python3 \
        autoconf automake libtool autoconf-archive pkg-config \
        zlib1g-dev libssl-dev libxml2-dev liblzma-dev libbz2-dev uuid-dev cpio bzip2 \
    && rm -rf /var/lib/apt/lists/*

# fetch: aria2c with retries (transient GitHub 5xx), no --retry-on-unknown
# dependence. build.sh defines an identical helper for standalone runs.
RUN printf '%s\n' '#!/bin/sh' \
    'i=0; until aria2c --console-log-level=error --check-certificate=false --max-tries=5 --retry-wait=2 --connect-timeout=15 --allow-overwrite=true --auto-file-renaming=false "$@"; do' \
    '  i=$((i+1)); [ "$i" -ge 5 ] && { echo "fetch: giving up after $i attempts" >&2; exit 1; }' \
    '  echo "fetch: aria2c failed, retry $i/5 in 2s..." >&2; sleep 2' \
    'done' > /usr/local/bin/fetch && chmod +x /usr/local/bin/fetch

# zig: cross C/C++ toolchain for the linux musl/gnu and bsd targets.
RUN arch="$(uname -m)"; \
    case "$arch" in \
        x86_64)        zig_arch="x86_64" ;; \
        aarch64)       zig_arch="aarch64" ;; \
        armv7l|armv8l) zig_arch="arm" ;; \
        riscv64)       zig_arch="riscv64" ;; \
        ppc64le)       zig_arch="powerpc64le" ;; \
        i686|i386)     zig_arch="x86" ;; \
        loongarch64)   zig_arch="loongarch64" ;; \
        s390x)         zig_arch="s390x" ;; \
        *) echo "WARNING: unsupported zig host arch '$arch'; skipping zig and zig-as-llvm"; touch /opt/.no-zig ;; \
    esac; \
    if [ ! -f /opt/.no-zig ]; then \
        case "$ZIG_VERSION" in \
            *dev*) zig_base="https://pkg.machengine.org/zig/${ZIG_VERSION}" ;;       \
            *)     zig_base="https://ziglang.org/download/${ZIG_VERSION}" ;; \
        esac; \
        ( i=0; until aria2c --max-tries=20 --retry-wait=2 --connect-timeout=15 --dir=/tmp -o zig.tar.xz \
            "${zig_base}/zig-${zig_arch}-linux-${ZIG_VERSION}.tar.xz"; \
          do i=$((i+1)); [ "$i" -ge 5 ] && exit 1; echo "aria2c retry $i/5" >&2; sleep 2; done ) \
        && tar -xJf /tmp/zig.tar.xz -C /opt \
        && rm /tmp/zig.tar.xz \
        && mv "/opt/zig-${zig_arch}-linux-${ZIG_VERSION}" /opt/zig \
        && chmod -R a+w /opt/zig/lib; \
    fi   # build.sh overlays patches/musl/zig here at run time (non-root)

# zig-as-llvm: thin cc/c++/ar/strip/... wrappers around zig (keyed off
# $ZIG_TARGET); they `exec zig`, so zig must be on PATH (below).
RUN if [ ! -f /opt/.no-zig ]; then \
        git clone --depth 1 "https://github.com/${REPO_OWNER}/zig-as-llvm" /opt/zig-as-llvm; \
    fi

# zig on PATH so the zig-as-llvm wrappers resolve it.
ENV PATH="/opt/zig:${PATH}"

# bionic: build.sh downloads the official NDK (clang + sysroot) at run time.

# llvm-mingw (windows targets; only x86_64 / aarch64 linux hosts can run it)
RUN arch="$(uname -m)"; \
    case "$arch" in \
        x86_64|aarch64) \
            fetch --dir=/tmp -o llvm-mingw.tar.xz \
                "https://github.com/mstorsjo/llvm-mingw/releases/download/${LLVM_MINGW_VERSION}/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-${arch}.tar.xz" \
            && tar -xJf /tmp/llvm-mingw.tar.xz -C /opt \
            && rm /tmp/llvm-mingw.tar.xz \
            && mv "/opt/llvm-mingw-${LLVM_MINGW_VERSION}-ucrt-ubuntu-22.04-${arch}" /opt/llvm-mingw ;; \
        *) echo "WARNING: llvm-mingw does not support host arch '$arch'; Windows cross-builds will be unavailable" ;; \
    esac
# Not on PATH: build.sh calls it by absolute path, so its windows clang doesn't
# shadow the host clang used for the native aprotoc.

# osxcross: macOS cross toolchain (cctools-port + clang wrappers) with the macOS
# SDK baked into /opt/osxcross/SDK; zig segfaults building Darwin binaries.
ARG OSXCROSS_REF=master
RUN git clone https://github.com/tpoechtrager/osxcross /tmp/osxcross \
    && git -C /tmp/osxcross checkout "$OSXCROSS_REF" \
    && fetch \
        --dir=/tmp/osxcross/tarballs -o "MacOSX${MACOS_SDK_VERSION}.sdk.tar.xz" \
        "https://github.com/joseluisq/macosx-sdks/releases/download/${MACOS_SDK_VERSION}/MacOSX${MACOS_SDK_VERSION}.sdk.tar.xz" \
    && cd /tmp/osxcross \
    && UNATTENDED=1 ENABLE_ARCHS="x86_64 x86_64h arm64 arm64e" OSX_VERSION_MIN=11.0 \
       TARGET_DIR=/opt/osxcross ./build.sh \
    && cd / \
    && rm -rf /tmp/osxcross

# osxcross runs the image's clang, and upstream clang only enables the arm64e
# pointer authentication ABI from 21. Older ones compile -arch arm64e as plain
# arm64 code in a binary marked arm64e, so dyld maps the arm64e system libraries
# and the first callback they authenticate (qsort, pthread_create, call_once)
# faults. Install clang 21 and put scripts in place of the arm64e wrappers that
# hand it to the real ones; the wrapper reads its target from its own name.
ARG ARM64E_CLANG_VERSION=21
RUN . /etc/os-release \
    && mkdir -p /etc/apt/keyrings \
    && fetch --dir=/etc/apt/keyrings -o llvm-arm64e.asc "https://apt.llvm.org/llvm-snapshot.gpg.key" \
    && echo "deb [signed-by=/etc/apt/keyrings/llvm-arm64e.asc] http://apt.llvm.org/${VERSION_CODENAME}/ llvm-toolchain-${VERSION_CODENAME}-${ARM64E_CLANG_VERSION} main" \
        > /etc/apt/sources.list.d/llvm-arm64e.list \
    && apt-get update && apt-get install -y --no-install-recommends "clang-${ARM64E_CLANG_VERSION}" \
    && rm -rf /var/lib/apt/lists/* \
    && pac="/usr/lib/llvm-${ARM64E_CLANG_VERSION}/bin" \
    && real="$(readlink -f "$(ls /opt/osxcross/bin/arm64e-apple-darwin*-clang | head -n1)")" \
    && mkdir -p /opt/osxcross/libexec/arm64e \
    && for f in /opt/osxcross/bin/arm64e-apple-darwin*-* /opt/osxcross/bin/oa64e-*; do \
           [ -L "$f" ] && [ "$(readlink -f "$f")" = "$real" ] || continue; \
           n="$(basename "$f")"; \
           case "$n" in *-clang|*-clang++|*-clang++-*|*-cc|*-c++) ;; *) continue ;; esac; \
           ln -s "$real" "/opt/osxcross/libexec/arm64e/$n"; \
           rm "$f"; \
           printf '#!/bin/sh\nexec /opt/osxcross/libexec/arm64e/%s -foc-compiler-path=%s "$@"\n' "$n" "$pac" > "$f"; \
           chmod +x "$f"; \
       done \
    && ls /opt/osxcross/libexec/arm64e \
    && /opt/osxcross/bin/arm64e-apple-darwin*-clang --version | head -n1 | grep -q " 21\." \
    && printf 'void g(void (*)(void *));\nstatic void cb(void *p) { (void)p; }\nvoid f(void) { g(cb); }\n' \
        | /opt/osxcross/bin/arm64e-apple-darwin*-clang -x c -S -O2 -o - - | grep -q paciza

# Rust 1.85+ (adbmdns is edition 2024) for libtermuxadb.a and the adbmdns
# bridge, with a rust-std per target that has one. A missing rust-std is
# skipped (build.sh falls back to openscreen), so a 404 can't fail the image.
ARG RUST_VERSION=1.85.0
RUN set -eu; \
    base="https://static.rust-lang.org/dist"; \
    fetch --dir=/tmp -o rust.tar.xz "$base/rust-${RUST_VERSION}-x86_64-unknown-linux-gnu.tar.xz"; \
    mkdir -p /tmp/rust && tar -xJf /tmp/rust.tar.xz -C /tmp/rust --strip-components=1; \
    /tmp/rust/install.sh --prefix=/opt/rust --disable-ldconfig --without=rust-docs; \
    rm -rf /tmp/rust /tmp/rust.tar.xz; \
    for t in \
        aarch64-linux-android armv7-linux-androideabi i686-linux-android x86_64-linux-android \
        x86_64-apple-darwin aarch64-apple-darwin \
        x86_64-pc-windows-gnu i686-pc-windows-gnu aarch64-pc-windows-gnullvm \
        x86_64-unknown-linux-gnu x86_64-unknown-linux-musl \
        aarch64-unknown-linux-gnu aarch64-unknown-linux-musl \
        i686-unknown-linux-gnu i686-unknown-linux-musl \
        arm-unknown-linux-gnueabi arm-unknown-linux-gnueabihf \
        arm-unknown-linux-musleabi arm-unknown-linux-musleabihf \
        riscv64gc-unknown-linux-gnu riscv64gc-unknown-linux-musl \
        s390x-unknown-linux-gnu powerpc64le-unknown-linux-musl \
        loongarch64-unknown-linux-gnu loongarch64-unknown-linux-musl; do \
        if ! fetch --dir=/tmp -o "std.tar.xz" "$base/rust-std-${RUST_VERSION}-$t.tar.xz"; then \
            echo "WARNING: rust-std for $t unavailable at ${RUST_VERSION}; adb mDNS will use openscreen fallback for it"; \
            continue; \
        fi; \
        mkdir -p /tmp/std && tar -xJf /tmp/std.tar.xz -C /tmp/std --strip-components=1; \
        /tmp/std/install.sh --prefix=/opt/rust --disable-ldconfig; \
        rm -rf /tmp/std /tmp/std.tar.xz; \
    done; \
    chmod -R a+rX /opt/rust
ENV PATH="/opt/rust/bin:${PATH}"

WORKDIR /work
