#!/bin/bash
# smoke-test-rebuilt-rootfs.sh -- End-to-end smoke verification for the
# rebuilt Alpine VM bundle.
#
# After Coder 1 rebuilds rootfs.img (Phase 4 chromium removal etc.) and
# Phase 8 / Phase 4b overlay + installer changes ship, the user needs a
# fast offline check that the .app on disk is shippable BEFORE booting it.
#
# This script verifies the BUNDLED ARTIFACTS only -- it does NOT boot the
# VM. Booting requires the user driving GUI flows / VM hardware, which is
# out of scope here. The XCTest scaffolding in
# Tests/BiscuitsTests/RebuiltRootfsSmokeTests.swift covers the test-mode
# invariants that don't need a live VM.
#
# What this script checks:
#
#   1. rootfs.img exists and is between 700 MB and 1200 MB
#      (the Option B chromium-bundled + truncate size band; lower bound
#      covers chromium + Recommended set, upper bound matches
#      ROOTFS_SIZE_MB=1200 in Scripts/build-alpine-rootfs.sh).
#   2. rootfs.img SHA-256 matches `ISO_SHA256_EXPECTED` in build.sh -- the
#      same pinned constant the build pipeline verifies at copy time.
#   3. initramfs-virt exists and its SHA-256 matches
#      `INITRAMFS_SHA256_EXPECTED` in build.sh.
#   4. vmlinuz-extracted.bin exists (and its SHA-256 matches
#      `VMLINUZ_EXTRACTED_SHA256_EXPECTED` in build.sh -- defense in depth,
#      not explicitly required by the task but trivial to add since the
#      constant is right there).
#   5. The .app binary is ad-hoc codesigned (`codesign --verify --deep
#      --strict`). This is the same check `build.sh` runs at the end of
#      every build -- re-running it here catches the case where someone
#      poked at the bundle after build (xattr, in-place patch, etc.).
#   6. Info.plist has `NSHumanReadableCopyright` and a current
#      `CFBundleVersion`.
#
# Usage:
#   ./Scripts/smoke-test-rebuilt-rootfs.sh
#
# Exit codes:
#   0 - all checks PASS
#   1 - one or more checks FAIL
#   2 - bundle not present (run ./build.sh first)
#
# Defense-in-depth note (matches build.sh BUG-21 narrative): the three
# pinned SHA-256 constants below MUST stay in sync with build.sh and
# Scripts/fetch-alpine-arm64.sh. If you bump a bundle artifact, bump all
# three places.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_BUNDLE="$REPO_ROOT/Biscuits.app"
LINUX_VM_DIR="$APP_BUNDLE/Contents/Resources/LinuxVM"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/Biscuits"
INFO_PLIST="$APP_BUNDLE/Contents/Info.plist"

# Pinned SHA-256 constants. Read from build.sh — single source of truth.
# Previously duplicated here; dual hardcoding drifted out of sync when
# build-alpine-rootfs.sh's `--update-sha` patched build.sh but not this
# script. Reading dynamically eliminates the dual-pin drift class.
BUILD_SH="$REPO_ROOT/build.sh"
ISO_SHA256_EXPECTED="$(awk -F'"' '/ISO_SHA256_EXPECTED=/ {print $2; exit}' "$BUILD_SH")"
VMLINUZ_EXTRACTED_SHA256_EXPECTED="$(awk -F'"' '/VMLINUZ_EXTRACTED_SHA256_EXPECTED=/ {print $2; exit}' "$BUILD_SH")"
INITRAMFS_SHA256_EXPECTED="$(awk -F'"' '/INITRAMFS_SHA256_EXPECTED=/ {print $2; exit}' "$BUILD_SH")"
if [ -z "$ISO_SHA256_EXPECTED" ] || [ -z "$VMLINUZ_EXTRACTED_SHA256_EXPECTED" ] || [ -z "$INITRAMFS_SHA256_EXPECTED" ]; then
    echo "ERROR: failed to extract pinned SHAs from $BUILD_SH" >&2
    exit 2
fi

# Option B (chromium bundled + truncate) rootfs size band: 700-1200 MB.
# Lower bound covers chromium + Recommended set; upper bound matches
# ROOTFS_SIZE_MB=1200 in Scripts/build-alpine-rootfs.sh (the raw allocation
# before truncate). Inclusive bounds. Bytes (1 MB == 1_048_576).
ROOTFS_MIN_BYTES=$((700 * 1024 * 1024))
ROOTFS_MAX_BYTES=$((1200 * 1024 * 1024))

# Pretty printers. No emoji per project convention.
PASS_COUNT=0
FAIL_COUNT=0
FAILED_CHECKS=()

pass() {
    printf "[PASS] %s\n" "$1"
    PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
    printf "[FAIL] %s\n" "$1"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILED_CHECKS+=("$1")
}

section() {
    printf "\n=== %s ===\n" "$1"
}

# Sanity gate: bundle must exist before we run any checks.
if [ ! -d "$APP_BUNDLE" ]; then
    printf "ERROR: Biscuits.app not found at %s\n" "$APP_BUNDLE" >&2
    printf "Run ./build.sh first.\n" >&2
    exit 2
fi

# Portable file size in bytes. macOS stat(1) and GNU stat(1) differ; try
# both. Falls back to wc -c if neither works (extremely unlikely on macOS,
# but the rootfs is large so wc -c is slow -- only as a last resort).
file_size_bytes() {
    local path="$1"
    if stat -f%z "$path" >/dev/null 2>&1; then
        stat -f%z "$path"
    elif stat -c%s "$path" >/dev/null 2>&1; then
        stat -c%s "$path"
    else
        wc -c <"$path" | tr -d ' '
    fi
}

# shasum is BSD-shipped on macOS; -a 256 selects SHA-256.
file_sha256() {
    shasum -a 256 "$1" | awk '{print $1}'
}

# Read a string-valued key out of Info.plist using PlistBuddy. Empty
# string if the key is absent or not a string.
plist_string() {
    local key="$1"
    /usr/libexec/PlistBuddy -c "Print :$key" "$INFO_PLIST" 2>/dev/null || true
}

# 1. rootfs.img exists and is between 700 MB and 1200 MB.
section "Check 1: rootfs.img size (700-1200 MB)"
if [ ! -f "$LINUX_VM_DIR/rootfs.img" ]; then
    fail "rootfs.img missing at $LINUX_VM_DIR/rootfs.img"
else
    SIZE=$(file_size_bytes "$LINUX_VM_DIR/rootfs.img")
    SIZE_MB=$((SIZE / 1024 / 1024))
    if [ "$SIZE" -ge "$ROOTFS_MIN_BYTES" ] && [ "$SIZE" -le "$ROOTFS_MAX_BYTES" ]; then
        pass "rootfs.img is ${SIZE_MB} MB (within 700-1200 MB band)"
    else
        fail "rootfs.img is ${SIZE_MB} MB (outside 700-1200 MB band; Option B chromium-bundled expected)"
    fi
fi

# 2. rootfs.img SHA-256.
section "Check 2: rootfs.img SHA-256 vs ISO_SHA256_EXPECTED"
if [ ! -f "$LINUX_VM_DIR/rootfs.img" ]; then
    fail "rootfs.img missing -- cannot hash"
else
    ACTUAL=$(file_sha256 "$LINUX_VM_DIR/rootfs.img")
    if [ "$ACTUAL" = "$ISO_SHA256_EXPECTED" ]; then
        pass "rootfs.img SHA-256 matches pinned constant"
    else
        fail "rootfs.img SHA-256 mismatch"
        printf "       expected: %s\n" "$ISO_SHA256_EXPECTED"
        printf "       actual:   %s\n" "$ACTUAL"
    fi
fi

# 3. initramfs-virt exists and SHA matches.
section "Check 3: initramfs-virt SHA-256 vs INITRAMFS_SHA256_EXPECTED"
if [ ! -f "$LINUX_VM_DIR/initramfs-virt" ]; then
    fail "initramfs-virt missing at $LINUX_VM_DIR/initramfs-virt"
else
    ACTUAL=$(file_sha256 "$LINUX_VM_DIR/initramfs-virt")
    if [ "$ACTUAL" = "$INITRAMFS_SHA256_EXPECTED" ]; then
        pass "initramfs-virt SHA-256 matches pinned constant"
    else
        fail "initramfs-virt SHA-256 mismatch"
        printf "       expected: %s\n" "$INITRAMFS_SHA256_EXPECTED"
        printf "       actual:   %s\n" "$ACTUAL"
    fi
fi

# 4. vmlinuz-extracted.bin exists (+ SHA defense in depth).
section "Check 4: vmlinuz-extracted.bin present (+ SHA-256 cross-check)"
if [ ! -f "$LINUX_VM_DIR/vmlinuz-extracted.bin" ]; then
    fail "vmlinuz-extracted.bin missing at $LINUX_VM_DIR/vmlinuz-extracted.bin"
else
    ACTUAL=$(file_sha256 "$LINUX_VM_DIR/vmlinuz-extracted.bin")
    if [ "$ACTUAL" = "$VMLINUZ_EXTRACTED_SHA256_EXPECTED" ]; then
        pass "vmlinuz-extracted.bin SHA-256 matches pinned constant"
    else
        fail "vmlinuz-extracted.bin SHA-256 mismatch"
        printf "       expected: %s\n" "$VMLINUZ_EXTRACTED_SHA256_EXPECTED"
        printf "       actual:   %s\n" "$ACTUAL"
    fi
fi

# 5. Codesign verify.
section "Check 5: codesign --verify --deep --strict on Biscuits.app"
if [ ! -f "$APP_BINARY" ]; then
    fail "Biscuits Mach-O missing at $APP_BINARY"
else
    if codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null 2>&1; then
        pass "codesign --verify --deep --strict succeeds"
    else
        # Re-run with output so the user sees the actual reason.
        CODESIGN_OUT=$(codesign --verify --deep --strict "$APP_BUNDLE" 2>&1 || true)
        fail "codesign --verify --deep --strict failed: $CODESIGN_OUT"
    fi
fi

# 6. Info.plist has NSHumanReadableCopyright + CFBundleVersion.
section "Check 6: Info.plist (NSHumanReadableCopyright + CFBundleVersion)"
if [ ! -f "$INFO_PLIST" ]; then
    fail "Info.plist missing at $INFO_PLIST"
else
    COPYRIGHT=$(plist_string "NSHumanReadableCopyright")
    VERSION=$(plist_string "CFBundleVersion")
    if [ -z "$COPYRIGHT" ]; then
        fail "NSHumanReadableCopyright key is missing or empty"
    else
        pass "NSHumanReadableCopyright present: $COPYRIGHT"
    fi
    # "Current" version: non-empty and not the literal placeholder "0".
    # We accept "1", "1.0", "1.2.3", "2026.05.21" patterns. Reject empty
    # or "0".
    if [ -z "$VERSION" ] || [ "$VERSION" = "0" ]; then
        fail "CFBundleVersion missing or set to '0'"
    else
        pass "CFBundleVersion present: $VERSION"
    fi
fi

# Summary.
section "Summary"
printf "PASS: %d\n" "$PASS_COUNT"
printf "FAIL: %d\n" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -gt 0 ]; then
    printf "\nFailing checks:\n"
    for c in "${FAILED_CHECKS[@]}"; do
        printf "  - %s\n" "$c"
    done
    exit 1
fi
exit 0
