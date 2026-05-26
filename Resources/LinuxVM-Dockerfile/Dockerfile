# Phase 4 — Alpine rootfs with the Recommended package set baked in.
#
# Built once via `Scripts/build-alpine-rootfs.sh`. Output goes to
# Resources/LinuxVM/rootfs.img and is SHA-256-pinned in build.sh.
#
# Decision E (locked 2026-05-13, LINUX_VM_GAPS.md): the Recommended set
# INCLUDES Chromium so the agent's `linux_browser_*` tools work out of the
# box on first launch — no apk-add step required. The in-app installer UI
# (Phase 4b) lets the user apk-add additional packages post-install via the
# live VM session.
#
# Bundle size strategy (Option B, locked 2026-05-21): keep Chromium bundled
# (~250 MB installed) but compress the rest aggressively so the whole .app
# fits under the 1.5 GB cap. We strip docs, man pages, locale data, and
# pip/npm caches (~80 MB), and after `resize2fs -M` the build script runs
# `truncate -s` to reclaim the unused tail of the ext4 backing file (the
# BH3 2026-05-21 optimization — saves another ~200 MB). Final on-disk
# rootfs lands around 750 MB, leaving the rest of the .app comfortably
# under cap.
#
# Base: Alpine 3.21.7 arm64 — matches the kernel + initramfs we already
# bundle, so the boot-time module-loading and apk indexes are aligned.
FROM --platform=linux/arm64 alpine:3.21 AS rootfs

# Sync apk indexes + upgrade base packages to the latest 3.21 patch level.
# `--no-cache` avoids leaving an /var/cache/apk/ that bloats the rootfs.
RUN apk update && apk upgrade --no-cache

# Recommended set per Decision E.
# Grouped by category for readability; the order has no semantic effect.
RUN apk add --no-cache \
    # Base Unix toolset
    bash \
    coreutils \
    findutils \
    grep \
    sed \
    gawk \
    util-linux \
    less \
    tree \
    file \
    procps \
    # Python ecosystem
    python3 \
    py3-pip \
    # Node ecosystem
    nodejs \
    npm \
    # Networking + remote access
    git \
    curl \
    wget \
    openssh-client \
    rsync \
    ca-certificates \
    # Editors
    vim \
    nano \
    # Browser (Decision E — bundled per Option B, 2026-05-21)
    chromium \
    # Data + structured tools
    sqlite \
    jq \
    # Media + image processing
    imagemagick \
    ffmpeg \
    e2fsprogs \
    # ripgrep for files_grep / files_glob tools (Option D)
    ripgrep \
    # Misc useful runtime
    tzdata \
    tini \
    su-exec

# Bundle size trim: strip docs, man pages, locale data, and caches that are
# not needed at runtime. Saves ~80 MB on the final ext4 image.
#
# BUG FIX (BH3 audit 2026-05-21): the original strip list deleted:
#   - /usr/lib/python3*/unittest — the unittest FRAMEWORK module (not the
#     CPython test suite). Many libraries `import unittest` even outside
#     of test execution (pytest setup, doctests, library bootstraps).
#     Removing it would crash any such import. The CPython self-test suite
#     at /usr/lib/python3*/test is still safe to remove.
#   - /usr/lib/python3*/ensurepip — required by `python3 -m venv` to bootstrap
#     pip into a freshly-created virtual environment. An agent that creates
#     venvs (a common Python workflow) would hit ModuleNotFoundError.
#   - /var/cache/apk/* — this is required to be present (even if empty) so
#     that `apk update && apk add <pkg>` in the in-app installer (Phase 4b)
#     can repopulate the index. apk creates the dir if missing, but the
#     prior strip left no risk and saved no measurable space (~0.5 MB).
#     Kept removed (`apk` recreates files there as needed).
#
# Removed from the strip list above: unittest, ensurepip. Kept: idlelib,
# tkinter, turtle* (all GUI-only, headless agent never imports them).
# BUG FIX (BH6 audit 2026-05-21): the previous `2>/dev/null || true`
# masked EVERY stderr line, including legitimate failures (EROFS,
# permission denied, unrecoverable readdir errors). `rm -rf` already
# treats missing paths as success — the `-f` flag suppresses both the
# error AND the non-zero exit code — so we don't need the stderr
# redirect to silence the expected "doesn't exist" cases. Drop the
# redirect so real errors surface in the build log; keep `|| true` as
# belt-and-suspenders so an unforeseen non-fatal rm failure doesn't
# tank the whole image build.
RUN rm -rf \
    /usr/share/doc/* \
    /usr/share/man/* \
    /usr/share/info/* \
    /usr/share/gtk-doc/* \
    /usr/share/locale/* \
    /usr/share/i18n/* \
    /var/cache/apk/* \
    /tmp/* \
    /root/.cache \
    /root/.npm \
    /usr/lib/python3*/test \
    /usr/lib/python3*/__pycache__/test* \
    /usr/lib/python3*/idlelib \
    /usr/lib/python3*/tkinter \
    /usr/lib/python3*/turtle* \
    /usr/lib/node_modules/npm/docs \
    /usr/lib/node_modules/npm/man \
    || true

# Phase 2b virtio-fs mount point. The Mac side configures the share at
# tag `workspace`; Alpine boot script mounts it via the post-boot serial
# console sequence in `LinuxVM.mountWorkspaceShare()`. The mount point
# pre-exists in the rootfs so the first mount doesn't fail on missing dir.
RUN mkdir -p /workspace

# Agent home dir baseline. Phase 1 lean version deliberately did not add
# an agent user — vanilla Alpine boots as root. Keep it that way until a
# concrete tweak proves load-bearing per the Phase 1 doc rationale.
# /root already exists in vanilla Alpine.

# Make sure SSL is good for git / curl HTTPS.
RUN update-ca-certificates 2>/dev/null || true

# Show what got installed, for build-log spot-checks.
RUN apk list --installed | sort | head -200
RUN du -sh /usr /var /lib 2>/dev/null || true

# Default command — Phase 1 lean: vanilla sh. Real agent commands route
# in via the serial console (LinuxVM.runCommand).
CMD ["/bin/sh"]

FROM rootfs AS initramfs

RUN apk add --no-cache \
    linux-virt \
    mkinitfs

COPY initramfs-overlay-hook.sh /usr/share/biscuits/initramfs-overlay-hook.sh

RUN set -eu; \
    chmod 0755 /usr/share/biscuits/initramfs-overlay-hook.sh; \
    { \
        echo "/usr/share/biscuits/initramfs-overlay-hook.sh"; \
        echo "/sbin/blkid"; \
        echo "/sbin/mkfs.ext4"; \
        echo "/sbin/mke2fs"; \
        echo "/etc/mke2fs.conf"; \
    } > /etc/mkinitfs/features.d/biscuits-overlay.files; \
    echo "kernel/fs/overlayfs" > /etc/mkinitfs/features.d/biscuits-overlay.modules; \
    sed -i 's/^features=.*/features="ata base ide scsi usb virtio ext4 biscuits-overlay"/' /etc/mkinitfs/mkinitfs.conf; \
    grep -q '^features=.*biscuits-overlay' /etc/mkinitfs/mkinitfs.conf; \
    awk ' \
        /ebegin "Mounting root"/ { in_mount_root = 1 } \
        in_mount_root && /eend \$\?/ && !inserted { \
            print; \
            print ""; \
            print "\t# Biscuits: if requested by the host cmdline, replace"; \
            print "\t# /sysroot with a persistent overlayfs root before"; \
            print "\t# the stock switch_root path continues."; \
            print "\tif [ -x /usr/share/biscuits/initramfs-overlay-hook.sh ]; then"; \
            print "\t\t/usr/share/biscuits/initramfs-overlay-hook.sh"; \
            print "\tfi"; \
            inserted = 1; \
            in_mount_root = 0; \
            next; \
        } \
        { print } \
    ' /usr/share/mkinitfs/initramfs-init > /tmp/initramfs-init; \
    grep -q '/usr/share/biscuits/initramfs-overlay-hook.sh' /tmp/initramfs-init; \
    install -m 0755 /tmp/initramfs-init /usr/share/mkinitfs/initramfs-init; \
    kernel="$(ls /lib/modules | sort -V | tail -1)"; \
    mkinitfs -o /boot/initramfs-virt "$kernel"; \
    test -s /boot/initramfs-virt

FROM scratch AS initramfs-artifact
COPY --from=initramfs /boot/initramfs-virt /initramfs-virt

FROM rootfs AS final
