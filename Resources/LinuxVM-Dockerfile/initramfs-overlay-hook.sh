#!/bin/sh
# initramfs-overlay-hook.sh — Biscuits persistent overlay root hook.
#
# This file is copied into the custom Alpine initramfs by
# `Resources/LinuxVM-Dockerfile/Dockerfile`. The Phase 7 host-side wiring in
# `Sources/Biscuits/LinuxVM/LinuxVMHost.swift` (2026-05-20):
#
#   - Attaches the overlay disk as the second virtio-blk (`/dev/vdb`).
#   - Flips the bundled rootfs to `readOnly: true` at the VZ layer.
#   - Sets `root=/dev/vda ro` + `biscuits_overlay=1` on the kernel cmdline.
#   - Falls back to mounting `/dev/vdb` at `/overlay` post-boot for the
#     in-app package installer to write to `/overlay/var/cache/apk/`.
#
# That fallback is NOT full overlay semantics — system paths
# (`/usr/bin`, `/lib`, …) remain read-only and any tool that writes to
# them WILL fail. The real fix is this script, which needs to run INSIDE
# the Alpine initramfs BEFORE pivot_root, and which needs the rootfs build
# pipeline (`Resources/LinuxVM-Dockerfile/Dockerfile` + the fetch / mkinitfs
# pipeline) to bundle the script as an init-time hook.
#
# WIRING STEPS:
#
#   1. Install this script into the Alpine rootfs at
#      `/usr/share/biscuits/initramfs-overlay-hook.sh` and list it in
#      `/etc/mkinitfs/features.d/biscuits-overlay.files`.
#
#   2. Register the feature in `/etc/mkinitfs/mkinitfs.conf` so
#      `mkinitfs` includes it in the next initramfs build:
#
#        features="ata base ide scsi usb virtio nvme ext4 biscuits-overlay"
#
#   3. Patch `/usr/share/mkinitfs/initramfs-init` to call this hook after
#      Alpine mounts `/sysroot`, then re-run `mkinitfs` inside the rootfs
#      build to regenerate `initramfs-virt` with the hook baked in.
#
#   4. Re-fetch / rebuild the bundled `initramfs-virt` at
#      `Resources/LinuxVM/initramfs-virt`.
#
#   5. Verify the hook fires by booting and inspecting `/proc/mounts`:
#      `/` should appear as `overlay overlay rw …` instead of `/dev/vda`
#      as ext4. The fallback `/overlay` post-boot mount in
#      `setupGuestEnvironment()` remains as a recovery path and skips
#      itself when `/` is already overlayfs.
#
# ==========================================================================
# THE INITRAMFS HOOK — runs after Alpine mounts /sysroot and before switch_root.
# ==========================================================================

set -u

OVERLAY_DEVICE="${BISCUITS_OVERLAY_DEVICE:-/dev/vdb}"
SYSROOT="${BISCUITS_SYSROOT:-/sysroot}"
LOWER_MOUNT="${BISCUITS_LOWER_MOUNT:-/media/root-ro}"
UPPER_MOUNT="${BISCUITS_UPPER_MOUNT:-/media/root-rw}"

# Bail out if the overlay sentinel isn't on the cmdline. We share an
# initramfs with non-overlay builds (the fallback `/overlay` mount in the
# host code works without an initramfs hook), so this guard prevents the
# hook from ever modifying the rootfs path on a build that didn't ask
# for it.
if ! grep -q 'biscuits_overlay=1' /proc/cmdline; then
    exit 0
fi

# === Step 1 — first-boot ext4 format ====================================
#
# /dev/vdb arrives as a raw zero-filled disk on the very first boot. If we
# see no recognised filesystem signature (blkid returns empty / non-zero),
# `mkfs.ext4 -F` formats it in place. Subsequent boots see the ext4
# superblock and skip this step.
if ! blkid "$OVERLAY_DEVICE" >/dev/null 2>&1; then
    echo "[biscuits-overlay] formatting $OVERLAY_DEVICE as ext4 (first boot)"
    mkfs.ext4 -F -L biscuits-overlay "$OVERLAY_DEVICE" || {
        echo "[biscuits-overlay] mkfs.ext4 failed — falling back to bare rootfs"
        exit 0
    }
fi

# === Step 2 — mount the overlay upper / work dirs =======================
#
# The overlayfs requires three directories on the same filesystem:
#   - lower (read-only) → the rootfs Alpine mounted at /sysroot
#   - upper (writable)  → $UPPER_MOUNT/upper, holds the diff vs lower
#   - work  (workspace) → $UPPER_MOUNT/work, overlayfs-internal scratch
#
# We mount /dev/vdb at $UPPER_MOUNT, then create upper/ and work/ inside it.
# $UPPER_MOUNT itself becomes the persistent overlay scratch; upper/ is the
# overlayfs upper dir; work/ is sibling-required by the overlayfs driver.
mkdir -p "$UPPER_MOUNT"
mount -t ext4 "$OVERLAY_DEVICE" "$UPPER_MOUNT" || {
    echo "[biscuits-overlay] mount $OVERLAY_DEVICE $UPPER_MOUNT failed — falling back"
    exit 0
}
mkdir -p "$UPPER_MOUNT/upper" "$UPPER_MOUNT/work"

# === Step 3 — assemble overlayfs ========================================
#
# The Alpine initramfs has already mounted the bundled rootfs (ext4 on
# /dev/vda, read-only because we asked for `root=/dev/vda ro`) at /sysroot.
# Move that mount to $LOWER_MOUNT, then mount the overlay at /sysroot so
# Alpine's standard switch_root sequence proceeds against the overlay rather
# than the bare rootfs.
#
# NOTE: this requires the kernel to support overlayfs. Alpine's `virt`
# kernel for arm64 ships overlayfs built-in (verified in
# Alpine 3.21.7 config-virt). If a future Alpine version makes overlayfs
# a loadable module, add `modprobe overlay` before the mount.
mkdir -p "$LOWER_MOUNT"
mount -o move "$SYSROOT" "$LOWER_MOUNT" || {
    echo "[biscuits-overlay] mount -o move $SYSROOT $LOWER_MOUNT failed — falling back"
    umount "$UPPER_MOUNT"
    exit 0
}

mount -t overlay overlay \
    -o "lowerdir=$LOWER_MOUNT,upperdir=$UPPER_MOUNT/upper,workdir=$UPPER_MOUNT/work" \
    "$SYSROOT" || {
    echo "[biscuits-overlay] mount -t overlay failed — falling back"
    mount -o move "$LOWER_MOUNT" "$SYSROOT"
    umount "$UPPER_MOUNT"
    exit 0
}

echo "[biscuits-overlay] overlayfs ready (upper=$OVERLAY_DEVICE, lower=$LOWER_MOUNT, work=$UPPER_MOUNT/work)"
exit 0
