#!/bin/bash
# build.sh — Build Biscuits and update the .app bundle.
#
# Usage:
#   ./build.sh             # build the .app bundle (default)
#   ./build.sh eval        # build then run the agent eval suite
#   ./build.sh eval --filter memory   # subset of cases
#
# The `eval` subcommand corresponds to the `make eval` target the agent eval
# spec asks for. It builds the binary, then invokes it with the `--eval` flag
# so the same binary serves as both the SwiftUI app and the `biscuits-eval` CLI.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$SCRIPT_DIR/Biscuits.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/Biscuits"

build_binary() {
    echo "Building Biscuits..."
    cd "$SCRIPT_DIR"
    swift build 2>&1 | grep -v "warning:" || [[ ${PIPESTATUS[0]} -eq 0 ]]

    BIN_PATH=$(swift build --show-bin-path 2>/dev/null)
    BUILT_BINARY="$BIN_PATH/Biscuits"

    if [ ! -f "$BUILT_BINARY" ]; then
        echo "ERROR: Build failed — binary not found at $BUILT_BINARY"
        exit 1
    fi

    # Copy binary into .app bundle
    cp "$BUILT_BINARY" "$APP_BINARY"

    # Sync Info.plist into .app bundle
    cp "$SCRIPT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

    # Copy SPM resource bundles into the .app Resources directory.
    # SPM builds .bundle directories next to the binary; the app loads them
    # via Bundle.main.resourceURL at runtime.
    RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"
    mkdir -p "$RESOURCES_DIR"
    for bundle in "$BIN_PATH"/*.bundle; do
        [ -d "$bundle" ] || continue
        bundle_name="$(basename "$bundle")"
        # Remove stale copy, then sync fresh
        rm -rf "$RESOURCES_DIR/$bundle_name"
        cp -R "$bundle" "$RESOURCES_DIR/$bundle_name"
    done

    # Bundle VM images (vmlinuz + rootfs.img) into the .app if available.
    # This makes the .app self-contained — users don't need to provide their own
    # images. If not found, the app still works (falls back to ~/Library/App Support).
    VM_SOURCE_DIR="$HOME/Library/Application Support/Biscuits/v2/LinuxVM"
    VM_DEST_DIR="$RESOURCES_DIR/LinuxVM"
    VM_FOUND=0
    mkdir -p "$VM_DEST_DIR"
    if [ -f "$VM_SOURCE_DIR/vmlinuz" ]; then
        echo "Bundling vmlinuz into .app..."
        cp "$VM_SOURCE_DIR/vmlinuz" "$VM_DEST_DIR/vmlinuz"
        VM_FOUND=1
    fi
    if [ -f "$VM_SOURCE_DIR/rootfs.img" ]; then
        echo "Bundling rootfs.img into .app..."
        cp "$VM_SOURCE_DIR/rootfs.img" "$VM_DEST_DIR/rootfs.img"
        VM_FOUND=1
    fi
    if [ "$VM_FOUND" -eq 1 ]; then
        # Also bundle initrd.img if present (optional)
        if [ -f "$VM_SOURCE_DIR/initrd.img" ]; then
            cp "$VM_SOURCE_DIR/initrd.img" "$VM_DEST_DIR/initrd.img"
        fi
        echo "VM images bundled successfully."
    else
        echo "Note: VM images not found — they can be added later"
        # Clean up empty directory
        rmdir "$VM_DEST_DIR" 2>/dev/null || true
    fi

    # Copy entitlements for reference (not embedded — use codesign for that)
    if [ -f "$SCRIPT_DIR/Resources/Biscuits.entitlements" ]; then
        cp "$SCRIPT_DIR/Resources/Biscuits.entitlements" "$APP_BUNDLE/Contents/Resources/Biscuits.entitlements"
    fi

    # Strip the quarantine attribute so macOS doesn't block it
    xattr -cr "$APP_BUNDLE" 2>/dev/null || true

    echo "$BUILT_BINARY"
}

case "${1:-build}" in
    eval)
        shift
        BIN=$(build_binary)
        echo ""
        echo "Running eval suite via $BIN --eval $*"
        echo ""
        # Run the eval CLI baked into the same binary. Exits 0 on full pass,
        # 1 on any failure, 2 on configuration errors.
        "$BIN" --eval "$@"
        ;;
    build|"")
        build_binary > /dev/null
        echo "Done! Biscuits.app is ready."
        echo "Open with:  open \"$APP_BUNDLE\""
        ;;
    *)
        echo "Unknown subcommand: $1"
        echo "Usage: $0 [build|eval]"
        exit 2
        ;;
esac
