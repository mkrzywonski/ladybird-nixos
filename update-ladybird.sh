#!/usr/bin/env bash
#
# update-ladybird.sh — install or update Ladybird from the official alpha AppImage.
#
# Replaces the from-source build (build-ladybird.sh) for everyday use: no compile,
# no Nix workarounds. Idempotent; run it whenever you want the latest release.
#
# Reads https://download.ladybird.org/releases.json (the file ladybird.org/download
# renders from), takes the newest release's AppImage for this CPU, checks its sha256
# and installs it. AppImages don't update themselves: re-run this script to update.
#
# Produces:
#   ~/.local/share/ladybird/appimages/ladybird-<version>-<arch>.AppImage
#   ~/.local/share/ladybird/ladybird.AppImage          -> the current one (symlink)
#   ~/.local/bin/ladybird                              launcher (runs via appimage-run)
#   ~/.local/share/applications/org.ladybird.Ladybird.desktop
#   ~/.local/share/icons/hicolor/scalable/apps/org.ladybird.Ladybird.svg
#
# Options:
#   --force   re-download even if the newest version is already installed
#
set -euo pipefail

RELEASES_URL="https://download.ladybird.org/releases.json"
APP_ID="org.ladybird.Ladybird"
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/ladybird"
IMAGES_DIR="$DATA_DIR/appimages"
CURRENT="$DATA_DIR/ladybird.AppImage"
LAUNCHER="$HOME/.local/bin/ladybird"
DESKTOP_DIR="$HOME/.local/share/applications"
DESKTOP_FILE="$DESKTOP_DIR/$APP_ID.desktop"
ICON_DIR="$HOME/.local/share/icons/hicolor/scalable/apps"

FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

for tool in curl jq sha256sum appimage-run; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "ERROR: $tool not found on PATH." >&2
        [ "$tool" = appimage-run ] && echo "       Enable programs.appimage in nix-config." >&2
        exit 1
    fi
done

case "$(uname -m)" in
    x86_64)  ARCH=x86_64 ;;
    aarch64) ARCH=aarch64 ;;
    *) echo "ERROR: no Ladybird AppImage for $(uname -m)" >&2; exit 1 ;;
esac

# --- 1. Find the newest release ---------------------------------------------
# Sort by publish time rather than trusting the file's order.
echo "==> checking $RELEASES_URL"
read -r VERSION URL SHA256 < <(
    curl -fsSL "$RELEASES_URL" | jq -r --arg arch "$ARCH" '
        [ .releases[]
          | . as $r
          | .downloads[]
          | select(.platform == "Linux" and .architecture == $arch and (.name | endswith(".AppImage")))
          | { version: $r.version, published: $r.published, url, sha256 } ]
        | sort_by(.published) | last
        | if . == null then empty else "\(.version) \(.url) \(.sha256)" end'
) || true
if [ -z "${VERSION:-}" ]; then
    echo "ERROR: no Linux $ARCH AppImage found in $RELEASES_URL" >&2
    exit 1
fi
IMAGE="$IMAGES_DIR/ladybird-$VERSION-$ARCH.AppImage"
echo "    newest: $VERSION"

# --- 2. Download and verify --------------------------------------------------
mkdir -p "$IMAGES_DIR"
if [ "$FORCE" = 0 ] && [ -f "$IMAGE" ] && echo "$SHA256  $IMAGE" | sha256sum -c --status; then
    echo "==> $VERSION already downloaded"
else
    echo "==> downloading $URL"
    tmp="$IMAGE.part"
    trap 'rm -f "$tmp"' EXIT
    curl -fL --progress-bar -o "$tmp" "$URL"
    if ! echo "$SHA256  $tmp" | sha256sum -c --status; then
        echo "ERROR: sha256 mismatch for $URL — not installing it." >&2
        exit 1
    fi
    chmod +x "$tmp"
    mv -f "$tmp" "$IMAGE"
    trap - EXIT
    echo "    sha256 OK"
fi

PREVIOUS="$(readlink -f "$CURRENT" 2>/dev/null || true)"
ln -sfn "$IMAGE" "$CURRENT"

# Keep the current image and the one it replaced (to roll back by hand); drop the rest.
for f in "$IMAGES_DIR"/*.AppImage; do
    [ -e "$f" ] || continue
    [ "$f" = "$IMAGE" ] || [ "$f" = "$PREVIOUS" ] && continue
    echo "    removing old $(basename "$f")"
    rm -f "$f"
done

# --- 3. Extract once, for the icon and a fast first launch -------------------
# appimage-run unpacks each image into ~/.cache/appimage-run/<sha256>/ on first run
# and reuses it after. Run --version now so that happens here, not on first click.
appimage-run "$IMAGE" --version >/dev/null 2>&1 || true
EXTRACTED="${XDG_CACHE_HOME:-$HOME/.cache}/appimage-run/$SHA256"
if [ -f "$EXTRACTED/$APP_ID.svg" ]; then
    install -Dm644 "$EXTRACTED/$APP_ID.svg" "$ICON_DIR/$APP_ID.svg"
    echo "==> icon: $ICON_DIR/$APP_ID.svg"
else
    echo "    WARNING: icon not found in $EXTRACTED; keeping any existing one"
fi
# Drop extraction caches of images that are no longer installed.
for d in "${XDG_CACHE_HOME:-$HOME/.cache}"/appimage-run/*/; do
    [ -f "$d/$APP_ID.desktop" ] || continue          # only Ladybird's
    h="$(basename "$d")"
    keep=0
    for f in "$IMAGES_DIR"/*.AppImage; do
        [ -e "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$h" ] && keep=1
    done
    [ "$keep" = 1 ] || rm -rf "$d"
done

# --- 4. Launcher -------------------------------------------------------------
# The launcher runs the image through appimage-run, which gives it an FHS view of the
# system. No LD_LIBRARY_PATH and no --disable-sandbox: the AppImage carries its own
# libraries, and the helpers' sandbox works under appimage-run (unlike the Nix-glibc
# source build). Launched without a terminal (from the panel), output goes to
# ~/.local/state/ladybird/ladybird.log, the previous run rotated to .log.1.
mkdir -p "$(dirname "$LAUNCHER")"
cat > "$LAUNCHER" << 'LAUNCHER_EOF'
#!/usr/bin/env bash
# Generated by ~/ladybird/update-ladybird.sh — do not edit by hand.
IMAGE="${XDG_DATA_HOME:-$HOME/.local/share}/ladybird/ladybird.AppImage"
if [ -t 1 ]; then
    exec appimage-run "$IMAGE" "$@"
fi
LOG="${XDG_STATE_HOME:-$HOME/.local/state}/ladybird/ladybird.log"
mkdir -p "$(dirname "$LOG")"
[ -f "$LOG" ] && mv -f "$LOG" "$LOG.1"
exec appimage-run "$IMAGE" "$@" >"$LOG" 2>&1
LAUNCHER_EOF
chmod +x "$LAUNCHER"
echo "==> launcher: $LAUNCHER"

# WebDriver server (ladybird-driver --port N ...). appimage-run only starts AppRun,
# or a command named in APPIMAGE_DEBUG_EXEC, which it runs with no arguments and
# from inside the unpacked image. So the outer launcher quotes its arguments into
# LADYBIRD_DRIVER_ARGS and the inner script, run inside the image, unpacks them.
DRIVER_LAUNCHER="$HOME/.local/bin/ladybird-driver"
DRIVER_INNER="$DATA_DIR/driver-exec.sh"
cat > "$DRIVER_INNER" << 'INNER_EOF'
#!/usr/bin/env bash
# Generated by ~/ladybird/update-ladybird.sh. Runs inside the AppImage; cwd is its root.
eval "args=(${LADYBIRD_DRIVER_ARGS:-})"
unset LADYBIRD_DRIVER_ARGS APPIMAGE_DEBUG_EXEC
exec "$PWD/usr/bin/ladybird-driver" "${args[@]}"
INNER_EOF
chmod +x "$DRIVER_INNER"
cat > "$DRIVER_LAUNCHER" << DRIVER_EOF
#!/usr/bin/env bash
# Generated by ~/ladybird/update-ladybird.sh — do not edit by hand.
# Ladybird's WebDriver server. Example: ladybird-driver --port 5080 --profile ai
LADYBIRD_DRIVER_ARGS="\$(printf '%q ' "\$@")" \\
APPIMAGE_DEBUG_EXEC="$DRIVER_INNER" \\
    exec appimage-run "\${XDG_DATA_HOME:-\$HOME/.local/share}/ladybird/ladybird.AppImage"
DRIVER_EOF
chmod +x "$DRIVER_LAUNCHER"
echo "==> WebDriver launcher: $DRIVER_LAUNCHER"

# --- 5. Desktop entry --------------------------------------------------------
# Ladybird sets its Qt desktop file name to org.ladybird.Ladybird, which is the
# Wayland app_id KDE uses to group windows under this entry, so no StartupWMClass.
mkdir -p "$DESKTOP_DIR"
cat > "$DESKTOP_FILE" << DESKTOP_EOF
[Desktop Entry]
Name=Ladybird
GenericName=Web Browser
Exec=$LAUNCHER %U
Icon=$APP_ID
Type=Application
Categories=Network;WebBrowser;
Keywords=Qt;web;browser;
StartupNotify=true
MimeType=text/html;application/xhtml+xml;x-scheme-handler/http;x-scheme-handler/https;
Actions=new-window;

[Desktop Action new-window]
Name=New Window
Exec=$LAUNCHER --new-window
DESKTOP_EOF
echo "==> desktop entry: $DESKTOP_FILE"

command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$DESKTOP_DIR" 2>/dev/null || true
command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true

echo ""
echo "==> Ladybird $VERSION installed. Restart Ladybird if it is running."
