#!/usr/bin/env bash
set -euo pipefail

TOOLING_DIR="$(dirname "$(realpath "$0")")"
LADYBIRD_DIR="$TOOLING_DIR/src"

if [ ! -d "$LADYBIRD_DIR" ]; then
    echo "ERROR: Ladybird source not found at $LADYBIRD_DIR"
    exit 1
fi

echo "==> Building Ladybird from $LADYBIRD_DIR"
echo "==> Using nix-community/nix-environments#ladybird dev shell"
echo "    (First run will download all build dependencies via Nix -- this may take a while)"
echo ""

# Restore any in-tree patch from a previous run BEFORE pulling. The patch below
# modifies a tracked file in place, and `git pull` aborts on local changes.
USERAGENT_H="$LADYBIRD_DIR/Libraries/LibWeb/Loader/UserAgent.h"
git -C "$LADYBIRD_DIR" restore "$USERAGENT_H" 2>/dev/null || true

# Pull latest source (fast-forward only; never create a merge commit).
echo "==> Pulling latest Ladybird source..."
git -C "$LADYBIRD_DIR" pull --ff-only

# Patch BROWSER_VERSION in UserAgent.h to append today's build date.
BUILD_DATE="$(date +%Y.%m.%d)"
sed -i "s/#define BROWSER_VERSION \"\(.*\)\"/#define BROWSER_VERSION \"\1.$BUILD_DATE\"/" "$USERAGENT_H"
NEW_VERSION="$(grep -oP '#define BROWSER_VERSION "\K[^"]+' "$USERAGENT_H" | head -1)"
echo "==> Patched BROWSER_VERSION to \"$NEW_VERSION\""

# Clear stale nix-shell environment variables that may point to deleted temp dirs
unset IN_NIX_SHELL NIX_BUILD_TOP NIX_BUILD_CORES
export TMPDIR=/tmp TEMPDIR=/tmp TEMP=/tmp TMP=/tmp

# Inner build script goes in a private temp file, cleaned up when we exit.
INNER_SCRIPT="$(mktemp /tmp/ladybird-build-inner.XXXXXX)"
trap 'rm -f "$INNER_SCRIPT"' EXIT

# Write the inner build script to a file to avoid shell quoting/expansion issues.
# Variable expansions that must happen NOW (in this outer shell) use $VAR directly.
# Variable expansions that must happen LATER (in the inner shell) use \$VAR.
cat > "$INNER_SCRIPT" << INNEREOF
#!/usr/bin/env bash
set -eo pipefail
export TMPDIR=/tmp TEMPDIR=/tmp TEMP=/tmp TMP=/tmp
cd "$LADYBIRD_DIR"

# Pin the build preset so the hardcoded Build/release paths below always match
# what ladybird.py produces. (ladybird.py honours \$BUILD_PRESET, default Release;
# a Debug override would otherwise emit Build/debug and break the post-build steps.)
export BUILD_PRESET=Release

# The devshell sets NIX_ENFORCE_NO_NATIVE=1, which makes the gcc-wrapper strip the
# -march=native that Ladybird's CMake adds (compile_options.cmake) -- emitting one
# warning per compiled file (thousands of lines) and a generic-x86-64 binary. Disable
# the enforcement so -march=native sticks: silences the noise and tunes the binary to
# this host's CPU. (Trade-off: the binary is no longer portable to other CPUs.)
export NIX_ENFORCE_NO_NATIVE=0

# Set ACLOCAL_PATH so aclocal can find m4 macros from nix-store packages.
# Derive from the nix shell packages already in PATH.
if command -v aclocal >/dev/null 2>&1; then
    AUTOMAKE_ROOT=\$(dirname \$(dirname \$(command -v aclocal)))
    if [ -d "\$AUTOMAKE_ROOT/share/aclocal" ]; then
        export ACLOCAL_PATH="\$AUTOMAKE_ROOT/share/aclocal\${ACLOCAL_PATH:+:\$ACLOCAL_PATH}"
    fi
fi
if command -v libtoolize >/dev/null 2>&1; then
    LIBTOOL_ROOT=\$(dirname \$(dirname \$(command -v libtoolize)))
    if [ -d "\$LIBTOOL_ROOT/share/aclocal" ]; then
        export ACLOCAL_PATH="\$LIBTOOL_ROOT/share/aclocal\${ACLOCAL_PATH:+:\$ACLOCAL_PATH}"
    fi
fi
# autoconf-archive only installs .m4 files under share/aclocal, no bin.
# Find it via nix store paths already in PATH:
for d in \$(echo "\$PATH" | tr ':' '\n'); do
    share_aclocal="\$(dirname \$d)/share/aclocal"
    if [ -d "\$share_aclocal" ] && ls "\$share_aclocal"/*.m4 >/dev/null 2>&1; then
        export ACLOCAL_PATH="\$share_aclocal\${ACLOCAL_PATH:+:\$ACLOCAL_PATH}"
    fi
done

echo "==> ACLOCAL_PATH=\$ACLOCAL_PATH"

# Make vcpkg-built tool binaries (like gperf) runnable mid-build. Nix's gcc-wrapper
# force-links some libs into EVERY binary via explicit -l flags in NIX_LDFLAGS (here
# -lGL and -lfontconfig). vcpkg's host tools inherit these as NEEDED entries they never
# actually use, and vcpkg's patchelf rewrites their RPATH to just \$ORIGIN -- so at
# runtime the loader can't find those libs and the tool exits 127, failing the vcpkg
# build (e.g. fontconfig's meson configure invoking gperf).
#
# Fix: put ONLY the dirs that provide those force-linked libs on LD_LIBRARY_PATH (looked
# up from NIX_LDFLAGS' own -L paths so we track nixpkgs bumps), plus gcc-lib for libstdc++
# (force-linked by the g++ driver, but provided outside NIX_LDFLAGS). NOTE: do not add
# *all* NIX_LDFLAGS -L dirs -- that shadows libs vcpkg itself needs (e.g. libcurl) and
# breaks "vcpkg install" before it even starts.
# Pick the newest gcc-lib by *version*, not by store path: the nix hash precedes the
# version in the path, so a plain \`sort -r\` orders by hash and can pick an old gcc
# (e.g. 13.3.0) whose libstdc++ then shadows the newer one on LD_LIBRARY_PATH -- cmake
# itself then dies with "version \`CXXABI_1.3.15' not found" before the build starts.
# Sort on an extracted version field instead so we always prepend the newest libstdc++.
_gcc_libs=\$(ls -d /nix/store/*-gcc-[0-9]*[0-9]-lib/lib 2>/dev/null \
    | sed 's|.*-gcc-\([0-9.]*\)-lib/lib\$|\1 &|' | sort -V -r | cut -d' ' -f2)
# Single source of truth for "which gcc runtime": the libatomic symlink below reuses this,
# so libatomic and libstdc++ can never come from different gcc versions.
GCC_LIB_NEWEST=\$(printf '%s\n' "\$_gcc_libs" | head -1)
# tac so that after each prepend the NEWEST ends up first on the path, not second.
for dir in \$(printf '%s\n' "\$_gcc_libs" | head -2 | tac); do
    export LD_LIBRARY_PATH="\$dir\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
done
echo "==> gcc-lib (newest by version): \$GCC_LIB_NEWEST"
_forced_libs=\$(printf '%s\n' \$NIX_LDFLAGS | sed -n 's/^-l//p')
_ld_dirs=\$(printf '%s\n' \$NIX_LDFLAGS | sed -n 's/^-L//p')
for _lib in \$_forced_libs; do
    for _dir in \$_ld_dirs; do
        if ls "\$_dir"/lib"\$_lib".so* >/dev/null 2>&1; then
            export LD_LIBRARY_PATH="\$_dir\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
            echo "==> force-linked lib\$_lib -> \$_dir"
            break
        fi
    done
done
echo "==> LD_LIBRARY_PATH has \$(echo \$LD_LIBRARY_PATH | tr ':' '\n' | grep -c .) entries (gcc-lib + force-linked NIX_LDFLAGS libs)"

# vcpkg constructs LDFLAGS from cmake's CMAKE_SHARED_LINKER_FLAGS (ignoring \$LDFLAGS),
# but it DOES prepend its install dir to LIBRARY_PATH, which GCC uses as implicit -L paths.
# Set LIBRARY_PATH (from ncurses out output) so vcpkg's libedit configure can find -lncurses.
# Set CFLAGS include (from ncurses dev output, a separate nix store path) for ncurses.h.
# nixpkgs splits ncurses: libs in "out", headers in "dev" (different store paths).
for _d in \$(echo "\$PATH" | tr ':' '\n'); do
    _parent="\$(dirname \$_d)"
    if [ -f "\$_parent/lib/libncurses.so" ]; then
        export LIBRARY_PATH="\$_parent/lib\${LIBRARY_PATH:+:\$LIBRARY_PATH}"
        export LD_LIBRARY_PATH="\$_parent/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
        echo "==> ncurses lib at \$_parent/lib; set LIBRARY_PATH and LD_LIBRARY_PATH"
        break
    fi
done
_ncurses_h=\$(find /nix/store -maxdepth 4 -name "ncurses.h" 2>/dev/null | head -1)
if [ -n "\$_ncurses_h" ]; then
    _ncurses_inc=\$(dirname "\$_ncurses_h")
    export CFLAGS="-I\$_ncurses_inc\${CFLAGS:+ \$CFLAGS}"
    echo "==> ncurses headers at \$_ncurses_inc; set CFLAGS"
fi

# Force Ladybird's pinned ffmpeg (vcpkg 7.1.1) instead of the devshell's ffmpeg 8.1.
# The nix-environments devshell exposes ffmpeg 8.1 via pkg-config, so CMake's
# pkg_check_modules(libavcodec) would otherwise link 8.1 instead of vcpkg's pinned 7.1.1
# (vcpkg.json: "ffmpeg" "7.1.1#5"). Under ffmpeg 8.x the vp9 decoder reports a color
# primaries value LibMedia's CICP enum rejects -> "Illegal color primaries" in
# FFmpegVideoDecoder.cpp -> every <video> (incl. YouTube) decodes audio but renders no
# frames. Drop the nix ffmpeg pkgconfig dir from the search path and prepend vcpkg's, so
# libav{codec,format,util}/libswresample all resolve to 7.1.1 -- matching the WSL build.
# (vcpkg installs ffmpeg into vcpkg_installed during cmake configure, before
# pkg_check_modules runs, so this dir is populated by the time it's searched.)
VCPKG_PKGCONFIG="$LADYBIRD_DIR/Build/release/vcpkg_installed/x64-linux-dynamic/lib/pkgconfig"
_filtered=""
IFS=':' read -ra _pcdirs <<< "\$PKG_CONFIG_PATH"
for _d in "\${_pcdirs[@]}"; do
    case "\$_d" in *ffmpeg-[0-9]*) continue;; esac
    _filtered="\${_filtered:+\$_filtered:}\$_d"
done
export PKG_CONFIG_PATH="\$VCPKG_PKGCONFIG:\$_filtered"
echo "==> Pinned ffmpeg to vcpkg 7.1.1 (dropped nix ffmpeg-8 from PKG_CONFIG_PATH)"

echo "==> Running Meta/ladybird.py build ..."
./Meta/ladybird.py build

BINARY="$LADYBIRD_DIR/Build/release/bin/Ladybird"
LIBDIR="$LADYBIRD_DIR/Build/release/lib64"

echo "==> Configuring Qt plugin path..."
# The binary's RUNPATH has the exact nix store path for the Qt it was linked against.
# Write a qt.conf next to the binary so Qt ignores QT_PLUGIN_PATH (which the shell
# may set to incompatible Qt versions) and uses the correct plugin directory instead.
QT_LIB=\$(readelf -d "\$BINARY" | grep RUNPATH | sed 's/.*\[//;s/\].*//' \
    | tr ':' '\n' | grep qtbase | head -1)
if [ -n "\$QT_LIB" ]; then
    QT_PLUGINS="\$QT_LIB/qt-6/plugins"
    cat > "\$(dirname \$BINARY)/qt.conf" << QTEOF
[Paths]
Plugins = \$QT_PLUGINS
QTEOF
    echo "    qt.conf -> \$QT_PLUGINS"
else
    echo "    WARNING: could not find Qt in binary RUNPATH; qt.conf not written"
fi

echo "==> Symlinking libxcb-cursor.so.0 into lib64/..."
# Qt's xcb platform plugin dlopen()s libxcb-cursor.so.0 at runtime. dlopen() searches
# the binary's RUNPATH, and lib64/ is already in it, so a symlink there is sufficient.
XCB_CURSOR=\$(find /nix/store -maxdepth 3 -name "libxcb-cursor.so.0" 2>/dev/null \
    | grep -v appimage | grep -v usr-target | head -1)
if [ -n "\$XCB_CURSOR" ]; then
    ln -sf "\$XCB_CURSOR" "\$LIBDIR/libxcb-cursor.so.0"
    echo "    \$LIBDIR/libxcb-cursor.so.0 -> \$XCB_CURSOR"
else
    echo "    WARNING: libxcb-cursor.so.0 not found in nix store"
fi

echo "==> Symlinking libncursesw.so.6 into lib64/..."
# libedit.so (built by vcpkg) has NEEDED: libncursesw.so.6. The binary's RPATH includes
# lib64/, so symlinking here makes the dynamic linker find it at runtime.
LIBNCURSESW=\$(find /nix/store -maxdepth 3 -name "libncursesw.so.6" 2>/dev/null \
    | grep -v appimage | grep -v usr-target | head -1)
if [ -n "\$LIBNCURSESW" ]; then
    ln -sf "\$LIBNCURSESW" "\$LIBDIR/libncursesw.so.6"
    echo "    \$LIBDIR/libncursesw.so.6 -> \$LIBNCURSESW"
else
    echo "    WARNING: libncursesw.so.6 not found in nix store"
fi

echo "==> Symlinking libatomic.so.1 into lib64/..."
# Some lagom shared libs (e.g. those using __atomic builtins) depend on libatomic at
# runtime. It ships with gcc-lib in the nix store, not in a standard system path.
# Take it from the SAME gcc-lib chosen for LD_LIBRARY_PATH above: a bare
# \`find | sort -r | head -1\` sorts by nix hash (the hash precedes the version in the
# path) and so picks a gcc at random -- pointing this symlink at an old gcc whose
# libstdc++ lacks the newer CXXABI, which then shadows the correct one and breaks
# Qt6/icu at startup for anything invoking the binary without the launcher.
LIBATOMIC="\$GCC_LIB_NEWEST/libatomic.so.1"
[ -e "\$LIBATOMIC" ] || LIBATOMIC=\$(find /nix/store -maxdepth 4 -name "libatomic.so.1" 2>/dev/null \
    | sed -n 's|.*-gcc-\([0-9.]*\)-lib/.*|\1 &|p' | sort -V -r | head -1 | cut -d' ' -f2)
if [ -n "\$LIBATOMIC" ]; then
    ln -sf "\$LIBATOMIC" "\$LIBDIR/libatomic.so.1"
    echo "    \$LIBDIR/libatomic.so.1 -> \$LIBATOMIC"
else
    echo "    WARNING: libatomic.so.1 not found in nix store"
fi

echo ""
echo "==> Build complete!"
echo "    Binary: $LADYBIRD_DIR/Build/release/bin/Ladybird"
echo ""
echo "    To run:"
echo "      $LADYBIRD_DIR/Build/release/bin/Ladybird"
INNEREOF
chmod +x "$INNER_SCRIPT"

# Enter the ladybird devshell, then inside it add the tools that the devshell is
# missing (nix develop replaces PATH, so we must add extras AFTER entering it).
# Not exec'd, so the EXIT trap above still runs and removes the temp script.
nix develop github:nix-community/nix-environments#ladybird \
    --no-write-lock-file \
    --command bash -c "
        set -eo pipefail
        export TMPDIR=/tmp TEMPDIR=/tmp TEMP=/tmp TMP=/tmp

        # Clear any stale cmake cache from previous failed runs
        rm -rf \"$LADYBIRD_DIR/Build/release\"

        echo '==> Fetching extra tools missing from the devshell (zip, nasm, autotools, ccache)...'
        exec nix shell \
            nixpkgs#ccache \
            nixpkgs#zip \
            nixpkgs#unzip \
            nixpkgs#nasm \
            nixpkgs#autoconf \
            nixpkgs#autoconf-archive \
            nixpkgs#automake \
            nixpkgs#libtool \
            nixpkgs#gperf \
            nixpkgs#perl \
            nixpkgs#rustc \
            nixpkgs#cargo \
            nixpkgs#m4 \
            nixpkgs#ninja \
            nixpkgs#ncurses \
            nixpkgs#ncurses.dev \
            --command \"$INNER_SCRIPT\"
    "

# Build succeeded (set -e would have aborted otherwise). Install/refresh the desktop
# integration: the ~/.local/bin/ladybird launcher, the KDE .desktop entry + icon, and
# the nix GC roots that pin runtime deps. Runs outside nix develop, deriving everything
# from the freshly-built tree, so the binary "just works" from the panel after rebuilds.
echo ""
echo "==> Installing desktop integration..."
"$TOOLING_DIR/install-launcher.sh"
