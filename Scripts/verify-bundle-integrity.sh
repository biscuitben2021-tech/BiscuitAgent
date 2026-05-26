#!/bin/bash
# verify-bundle-integrity.sh — verify the Linux VM bundled artifacts match
# the pinned SHA-256 constants in build.sh.
#
# Standalone — run anytime, no docker / no network required. Pure bash.
#
# Checks BOTH locations:
#   - Resources/LinuxVM/                        (source tree — input to build)
#   - Biscuits.app/Contents/Resources/LinuxVM/  (bundle — what actually ships)
#
# Source of truth: build.sh's ISO_SHA256_EXPECTED / VMLINUZ_EXTRACTED_SHA256_EXPECTED
# / INITRAMFS_SHA256_EXPECTED constants. Those are the pins build.sh enforces
# during the actual build, so they're what the .app on disk must match.
#
# Cross-check: Scripts/fetch-alpine-arm64.sh has its own pins
# (INITRAMFS_SHA256, VMLINUZ_EXTRACTED_SHA256) that should agree with build.sh
# for the artifacts both scripts cover. fetch-alpine-arm64.sh's ISO_SHA256
# intentionally pins the *vanilla* Alpine ISO (the fallback download when no
# custom rootfs is present), so it can legitimately differ from build.sh's
# ISO_SHA256_EXPECTED (which pins the *custom* rebuilt rootfs).
#
# Exit codes:
#   0 — all bundled artifacts match pinned SHAs
#   1 — at least one SHA mismatch (recovery instructions printed)
#   2 — at least one required file missing
#
# Usage:
#   ./Scripts/verify-bundle-integrity.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_SH="$SCRIPT_DIR/build.sh"
FETCH_SH="$SCRIPT_DIR/Scripts/fetch-alpine-arm64.sh"
SOURCE_DIR="$SCRIPT_DIR/Resources/LinuxVM"
BUNDLE_DIR="$SCRIPT_DIR/Biscuits.app/Contents/Resources/LinuxVM"

# ANSI colours — disabled when stdout is not a TTY (e.g. piped to a file/CI log).
if [ -t 1 ]; then
    GREEN="$(printf '\033[32m')"
    RED="$(printf '\033[31m')"
    YELLOW="$(printf '\033[33m')"
    BOLD="$(printf '\033[1m')"
    RESET="$(printf '\033[0m')"
else
    GREEN=""
    RED=""
    YELLOW=""
    BOLD=""
    RESET=""
fi

# --- Pull pins from build.sh (single source of truth) ----------------------
#
# Grep for the exact `NAME="HEX"` lines. Anchor on the equals to avoid
# matching the surrounding comment that explains them.
if [ ! -f "$BUILD_SH" ]; then
    printf '%sERROR%s: build.sh not found at %s\n' "$RED" "$RESET" "$BUILD_SH" >&2
    exit 2
fi

extract_pin() {
    local var="$1"
    local file="$2"
    # Match: optional leading whitespace, VAR_NAME="hex" — return just hex.
    awk -v var="$var" '
        $0 ~ "^[[:space:]]*" var "=\"[0-9a-f]+\"" {
            n = index($0, "\"")
            s = substr($0, n + 1)
            e = index(s, "\"")
            print substr(s, 1, e - 1)
            exit
        }
    ' "$file"
}

PIN_ROOTFS="$(extract_pin ISO_SHA256_EXPECTED "$BUILD_SH")"
PIN_VMLINUZ_EXTRACTED="$(extract_pin VMLINUZ_EXTRACTED_SHA256_EXPECTED "$BUILD_SH")"
PIN_INITRAMFS="$(extract_pin INITRAMFS_SHA256_EXPECTED "$BUILD_SH")"

if [ -z "$PIN_ROOTFS" ] || [ -z "$PIN_VMLINUZ_EXTRACTED" ] || [ -z "$PIN_INITRAMFS" ]; then
    printf '%sERROR%s: could not extract one or more pins from build.sh\n' "$RED" "$RESET" >&2
    printf '  ISO_SHA256_EXPECTED              = %s\n' "${PIN_ROOTFS:-<empty>}" >&2
    printf '  VMLINUZ_EXTRACTED_SHA256_EXPECTED = %s\n' "${PIN_VMLINUZ_EXTRACTED:-<empty>}" >&2
    printf '  INITRAMFS_SHA256_EXPECTED         = %s\n' "${PIN_INITRAMFS:-<empty>}" >&2
    exit 2
fi

# --- Cross-check fetch-alpine-arm64.sh -------------------------------------
#
# These should agree with build.sh for the artifacts both scripts cover.
# ISO_SHA256 intentionally differs (vanilla ISO vs custom rebuilt rootfs) so
# we don't compare it.
FETCH_PIN_VMLINUZ_EXTRACTED=""
FETCH_PIN_INITRAMFS=""
if [ -f "$FETCH_SH" ]; then
    FETCH_PIN_VMLINUZ_EXTRACTED="$(extract_pin VMLINUZ_EXTRACTED_SHA256 "$FETCH_SH")"
    FETCH_PIN_INITRAMFS="$(extract_pin INITRAMFS_SHA256 "$FETCH_SH")"
fi

# --- Verification loop ------------------------------------------------------

# Track the worst exit code across all checks: 0 ok, 1 mismatch, 2 missing.
WORST_EXIT=0

# Track mismatch + missing details so we can print a single recovery summary
# at the end instead of interleaving with the line-by-line table.
MISMATCH_NOTES=""
MISSING_NOTES=""

short_sha() {
    # Print first 6 chars of a 64-char SHA, with ellipsis. Empty in → empty out.
    if [ -z "${1:-}" ]; then
        printf ''
    else
        printf '%s...' "${1:0:6}"
    fi
}

check_file() {
    local label="$1"      # display name
    local path="$2"       # absolute path on disk
    local expected="$3"   # pinned SHA from build.sh
    local recovery="$4"   # one-line recovery hint on mismatch

    if [ ! -f "$path" ]; then
        printf '  %s✗%s %-24s  %sMISSING%s  (%s)\n' \
            "$RED" "$RESET" "$label" "$RED" "$RESET" "$path"
        MISSING_NOTES="$MISSING_NOTES\n  - $label: $path"
        if [ "$WORST_EXIT" -lt 2 ]; then WORST_EXIT=2; fi
        return
    fi

    local actual
    actual=$(shasum -a 256 "$path" | awk '{print $1}')
    if [ "$actual" = "$expected" ]; then
        printf '  %s✓%s %-24s  (sha=%s)\n' \
            "$GREEN" "$RESET" "$label" "$(short_sha "$actual")"
    else
        printf '  %s✗%s %-24s  %sMISMATCH%s  expected=%s actual=%s\n' \
            "$RED" "$RESET" "$label" "$RED" "$RESET" \
            "$(short_sha "$expected")" "$(short_sha "$actual")"
        MISMATCH_NOTES="$MISMATCH_NOTES\n  - $label\n      expected: $expected\n      actual:   $actual\n      recovery: $recovery"
        if [ "$WORST_EXIT" -lt 1 ]; then WORST_EXIT=1; fi
    fi
}

printf '%sBundled Linux VM artifact integrity check%s\n' "$BOLD" "$RESET"
printf '  pins from: build.sh (lines with *_EXPECTED constants)\n'
printf '  rootfs pin:           %s\n' "$(short_sha "$PIN_ROOTFS")"
printf '  vmlinuz-extracted pin: %s\n' "$(short_sha "$PIN_VMLINUZ_EXTRACTED")"
printf '  initramfs pin:        %s\n' "$(short_sha "$PIN_INITRAMFS")"
printf '\n'

# Cross-script drift warning: fetch-alpine-arm64.sh should agree with
# build.sh on the two artifacts both cover. Print a clear warning if not
# (doesn't fail the check — drift is a hygiene issue, not a corruption issue).
DRIFT_WARNINGS=""
if [ -n "$FETCH_PIN_VMLINUZ_EXTRACTED" ] && [ "$FETCH_PIN_VMLINUZ_EXTRACTED" != "$PIN_VMLINUZ_EXTRACTED" ]; then
    DRIFT_WARNINGS="$DRIFT_WARNINGS\n  vmlinuz-extracted.bin: build.sh=$PIN_VMLINUZ_EXTRACTED  fetch=$FETCH_PIN_VMLINUZ_EXTRACTED"
fi
if [ -n "$FETCH_PIN_INITRAMFS" ] && [ "$FETCH_PIN_INITRAMFS" != "$PIN_INITRAMFS" ]; then
    DRIFT_WARNINGS="$DRIFT_WARNINGS\n  initramfs-virt: build.sh=$PIN_INITRAMFS  fetch=$FETCH_PIN_INITRAMFS"
fi
if [ -n "$DRIFT_WARNINGS" ]; then
    printf '%sWARNING%s: build.sh / fetch-alpine-arm64.sh pin drift detected:\n' \
        "$YELLOW" "$RESET"
    printf '%b\n\n' "$DRIFT_WARNINGS"
fi

# Source-tree check (input to build).
printf '%sSource tree (Resources/LinuxVM/)%s\n' "$BOLD" "$RESET"
check_file "rootfs.img"            "$SOURCE_DIR/rootfs.img"            "$PIN_ROOTFS"            \
    "Re-run ./Scripts/build-alpine-rootfs.sh --update-sha (then rerun ./build.sh)."
check_file "vmlinuz-extracted.bin" "$SOURCE_DIR/vmlinuz-extracted.bin" "$PIN_VMLINUZ_EXTRACTED" \
    "Delete Resources/LinuxVM/vmlinuz-extracted.bin and re-run ./Scripts/fetch-alpine-arm64.sh."
check_file "initramfs-virt"        "$SOURCE_DIR/initramfs-virt"        "$PIN_INITRAMFS"         \
    "Re-run ./Scripts/build-alpine-rootfs.sh --update-sha (then rerun ./build.sh)."
printf '\n'

# Bundle check (what ships inside .app).
printf '%sBundle (Biscuits.app/Contents/Resources/LinuxVM/)%s\n' "$BOLD" "$RESET"
if [ ! -d "$BUNDLE_DIR" ]; then
    printf '  %s(bundle dir does not exist — run ./build.sh first)%s\n\n' "$YELLOW" "$RESET"
    if [ "$WORST_EXIT" -lt 2 ]; then WORST_EXIT=2; fi
    MISSING_NOTES="$MISSING_NOTES\n  - bundle dir: $BUNDLE_DIR (run ./build.sh)"
else
    check_file "rootfs.img"            "$BUNDLE_DIR/rootfs.img"            "$PIN_ROOTFS"            \
        "Run ./build.sh to refresh the bundle."
    check_file "vmlinuz-extracted.bin" "$BUNDLE_DIR/vmlinuz-extracted.bin" "$PIN_VMLINUZ_EXTRACTED" \
        "Run ./build.sh to refresh the bundle."
    check_file "initramfs-virt"        "$BUNDLE_DIR/initramfs-virt"        "$PIN_INITRAMFS"         \
        "Run ./build.sh to refresh the bundle."
    printf '\n'
fi

# Summary line + grouped recovery notes.
case "$WORST_EXIT" in
    0)
        printf '%sAll bundled artifacts match pinned SHAs.%s\n' "$GREEN" "$RESET"
        ;;
    1)
        printf '%sFAIL%s: one or more SHA mismatches detected.\n' "$RED" "$RESET"
        printf 'Details:%b\n' "$MISMATCH_NOTES"
        ;;
    2)
        printf '%sFAIL%s: one or more required files missing.\n' "$RED" "$RESET"
        if [ -n "$MISMATCH_NOTES" ]; then
            printf 'Mismatches:%b\n' "$MISMATCH_NOTES"
        fi
        if [ -n "$MISSING_NOTES" ]; then
            printf 'Missing:%b\n' "$MISSING_NOTES"
        fi
        printf 'Run ./build.sh to (re)populate Biscuits.app.\n'
        ;;
esac

exit "$WORST_EXIT"
