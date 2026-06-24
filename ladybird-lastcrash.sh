#!/usr/bin/env bash
#
# ladybird-lastcrash.sh — assemble a ready-to-paste crash report for the most recent
# Ladybird-family crash:
#   build/OS info  +  crash metadata  +  symbolicated gdb backtrace  +  launcher-log tail
#
# Saves to ~/.local/state/ladybird/lastcrash.txt and prints it. Degrades gracefully if
# gdb is absent or the core has already been cleaned up by systemd's retention.
#
set -uo pipefail

TOOLING_DIR="$(dirname "$(realpath "$0")")"
SRC_DIR="$TOOLING_DIR/src"
LOG="${XDG_STATE_HOME:-$HOME/.local/state}/ladybird/ladybird.log"
OUT="${XDG_STATE_HOME:-$HOME/.local/state}/ladybird/lastcrash.txt"
COMPS="Ladybird|WebContent|RequestServer|ImageDecoder|Compositor|WebWorker"

mkdir -p "$(dirname "$OUT")"

# Newest coredump whose executable basename is a Ladybird-family process. Match on the
# EXE basename (not a bare grep) so the "ladybird" in the build path doesn't cause false
# hits; COLUMNS is widened so coredumpctl doesn't truncate the EXE path.
entry="$(COLUMNS=400 coredumpctl list --no-pager --reverse 2>/dev/null \
    | awk -v pat="^(${COMPS})\$" 'NR>1 { exe=$(NF-1); n=split(exe,a,"/"); if (a[n] ~ pat) { print; exit } }')"

{
    echo "# Ladybird crash report"
    echo "_generated $(date '+%Y-%m-%d %H:%M:%S')_"
    echo
    echo "## Build / environment"
    echo "- commit: $(git -C "$SRC_DIR" rev-parse HEAD 2>/dev/null || echo unknown) ($(git -C "$SRC_DIR" log -1 --format=%cd --date=short 2>/dev/null))"
    echo "- OS:     $(nixos-version 2>/dev/null || echo unknown)"
    echo "- kernel: $(uname -sr)"
    echo

    echo "## Crash"
    if [ -z "$entry" ]; then
        echo "No Ladybird-family coredump found (none recorded, or outside systemd's retention window)."
    else
        pid="$(awk '{print $5}' <<<"$entry")"
        info="$(coredumpctl info "$pid" 2>/dev/null)"
        when="$(sed -n 's/^[[:space:]]*Timestamp:[[:space:]]*//p' <<<"$info" | head -1)"
        sig="$(sed -n 's/^[[:space:]]*Signal:[[:space:]]*//p' <<<"$info" | head -1)"
        exe="$(sed -n 's/^[[:space:]]*Executable:[[:space:]]*//p' <<<"$info" | head -1)"
        echo "- when:   ${when:-unknown}"
        echo "- pid:    $pid"
        echo "- signal: ${sig:-unknown}"
        echo "- exe:    ${exe:-unknown}"
        echo
        echo "## Backtrace"
        core="$(mktemp /tmp/ladybird-core.XXXXXX)"
        if command -v gdb >/dev/null 2>&1 \
           && coredumpctl dump "$pid" --output="$core" >/dev/null 2>&1 \
           && [ -s "$core" ] && [ -n "${exe:-}" ] && [ -e "$exe" ]; then
            gdb -batch -nx \
                -ex "set pagination off" \
                -ex "thread apply all bt" \
                "$exe" "$core" 2>&1 | sed 's/^/    /'
        elif ! command -v gdb >/dev/null 2>&1; then
            echo "    (gdb not installed — install for full backtraces: nix profile add nixpkgs#gdb)"
        else
            echo "    (core file no longer stored — systemd's journal-recorded stack below)"
            echo
            sed -n '/Stack trace/,$p' <<<"$info" | head -60 | sed 's/^/    /'
        fi
        rm -f "$core"
    fi

    echo
    echo "## Launcher log tail ($LOG)"
    if [ -s "$LOG" ]; then
        # Drop the content-blocker request spam so the crash context stands out.
        sed 's/\x1b\[[0-9;]*m//g' "$LOG" | grep -avE "ResourceLoader: Filtered request to|generate_204" \
            | tail -n 50 | sed 's/^/    /'
    else
        echo "    (no log captured — launch from the KDE panel, which redirects output here)"
    fi
} > "$OUT" 2>&1

cat "$OUT"
echo
echo "==> Saved to: $OUT"
echo "==> Search existing issues, then file at: https://github.com/LadybirdBrowser/ladybird/issues"
