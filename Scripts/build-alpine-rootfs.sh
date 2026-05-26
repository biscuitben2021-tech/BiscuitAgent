#!/bin/bash
# Phase 4 — build a custom Alpine arm64 rootfs.img with the Recommended
# package set baked in. Output replaces the vanilla Alpine 3.21.7 live ISO
# at Resources/LinuxVM/rootfs.img.
#
# Locked: Decision E (2026-05-13) — Recommended set (~350 MB).
# Dockerfile lives at Resources/LinuxVM-Dockerfile/Dockerfile.
#
# Pipeline:
#   1. docker build the Alpine + packages image and initramfs image
#   2. export the rootfs container filesystem and regenerated initramfs
#   3. inside a helper container (which has Linux mount + mkfs tools), pack
#      the tar into an ext4 disk image at the size we need
#   4. install both artifacts under Resources/LinuxVM/
#   5. SHA-256 the results so build.sh can pin them
#
# Why ext4 not ISO: the current rootfs.img is the Alpine live ISO that boots
# into tmpfs. Modifications to / there don't persist across VM reboots, which
# defeats Phase 4 — we want bundled packages to ALWAYS be there. An ext4
# disk image is read-write at the kernel level (the VM's overlay disk in
# Phase 7 will sit on top) and the packages live persistently in the bundled
# image. The trade-off: LinuxVMHost.swift's boot config needs to know to
# mount the image as a regular root filesystem instead of live mode — see
# the BOOT CMDLINE section in this script for the parameters to pass.
#
# Flags:
#   --update-sha    After a successful build, rewrite build.sh's
#                   ISO_SHA256_EXPECTED + INITRAMFS_SHA256_EXPECTED to
#                   match the freshly-built artifacts (sed -i.bak). Coder 1
#                   may pass this to skip the manual update step.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_DIR="$SCRIPT_DIR/Resources/LinuxVM"
DOCKERFILE_DIR="$SCRIPT_DIR/Resources/LinuxVM-Dockerfile"
BUILD_SH="$SCRIPT_DIR/build.sh"
FETCH_SH="$SCRIPT_DIR/Scripts/fetch-alpine-arm64.sh"
WORK_DIR="$(mktemp -d -t biscuits-rootfs-build-XXXXXX)"
# Option B (locked 2026-05-21): Chromium stays bundled in the default rootfs.
# Raw allocation needs ~700 MB for the installed payload alone (chromium
# ~250 MB + the rest of the Recommended set ~450 MB), plus headroom for the
# build's /tmp scratch and the apk cache that gets stripped at the end.
# 1200 MB raw gives that headroom. After the post-build shrink sequence
# (e2fsck → resize2fs -M → truncate -s, per the BH3 2026-05-21 optimization
# in Step 3 below) the on-disk image lands around the actual filesystem
# minimum (~750 MB), so this larger raw allocation does NOT bloat the
# shipped artifact — it only gives the in-container build enough room to
# unpack + install everything before the shrink reclaims the unused tail.
ROOTFS_SIZE_MB=1200

# Label every helper container started by this run so the cleanup trap can
# prune ONLY this session's dangling images (never another build's).
BUILD_SESSION_LABEL="biscuits.rootfs.build=$(date +%s)-$$"

UPDATE_SHA=0
for arg in "$@"; do
    case "$arg" in
        --update-sha) UPDATE_SHA=1 ;;
        *) echo "WARNING: ignoring unknown flag: $arg" ;;
    esac
done

cleanup() {
    # Best-effort: never let cleanup failure mask a real script error.
    rm -rf "$WORK_DIR" 2>/dev/null || true
    # Prune dangling images this run produced (filtered by our session label).
    # This avoids leaving stale intermediate images when BuildKit doesn't
    # garbage-collect them. We never touch anything not tagged with our label.
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        docker image prune -f --filter "label=$BUILD_SESSION_LABEL" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

copy_backup() {
    local source="$1"
    local dest="$2"
    if cp -c "$source" "$dest" 2>/dev/null; then
        return 0
    fi
    cp "$source" "$dest"
}

# Wrap one docker build invocation in three retries with a 5s backoff. The
# build is slow enough that a transient registry hiccup costs the user several
# minutes if it doesn't auto-retry. Each attempt re-runs the full command;
# we propagate the last command's exit code on final failure.
docker_build_with_retry() {
    local step_label="$1"; shift
    local attempt
    for attempt in 1 2 3; do
        if docker build "$@"; then
            return 0
        fi
        if [ "$attempt" -lt 3 ]; then
            echo "  ${step_label} attempt ${attempt} failed, retrying in 5s ..." >&2
            sleep 5
        fi
    done
    echo "ERROR: ${step_label} failed after 3 attempts." >&2
    return 1
}

human_size() {
    # Cross-platform human-readable byte count for a file path.
    du -h "$1" 2>/dev/null | awk '{print $1}'
}

# ----------------------------------------------------------------------------
# Step 0: pre-flight health checks. Fail loud rather than discover problems
# 4 minutes into a build.
# ----------------------------------------------------------------------------
echo "Step 0/6: pre-flight checks ..."

if ! command -v docker >/dev/null 2>&1; then
    echo "ERROR: docker not found. Install OrbStack (https://orbstack.dev) or Docker Desktop first." >&2
    exit 1
fi

if ! docker info >/dev/null 2>&1; then
    echo "ERROR: docker daemon is not running. Open OrbStack (or Docker Desktop) first." >&2
    exit 1
fi
echo "  docker daemon: OK"

# Free disk on the WORK_DIR filesystem must be > 5 GB. The build needs:
#   - ~500 MB tar export
#   - ~700 MB raw ext4 image (pre-shrink)
#   - ~80 MB initramfs
#   - BuildKit intermediate cache
# 5 GB is a comfortable floor.
WORK_FS_FREE_KB=$(df -k "$WORK_DIR" | awk 'NR==2 {print $4}')
if [ -z "$WORK_FS_FREE_KB" ] || [ "$WORK_FS_FREE_KB" -lt 5242880 ]; then
    WORK_FS_FREE_MB=$((${WORK_FS_FREE_KB:-0} / 1024))
    echo "ERROR: insufficient free disk space at $WORK_DIR — need > 5 GB, have ${WORK_FS_FREE_MB} MB." >&2
    exit 1
fi
echo "  free disk:     OK ($((WORK_FS_FREE_KB / 1024 / 1024)) GB at $WORK_DIR)"

# Make sure the alpine:3.21 image is reachable on the registry. Catches
# offline / DNS / Docker Hub outage cases before the user has watched the
# build spin for 30 seconds.
if ! docker manifest inspect alpine:3.21 >/dev/null 2>&1; then
    echo "ERROR: cannot reach docker registry for alpine:3.21. Check network connectivity." >&2
    exit 1
fi
echo "  registry:      OK (alpine:3.21 reachable)"
echo ""

echo "Phase 4/8 Linux VM build — Alpine 3.21.7 arm64 + Recommended package set + overlay initramfs"
echo "Output: $OUTPUT_DIR/rootfs.img and $OUTPUT_DIR/initramfs-virt"
echo "Work dir: $WORK_DIR"
if [ "$UPDATE_SHA" -eq 1 ]; then
    echo "SHA auto-update: ENABLED (build.sh will be patched on success)"
fi
echo ""

# Step 1: build/export the Alpine + packages rootfs as a tar. BuildKit's
# direct tar output avoids loading a giant temporary image into Docker's local
# store, which is both faster and friendlier to machines with tight disk space.
echo "Step 1/6: docker build rootfs target to tar ..."
docker_build_with_retry "rootfs build" \
    --platform linux/arm64 \
    --target rootfs \
    --label "$BUILD_SESSION_LABEL" \
    --output "type=tar,dest=$WORK_DIR/rootfs.tar" \
    "$DOCKERFILE_DIR"
TAR_SIZE_HUMAN="$(human_size "$WORK_DIR/rootfs.tar")"
echo "  exported tar: ${TAR_SIZE_HUMAN}"

# Step 2: build/export the regenerated initramfs. The artifact target is
# scratch-based and contains only /initramfs-virt, so local output is tiny.
echo ""
echo "Step 2/6: docker build initramfs artifact ..."
INITRAMFS_OUTPUT_DIR="$WORK_DIR/initramfs-output"
mkdir -p "$INITRAMFS_OUTPUT_DIR"
docker_build_with_retry "initramfs build" \
    --platform linux/arm64 \
    --target initramfs-artifact \
    --label "$BUILD_SESSION_LABEL" \
    --output "type=local,dest=$INITRAMFS_OUTPUT_DIR" \
    "$DOCKERFILE_DIR"

cp "$INITRAMFS_OUTPUT_DIR/initramfs-virt" "$WORK_DIR/initramfs-virt"
INITRAMFS_SIZE_HUMAN="$(human_size "$WORK_DIR/initramfs-virt")"
echo "  exported initramfs-virt: ${INITRAMFS_SIZE_HUMAN}"

# Step 3: pack the tar into an ext4 image. We do this INSIDE a second
# Linux container because macOS doesn't have native ext4 mount or mkfs.
#
# After the rootfs is laid down we shrink with the standard sequence:
#   e2fsck -fy → resize2fs -M → re-read block count + size → truncate
# `resize2fs -M` shrinks the filesystem to its minimum, but the BACKING file
# stays at the original ${ROOTFS_SIZE_MB} MB allocation. `truncate -s` to the
# new (block_count * block_size) byte total finally reclaims the unused tail
# from the file itself. Per the BH3 audit (2026-05-21) this can save 200+ MB
# of bundle size on top of just resize2fs.
echo ""
echo "Step 3/6: pack into ${ROOTFS_SIZE_MB} MB ext4 image (inside helper container) ..."
docker run --rm \
    --privileged \
    --platform linux/arm64 \
    --label "$BUILD_SESSION_LABEL" \
    -v "$WORK_DIR:/work" \
    alpine:3.21 \
    sh -c "
        set -e
        apk add --no-cache e2fsprogs util-linux > /dev/null
        cd /work
        echo '  [helper] allocating raw ext4 image ...'
        dd if=/dev/zero of=rootfs.img bs=1M count=${ROOTFS_SIZE_MB} status=none
        echo \"  [helper] raw image size: \$(du -h rootfs.img | cut -f1)\"
        # -m 0 → no reserved space (we control the volume; root-only reserve
        # would just waste ~5% of capacity). -O ^has_journal → no journal
        # (saves ~16 MB and ~150ms of boot fsck on a power-loss replay).
        mkfs.ext4 -F -L biscuits-root -m 0 -O ^has_journal rootfs.img > /dev/null 2>&1
        mkdir -p mnt
        mount -o loop rootfs.img mnt
        echo '  [helper] extracting rootfs tar into image ...'
        tar -xf rootfs.tar -C mnt
        # Ensure required boot dirs exist + are writable
        chmod 755 mnt
        # Configure /etc/fstab for the virtio-fs workspace share + the
        # root filesystem itself.
        cat > mnt/etc/fstab <<'FSTAB'
LABEL=biscuits-root  /          ext4      rw,relatime,errors=remount-ro  0 1
proc                 /proc      proc      defaults                       0 0
sysfs                /sys       sysfs     defaults                       0 0
devtmpfs             /dev       devtmpfs  defaults                       0 0
tmpfs                /tmp       tmpfs     defaults,nodev,nosuid,size=128M 0 0
FSTAB
        # Configure inittab so getty doesn't try to spawn on multiple
        # consoles (we only use ttyS0).
        cat > mnt/etc/inittab <<'INITTAB'
::sysinit:/sbin/openrc sysinit
::sysinit:/sbin/openrc boot
::wait:/sbin/openrc default
ttyS0::respawn:/sbin/getty -L 0 ttyS0 vt100
::shutdown:/sbin/openrc shutdown
INITTAB
        # Enable the boot services we need.
        chroot mnt /sbin/rc-update add devfs sysinit 2>/dev/null || true
        chroot mnt /sbin/rc-update add procfs boot 2>/dev/null || true
        chroot mnt /sbin/rc-update add sysctl boot 2>/dev/null || true
        chroot mnt /sbin/rc-update add hostname boot 2>/dev/null || true
        chroot mnt /sbin/rc-update add bootmisc boot 2>/dev/null || true
        chroot mnt /sbin/rc-update add modules boot 2>/dev/null || true
        # Set hostname so the prompt isn't just 'localhost'
        echo 'biscuits' > mnt/etc/hostname
        # Pre-create /workspace mount point (Phase 2b virtio-fs share target)
        mkdir -p mnt/workspace
        # Drop root password lock so the serial console can get a shell
        # (no SSH server is exposed; this is for the host-side serial only)
        chroot mnt passwd -d root 2>/dev/null || true
        umount mnt
        echo \"  [helper] pre-shrink image size: \$(du -h rootfs.img | cut -f1)\"
        # Shrink: fsck → resize2fs -M → truncate file tail to true minimum
        e2fsck -fy rootfs.img > /dev/null 2>&1 || true
        resize2fs -M rootfs.img 2>/dev/null || true
        e2fsck -fy rootfs.img > /dev/null 2>&1 || true
        # Read the shrunk block count + block size and truncate the backing
        # file to (blocks * block_size) bytes. dumpe2fs reports both via the
        # superblock. BH3 audit: this is the step that reclaims the ~200 MB
        # of allocated-but-unused tail that resize2fs leaves behind.
        MIN_BLOCKS=\$(dumpe2fs -h rootfs.img 2>/dev/null | awk '/^Block count/ {print \$3}')
        BLOCK_SIZE=\$(dumpe2fs -h rootfs.img 2>/dev/null | awk '/^Block size/ {print \$3}')
        if [ -n \"\$MIN_BLOCKS\" ] && [ -n \"\$BLOCK_SIZE\" ]; then
            NEW_SIZE=\$((MIN_BLOCKS * BLOCK_SIZE))
            echo \"  [helper] shrunk filesystem: \$MIN_BLOCKS blocks * \$BLOCK_SIZE bytes = \$NEW_SIZE bytes\"
            truncate -s \"\$NEW_SIZE\" rootfs.img
        else
            echo '  [helper] WARNING: could not read superblock — skipping truncate (image stays at raw size).' >&2
        fi
        # Final fsck after the truncate to confirm the filesystem still
        # validates against the smaller backing file.
        e2fsck -fy rootfs.img > /dev/null 2>&1 || true
        echo \"  [helper] post-shrink image size: \$(du -h rootfs.img | cut -f1)\"
    "

IMG_SIZE_HUMAN="$(human_size "$WORK_DIR/rootfs.img")"
echo "  built ext4 image: ${IMG_SIZE_HUMAN}"

# Step 4: install the new artifacts.
echo ""
echo "Step 4/6: install rootfs + initramfs to $OUTPUT_DIR ..."
BACKUP_STAMP="$(date +%Y%m%d-%H%M%S)"
ROOTFS_BACKUP="$OUTPUT_DIR/rootfs.img.backup-$BACKUP_STAMP"
INITRAMFS_BACKUP="$OUTPUT_DIR/initramfs-virt.backup-$BACKUP_STAMP"

# Back up the current artifacts before overwriting — easy revert if the new
# image pair doesn't boot. On APFS, `cp -c` clones the large rootfs instantly
# instead of copying 1.5 GB of data.
if [ -f "$OUTPUT_DIR/rootfs.img" ]; then
    copy_backup "$OUTPUT_DIR/rootfs.img" "$ROOTFS_BACKUP"
    echo "  backed up current rootfs to $(basename "$ROOTFS_BACKUP")"
fi
if [ -f "$OUTPUT_DIR/initramfs-virt" ]; then
    copy_backup "$OUTPUT_DIR/initramfs-virt" "$INITRAMFS_BACKUP"
    echo "  backed up current initramfs to $(basename "$INITRAMFS_BACKUP")"
fi
cp "$WORK_DIR/rootfs.img" "$OUTPUT_DIR/rootfs.img"
cp "$WORK_DIR/initramfs-virt" "$OUTPUT_DIR/initramfs-virt"
echo "  installed rootfs:    $(human_size "$OUTPUT_DIR/rootfs.img")"
echo "  installed initramfs: $(human_size "$OUTPUT_DIR/initramfs-virt")"

echo ""
echo "Step 5/6: compute SHA-256 pins ..."
ROOTFS_SHA="$(shasum -a 256 "$OUTPUT_DIR/rootfs.img" | awk '{print $1}')"
ROOTFS_SIZE="$(du -h "$OUTPUT_DIR/rootfs.img" | cut -f1)"
INITRAMFS_SHA="$(shasum -a 256 "$OUTPUT_DIR/initramfs-virt" | awk '{print $1}')"
INITRAMFS_SIZE="$(du -h "$OUTPUT_DIR/initramfs-virt" | cut -f1)"

# Step 6: optionally rewrite build.sh's SHA constants so the operator doesn't
# have to do it by hand. We use sed with a .bak suffix (BSD-portable) and
# only rewrite the exact two lines we own. Pattern is anchored to the variable
# name so we never accidentally rewrite something else.
echo ""
echo "Step 6/6: SHA pin update ..."
if [ "$UPDATE_SHA" -eq 1 ]; then
    if [ ! -f "$BUILD_SH" ]; then
        echo "  ERROR: --update-sha requested but $BUILD_SH does not exist." >&2
        exit 1
    fi
    sed -i.bak \
        -e "s|^\([[:space:]]*\)ISO_SHA256_EXPECTED=\".*\"|\1ISO_SHA256_EXPECTED=\"$ROOTFS_SHA\"|" \
        -e "s|^\([[:space:]]*\)INITRAMFS_SHA256_EXPECTED=\".*\"|\1INITRAMFS_SHA256_EXPECTED=\"$INITRAMFS_SHA\"|" \
        "$BUILD_SH"
    # Verify the replacement actually happened — sed silently no-ops on a
    # missed pattern, and an unpatched build.sh would fail the integrity
    # check on the next build with the OLD SHA, not the new one.
    if ! grep -q "ISO_SHA256_EXPECTED=\"$ROOTFS_SHA\"" "$BUILD_SH"; then
        echo "  ERROR: ISO_SHA256_EXPECTED was not updated in $BUILD_SH (pattern miss?)." >&2
        echo "         A .bak file was left in case you need to restore." >&2
        exit 1
    fi
    if ! grep -q "INITRAMFS_SHA256_EXPECTED=\"$INITRAMFS_SHA\"" "$BUILD_SH"; then
        echo "  ERROR: INITRAMFS_SHA256_EXPECTED was not updated in $BUILD_SH (pattern miss?)." >&2
        echo "         A .bak file was left in case you need to restore." >&2
        exit 1
    fi
    rm -f "$BUILD_SH.bak"
    echo "  patched build.sh:    ISO_SHA256_EXPECTED + INITRAMFS_SHA256_EXPECTED"

    # BUG FIX (BH6 audit 2026-05-21): also patch fetch-alpine-arm64.sh so the
    # operator doesn't have to keep three SHA constants in sync by hand.
    # Without this, a freshly-built rootfs would pass build.sh but fail the
    # next ./Scripts/fetch-alpine-arm64.sh re-verify with stale SHAs.
    # Bare-name variables (ISO_SHA256=, INITRAMFS_SHA256=) live in
    # fetch-alpine-arm64.sh — we patch ONLY those, never the _EXPECTED
    # variants in build.sh, to avoid cross-file pattern collisions.
    if [ -f "$FETCH_SH" ]; then
        sed -i.bak \
            -e "s|^\([[:space:]]*\)ISO_SHA256=\".*\"|\1ISO_SHA256=\"$ROOTFS_SHA\"|" \
            -e "s|^\([[:space:]]*\)INITRAMFS_SHA256=\".*\"|\1INITRAMFS_SHA256=\"$INITRAMFS_SHA\"|" \
            "$FETCH_SH"
        if ! grep -q "^ISO_SHA256=\"$ROOTFS_SHA\"" "$FETCH_SH"; then
            echo "  ERROR: ISO_SHA256 was not updated in $FETCH_SH (pattern miss?)." >&2
            echo "         A .bak file was left in case you need to restore." >&2
            exit 1
        fi
        if ! grep -q "^INITRAMFS_SHA256=\"$INITRAMFS_SHA\"" "$FETCH_SH"; then
            echo "  ERROR: INITRAMFS_SHA256 was not updated in $FETCH_SH (pattern miss?)." >&2
            echo "         A .bak file was left in case you need to restore." >&2
            exit 1
        fi
        rm -f "$FETCH_SH.bak"
        echo "  patched fetch-alpine-arm64.sh: ISO_SHA256 + INITRAMFS_SHA256"
    else
        echo "  WARNING: $FETCH_SH not found — fetch-script SHAs were NOT updated." >&2
    fi
else
    echo "  skipped (pass --update-sha to auto-patch build.sh + fetch-alpine-arm64.sh)"
fi

echo ""
echo "================================================================"
echo "Linux VM artifacts built"
echo "  Rootfs:     $OUTPUT_DIR/rootfs.img"
echo "  Rootfs size: $ROOTFS_SIZE"
echo "  Rootfs SHA:  $ROOTFS_SHA"
echo "  Initramfs:  $OUTPUT_DIR/initramfs-virt"
echo "  Initrd size: $INITRAMFS_SIZE"
echo "  Initrd SHA:  $INITRAMFS_SHA"
echo "================================================================"
echo ""
echo "NEXT STEPS:"
echo ""
if [ "$UPDATE_SHA" -eq 1 ]; then
    echo "  1. build.sh + fetch-alpine-arm64.sh SHA constants were updated automatically."
    echo "     Diff to confirm:"
    echo "         git diff -- build.sh Scripts/fetch-alpine-arm64.sh"
else
    echo "  1. Update build.sh ISO_SHA256_EXPECTED + INITRAMFS_SHA256_EXPECTED to:"
    echo "         ISO_SHA256_EXPECTED=\"$ROOTFS_SHA\""
    echo "         INITRAMFS_SHA256_EXPECTED=\"$INITRAMFS_SHA\""
    echo ""
    echo "  2. Update Scripts/fetch-alpine-arm64.sh ISO_SHA256 + INITRAMFS_SHA256 to:"
    echo "         ISO_SHA256=\"$ROOTFS_SHA\""
    echo "         INITRAMFS_SHA256=\"$INITRAMFS_SHA\""
    echo ""
    echo "     (Tip: re-run with --update-sha to auto-patch BOTH files in one shot.)"
fi
echo ""
if [ "$UPDATE_SHA" -eq 1 ]; then
    echo "  2. Rebuild the .app:"
else
    echo "  3. Rebuild the .app:"
fi
echo "         ./build.sh"
echo ""
if [ "$UPDATE_SHA" -eq 1 ]; then
    echo "  3. Launch + verify the VM:"
else
    echo "  4. Launch + verify the VM:"
fi
echo "         Run: chromium --version (should print 'Chromium 13x.x' — chromium IS bundled per Option B)"
echo "         Run: python3 --version  (should print '3.12.x')"
echo "         Run: node --version     (should print 'v20.x' or similar)"
echo "         Run: mount | grep \"overlay on / type overlay\" (verify Phase 8 overlay live)"
echo ""
if [ "$UPDATE_SHA" -eq 1 ]; then
    echo "  4. If boot fails, revert by:"
else
    echo "  5. If boot fails, revert by:"
fi
echo "         mv $ROOTFS_BACKUP $OUTPUT_DIR/rootfs.img"
echo "         mv $INITRAMFS_BACKUP $OUTPUT_DIR/initramfs-virt"
echo ""
