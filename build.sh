#!/bin/bash
# build.sh — Build Biscuits and refresh the local .app bundle.
#
# Usage:
#   ./build.sh                  # build the macOS app
#   ./build.sh eval [args...]   # build, then run the eval CLI
#   ./build.sh clean            # remove build outputs and the local app bundle
#
# Large Linux VM artifacts are intentionally not committed to the public repo.
# If Resources/LinuxVM/ contains a complete verified image set, this script
# bundles it into Biscuits.app. Otherwise it builds the app without the VM
# images; the app can still use a complete image set from Application Support.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="$SCRIPT_DIR/Biscuits.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/Biscuits"
PRODUCT="Biscuits"

# Pinned SHA-256 values for a complete generated VM image set. These match the
# scripts under Scripts/ and are used when Resources/LinuxVM/ is present.
ISO_SHA256_EXPECTED="c80f4541c96dcdacd4c603596aa8bc9e1ea2d16a8a0affb546a86f50f6554eef"
VMLINUZ_EXTRACTED_SHA256_EXPECTED="63d649a718b4e9e3b07e9f39cff456001d9689aa0a9ff393a6ff9e9a991a3fe9"
INITRAMFS_SHA256_EXPECTED="d639d3098230d9eaa6fd9ec45e162fb951c9a13bd7f5ea0192910345c2c6483b"

verify_sha() {
    local file="$1"
    local expected="$2"
    local actual
    actual=$(shasum -a 256 "$file" | awk '{print $1}')
    if [ "$actual" != "$expected" ]; then
        echo "ERROR: $(basename "$file") SHA-256 mismatch" >&2
        echo "  expected: $expected" >&2
        echo "  actual:   $actual" >&2
        exit 1
    fi
}

copy_resource_bundles() {
    local bin_path="$1"
    local resources_dir="$APP_BUNDLE/Contents/Resources"
    mkdir -p "$resources_dir"
    for bundle in "$bin_path"/*.bundle; do
        [ -d "$bundle" ] || continue
        local bundle_name
        bundle_name="$(basename "$bundle")"
        rm -rf "$resources_dir/$bundle_name"
        cp -R "$bundle" "$resources_dir/$bundle_name"
    done
}

copy_vm_images_if_present() {
    local source_dir="$SCRIPT_DIR/Resources/LinuxVM"
    local dest_dir="$APP_BUNDLE/Contents/Resources/LinuxVM"
    local required=(rootfs.img vmlinuz-extracted.bin initramfs-virt)

    for file in "${required[@]}"; do
        if [ ! -f "$source_dir/$file" ]; then
            rm -rf "$dest_dir"
            echo "Note: VM images not bundled. To create a self-contained app, populate Resources/LinuxVM/ first."
            return 0
        fi
    done

    verify_sha "$source_dir/rootfs.img" "$ISO_SHA256_EXPECTED"
    verify_sha "$source_dir/vmlinuz-extracted.bin" "$VMLINUZ_EXTRACTED_SHA256_EXPECTED"
    verify_sha "$source_dir/initramfs-virt" "$INITRAMFS_SHA256_EXPECTED"

    mkdir -p "$dest_dir"
    cp "$source_dir/rootfs.img" "$dest_dir/rootfs.img"
    cp "$source_dir/vmlinuz-extracted.bin" "$dest_dir/vmlinuz-extracted.bin"
    cp "$source_dir/initramfs-virt" "$dest_dir/initramfs-virt"
    rm -f "$dest_dir/vmlinuz"
    echo "Linux VM images bundled and SHA-256 verified."
}

sign_app_if_possible() {
    if ! command -v codesign >/dev/null 2>&1; then
        return 0
    fi

    local entitlements="$SCRIPT_DIR/Resources/Biscuits.entitlements"
    if [ -f "$entitlements" ]; then
        codesign --force --deep --sign - \
            --entitlements "$entitlements" \
            --options runtime \
            "$APP_BUNDLE"
    else
        codesign --force --deep --sign - "$APP_BUNDLE"
    fi
    codesign --verify --deep --strict "$APP_BUNDLE"
}

build_app() {
    cd "$SCRIPT_DIR"
    swift build --product "$PRODUCT"

    local bin_path
    local built_binary
    bin_path="$(swift build --show-bin-path 2>/dev/null)"
    built_binary="$bin_path/$PRODUCT"

    if [ ! -f "$built_binary" ]; then
        echo "ERROR: build failed; binary not found at $built_binary" >&2
        exit 1
    fi

    mkdir -p "$APP_BUNDLE/Contents/MacOS"
    mkdir -p "$APP_BUNDLE/Contents/Resources"
    cp "$built_binary" "$APP_BINARY"
    cp "$SCRIPT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

    if [ -f "$SCRIPT_DIR/Resources/Biscuits.entitlements" ]; then
        cp "$SCRIPT_DIR/Resources/Biscuits.entitlements" \
            "$APP_BUNDLE/Contents/Resources/Biscuits.entitlements"
    fi
    if [ -f "$SCRIPT_DIR/Resources/Biscuits.icns" ]; then
        cp "$SCRIPT_DIR/Resources/Biscuits.icns" \
            "$APP_BUNDLE/Contents/Resources/Biscuits.icns"
    fi

    copy_resource_bundles "$bin_path"
    copy_vm_images_if_present

    xattr -cr "$APP_BUNDLE" 2>/dev/null || true
    sign_app_if_possible

    echo "$built_binary"
}

case "${1:-build}" in
    build|"")
        build_app >/dev/null
        echo "Done! Biscuits.app is ready."
        echo "Open with: open \"$APP_BUNDLE\""
        ;;
    eval)
        shift
        BIN="$(build_app)"
        "$BIN" --eval "$@"
        ;;
    clean)
        rm -rf "$SCRIPT_DIR/.build" "$SCRIPT_DIR/.swiftpm" "$APP_BUNDLE" "$SCRIPT_DIR/Package.resolved"
        echo "Cleaned build outputs."
        ;;
    *)
        echo "Unknown subcommand: $1" >&2
        echo "Usage: $0 [build|eval|clean]" >&2
        exit 2
        ;;
esac
