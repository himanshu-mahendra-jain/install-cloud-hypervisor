#!/bin/bash
set -euo pipefail

# ============================================================
# Cloud Hypervisor Alpine Linux demo
#
# Boots a small Alpine Linux VM with Cloud Hypervisor: a
# persistent 100 MiB root disk, a kernel built from the Cloud
# Hypervisor Linux tree, direct kernel boot without firmware,
# and a TAP interface with NAT. README.md describes each part.
#
# Optional environment variable:
#   TARGET_USER=name  the user who owns the VM files, builds
#                     the kernel and runs the VM
#                     (default: the user who ran sudo)
# ============================================================

# ------------------------------------------------------------
# Error handling
# ------------------------------------------------------------

error() {
    {
        echo
        echo "ERROR: $*"
        echo
    } >&2
    exit 1
}

# ------------------------------------------------------------
# Arguments
# ------------------------------------------------------------

usage() {
    cat <<EOF
Build the Alpine Linux demo VM and boot it with Cloud Hypervisor

Usage: sudo $0

The VM runs in the foreground with its serial console on this terminal.
Run 'poweroff' inside the VM to stop it.

Environment:
  TARGET_USER=name   the user who owns the VM files, builds the kernel and runs the VM
                     (default: the user who ran sudo)
EOF
}

# The demo takes no arguments. It stops at any argument, because a mistyped
# option or a request for help must not start a kernel build and a VM.
if [[ "$#" -gt 0 ]]; then
    case "$1" in
        -h|--help|help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
fi

# ------------------------------------------------------------
# Ensure root privileges
# ------------------------------------------------------------

if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 \
        || error "This script needs root privileges, and sudo was not found. Run it as root."

    # BASH_SOURCE is empty when bash reads the script from a pipe. $0 is then
    # the name of the shell, and a file of that name in the current directory
    # would be run through sudo in place of the script.
    SCRIPT_PATH="$(realpath "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"
    [[ -f "$SCRIPT_PATH" ]] \
        || error "Cannot re-run through sudo when the script is piped. Save it to a file, then run: sudo bash cloud-hypervisor-demo-alpine.sh"

    echo "Root privileges required. Re-running with sudo..."
    exec sudo --preserve-env=TARGET_USER -- bash "$SCRIPT_PATH" "$@"
fi

# nft, sysctl, losetup and runuser are in the sbin directories, which root's
# PATH lacks after a plain `su` on Debian.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# The user who owns the VM files and runs Cloud Hypervisor. Defaults to the
# user who ran sudo; the TARGET_USER environment variable names another
# account.
TARGET_USER="${TARGET_USER:-${SUDO_USER:-$(id -un)}}"

# id also accepts a user ID, while runuser below needs the name.
TARGET_NAME="$(id -un -- "$TARGET_USER" 2>/dev/null)" \
    || error "User '$TARGET_USER' does not exist. Set TARGET_USER to an existing account."
TARGET_USER="$TARGET_NAME"

TARGET_GROUP="$(id -gn "$TARGET_USER")"

run_as_target() {
    if [[ "$TARGET_USER" == "root" ]]; then
        "$@"
    elif command -v runuser >/dev/null 2>&1; then
        runuser -u "$TARGET_USER" -- "$@"
    else
        sudo -u "$TARGET_USER" -- "$@"
    fi
}

CH="/usr/local/bin/cloud-hypervisor"

VM_ROOT="/var/lib/cloud-hypervisor-data"
VM_DIR="$VM_ROOT/test-alpine"

ARCH="x86_64"

ALPINE_CDN="https://dl-cdn.alpinelinux.org/alpine"

CH_KERNEL_REPO="https://github.com/cloud-hypervisor/linux.git"
KERNEL_SRC="$VM_DIR/linux-cloud-hypervisor"
KERNEL="$VM_DIR/vmlinux"
KERNEL_REF_FILE="$VM_DIR/vmlinux.ref"

DISK="$VM_DIR/alpine-100m.raw"
CH_SOCK="$VM_DIR/ch-alpine.sock"

# The demo deletes and recreates this interface on every run, so the name
# is one that nothing else on the host is likely to use.
TAP_IF="ch-alpine"
NFT_TABLE="ch_nat"

# The host's address on the TAP interface and the guest's address and
# gateway in its /etc/inittab are in this network.
VM_SUBNET="192.168.100.0/24"

# The host's own sysctl values are written to this file while the demo has
# them changed. /run is emptied at boot, which also resets the sysctls.
SYSCTL_STATE_FILE="/run/cloud-hypervisor-demo-alpine.sysctl"

# Every download is limited to HTTPS, redirects included. The Alpine
# checksum comes from the same server as the archive it verifies, so TLS
# is what protects both in transit. Without the connection timeout, a
# server that does not answer holds each attempt for about two minutes.
CURL=(curl -fL --proto '=https' --connect-timeout 20 --retry 5 --retry-delay 2 --retry-all-errors)

# Added to the large downloads, which have no overall time limit: curl
# gives up on a transfer that stays under 1 KiB/s for 30 seconds.
CURL_STALL=(--speed-limit 1024 --speed-time 30)

# On a terminal git asks for a user name when the server answers that the
# repository needs a login, as GitHub does for a repository that is gone,
# and it waits without limit on a connection that delivers nothing. With
# these settings both cases end in an error, which the script can handle.
GIT=(env GIT_TERMINAL_PROMPT=0 git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=60)

# Those settings do not cover a connection attempt that is never answered:
# git has no limit for one, and the kernel gives up only after about two
# minutes. The lookup of the newest tag takes a second or so on a working
# network, so each try of it gets a limit of 30 seconds as a whole.
#
# The inner timeout enforces the limit. It runs git in a process group of
# its own and signals the whole group, which also ends the helper process
# that git starts for HTTPS. A separate process group does not get the
# terminal's Ctrl-C or hangup, so the outer timeout, which stays in the
# script's process group and has no limit of its own, passes them on.
GIT_LOOKUP=(timeout --foreground 0 timeout 30 "${GIT[@]}")

# ------------------------------------------------------------
# Cleanup (temporary files, host networking)
# ------------------------------------------------------------

TMP_DIR=""
NET_CONFIGURED=0
declare -A SAVED_SYSCTL=()

cleanup() {
    local key restore_failed

    # Every step below must run even when an earlier one fails. After a
    # hangup even `echo` fails, because the terminal it writes to is gone,
    # and under `set -e` that failure would end the cleanup before the
    # host's network settings are restored.
    set +e
    trap '' HUP INT TERM

    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi

    if [[ "$NET_CONFIGURED" -eq 1 ]]; then
        echo
        echo "==> Restoring host networking"
        nft delete table ip "$NFT_TABLE" 2>/dev/null || true
        ip link delete "$TAP_IF" 2>/dev/null || true

        restore_failed=0
        for key in "${!SAVED_SYSCTL[@]}"; do
            # The setting of an interface that is gone went with it.
            [[ -e "/proc/sys/$key" ]] || continue

            if ! sysctl -q -w "$key=${SAVED_SYSCTL[$key]}" 2>/dev/null; then
                echo "    WARNING: Could not set $key back to ${SAVED_SYSCTL[$key]}. The next run of this demo tries again."
                restore_failed=1
            fi
        done

        # The state file is kept when a value could not be restored, so
        # that the next run still finds the host's own value in it.
        if [[ "$restore_failed" -eq 0 ]]; then
            rm -f "$SYSCTL_STATE_FILE"
        fi

        NET_CONFIGURED=0
    fi

    # Cloud Hypervisor puts the terminal in raw mode for the serial
    # console, and a VM that is killed leaves it that way.
    if [[ -t 0 ]]; then
        stty sane 2>/dev/null || true
    fi
}

trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------
# Basic checks
# ------------------------------------------------------------

[[ "$(uname -m)" == "$ARCH" ]] \
    || error "This demo supports $ARCH hosts only (detected: $(uname -m))."

[[ -x "$CH" ]] || error "Cloud Hypervisor not found: $CH. Run install-cloud-hypervisor.sh first."

# The VM cannot start without these two devices. Checking them here saves
# a kernel build that would only end in that failure.
[[ -c /dev/kvm ]] \
    || error "/dev/kvm is not available. Run install-cloud-hypervisor.sh first."

if [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null || true

    [[ -c /dev/net/tun ]] \
        || error "/dev/net/tun is missing, so the VM's TAP interface cannot be created."
fi

# Two instances would share the disk, the TAP interface and the API
# socket, so only one may run at a time. Cloud Hypervisor inherits the
# descriptor, so a VM that is still running after its script was killed
# keeps the lock until it stops.
exec 9>/run/cloud-hypervisor-demo-alpine.lock
flock -n 9 || error "Another instance of this demo is already running."

echo "==> Cloud Hypervisor"
run_as_target "$CH" --version

if [[ "$TARGET_USER" == "root" ]]; then
    echo "    Note: this run is for root, so the kernel build and the VM run as root. Set TARGET_USER=<name> to run them as another user."
fi

# ------------------------------------------------------------
# Demo dependencies
# ------------------------------------------------------------

echo
echo "==> Checking demo dependencies"

REQUIRED_PACKAGES=(
    ca-certificates
    curl
    tar
    coreutils
    e2fsprogs
    iproute2
    nftables
    procps
    acl
    git
    make
    gcc
    libc6-dev
    bc
    bison
    flex
    perl
    pkgconf
    libssl-dev
    libelf-dev
    dwarves
)

command -v apt-get >/dev/null 2>&1 \
    || error "apt-get was not found. This script needs a Debian-based host that uses apt."

# Succeeds when package $1 is installed. The exit status of `dpkg -s` does
# not tell, because it is also zero for a removed package whose
# configuration files are still on the host.
package_installed() {
    dpkg-query -W -f='${db:Status-Status}\n' "$1" 2>/dev/null | grep -qx installed
}

MISSING_PACKAGES=()

for pkg in "${REQUIRED_PACKAGES[@]}"; do
    if ! package_installed "$pkg"; then
        MISSING_PACKAGES+=("$pkg")
    fi
done

if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    echo "    Installing missing packages: ${MISSING_PACKAGES[*]}"
    export DEBIAN_FRONTEND=noninteractive

    # apt-get runs without the lock's descriptor, because a service that
    # a package starts would inherit it and keep the lock after this
    # script has exited.
    apt-get update 9>&-
    apt-get install -y "${MISSING_PACKAGES[@]}" 9>&-
else
    echo "    All required packages are already installed"
fi

MKFS_BIN="$(command -v mkfs.ext4 || echo "/sbin/mkfs.ext4")"
[[ -x "$MKFS_BIN" ]] || error "mkfs.ext4 not found."

# ------------------------------------------------------------
# VM directory
#
# The target user owns the VM directory and can put any file or
# symbolic link in it, so a command that root runs on a path in
# the directory could be led to another file on the host. Every
# command below that reads or writes the directory therefore
# runs as the target user.
# ------------------------------------------------------------

echo
echo "==> Preparing VM directory"

mkdir -p "$VM_ROOT"

if [[ -d "$VM_DIR" ]]; then
    # The files in a directory that another user owns could be links that
    # lead the target user's commands to files of that user's choosing.
    if [[ "$(stat -L -c %u "$VM_DIR")" != "$(id -u "$TARGET_USER")" ]]; then
        VM_DIR_OWNER="$(stat -L -c %U "$VM_DIR")"
        error "$VM_DIR belongs to $VM_DIR_OWNER, and this run is for $TARGET_USER. Run the demo with TARGET_USER=$VM_DIR_OWNER, or remove the directory so that the demo creates it again for $TARGET_USER."
    fi

    # The same holds for a directory that its group or everyone can write
    # to. A directory that others can only read is made private again.
    VM_DIR_MODE="$(stat -L -c %a "$VM_DIR")"

    if (( 8#$VM_DIR_MODE & 8#022 )); then
        error "$VM_DIR is writable by other users (mode $VM_DIR_MODE). Check what is in it, then run: chmod 700 $VM_DIR"
    fi

    run_as_target chmod 700 "$VM_DIR"
else
    mkdir "$VM_DIR"
    chown "$TARGET_USER:$TARGET_GROUP" "$VM_DIR"
    chmod 700 "$VM_DIR"
fi

# An empty rootfs directory is the mount point that a version of this
# demo which mounted the image on the host leaves behind.
run_as_target rmdir "$VM_DIR/rootfs" 2>/dev/null || true

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"

# ------------------------------------------------------------
# 100 MiB Alpine disk (built on the first run only)
# ------------------------------------------------------------

echo
echo "==> Preparing the 100 MiB Alpine disk"

if run_as_target test -e "$DISK"; then

    if ! run_as_target test -r "$DISK" || ! run_as_target test -w "$DISK"; then
        error "$TARGET_USER cannot read and write $DISK. Delete the file to get a fresh disk."
    fi

    # A loop device on the disk means that the image is mounted on the
    # host, and a VM that writes to a mounted image damages it. A check
    # that fails says nothing about the disk, so it stops the demo too.
    LOOP_LIST="$(run_as_target losetup -j "$DISK")" \
        || error "Could not check whether $DISK is attached to a loop device."
    LOOP_DEVICES="$(cut -d: -f1 <<<"$LOOP_LIST" | paste -sd' ')"

    [[ -z "$LOOP_DEVICES" ]] \
        || error "$DISK is attached to $LOOP_DEVICES. Unmount the image and detach the loop device before starting the VM."

    # The disk is the guest's from its first boot on, so the host does not
    # write to it again and what the guest changed stays as it is.
    echo "    Using the existing disk. Delete $DISK to get a fresh one."

else

    echo "    Finding the latest Alpine release"

    RELEASES_YAML="$TMP_DIR/latest-releases.yaml"

    "${CURL[@]}" -sS --max-time 60 \
        -o "$RELEASES_YAML" \
        "$ALPINE_CDN/latest-stable/releases/$ARCH/latest-releases.yaml"

    # The index has one YAML list entry per release flavor. The version
    # wanted is the one in the minirootfs entry.
    ALPINE_VERSION="$(
        awk '
            /^-/                           { version = "" }
            /^[[:space:]]+version:/        { version = $2 }
            /^[[:space:]]+flavor: alpine-minirootfs$/ { print version; exit }
        ' "$RELEASES_YAML"
    )"

    [[ "$ALPINE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || error "Could not determine the latest Alpine minirootfs version."

    echo "    Latest stable Alpine: $ALPINE_VERSION"

    ALPINE_BRANCH="v${ALPINE_VERSION%.*}"
    MINIROOTFS="alpine-minirootfs-${ALPINE_VERSION}-${ARCH}.tar.gz"
    MINIROOTFS_URL="$ALPINE_CDN/$ALPINE_BRANCH/releases/$ARCH/$MINIROOTFS"
    MINIROOTFS_FILE="$TMP_DIR/$MINIROOTFS"

    echo
    echo "==> Downloading Alpine minirootfs"

    "${CURL[@]}" "${CURL_STALL[@]}" --progress-bar -o "$MINIROOTFS_FILE" "$MINIROOTFS_URL"
    "${CURL[@]}" -sS --max-time 60 -o "$MINIROOTFS_FILE.sha256" "$MINIROOTFS_URL.sha256"

    echo
    echo "==> Verifying Alpine minirootfs"

    (
        cd "$TMP_DIR"
        sha256sum -c "$MINIROOTFS.sha256"
    ) || error "Alpine minirootfs checksum verification failed."

    echo
    echo "==> Building the Alpine root filesystem"

    # The root filesystem is put together in root's temporary directory,
    # because only root can create files with the owners that the archive
    # gives them. The owner IDs in the archive are the guest's, so tar
    # must not replace them with the IDs that the host has for the same
    # user and group names.
    ROOTFS_DIR="$TMP_DIR/rootfs"
    mkdir "$ROOTFS_DIR"

    tar \
        --numeric-owner \
        -xzf "$MINIROOTFS_FILE" \
        -C "$ROOTFS_DIR"

    echo "    Configuring BusyBox init, inittab, and network"

    mkdir -p \
        "$ROOTFS_DIR/proc" \
        "$ROOTFS_DIR/sys" \
        "$ROOTFS_DIR/dev" \
        "$ROOTFS_DIR/run"

    tee "$ROOTFS_DIR/etc/fstab" >/dev/null <<'EOF'
LABEL=alpine-root / ext4 defaults 0 1
EOF

    tee "$ROOTFS_DIR/etc/hostname" >/dev/null <<'EOF'
alpine-ch
EOF

    tee "$ROOTFS_DIR/etc/hosts" >/dev/null <<'EOF'
127.0.0.1 localhost
127.0.1.1 alpine-ch
::1       localhost
EOF

    tee "$ROOTFS_DIR/etc/apk/repositories" >/dev/null <<EOF
$ALPINE_CDN/$ALPINE_BRANCH/main
$ALPINE_CDN/$ALPINE_BRANCH/community
EOF

    sed -i \
        's/^root:[^:]*:/root::/' \
        "$ROOTFS_DIR/etc/shadow"

    # The symlink is relative so that it resolves inside the VM, where the
    # root filesystem is at a different path than on the host.
    ln -sf ../bin/busybox "$ROOTFS_DIR/sbin/init"
    chmod +x "$ROOTFS_DIR/bin/busybox"

    # BusyBox init runs the shutdown line before it stops the VM. Without
    # that line the root filesystem is never unmounted, and every boot
    # starts by replaying its journal.
    tee "$ROOTFS_DIR/etc/inittab" >/dev/null <<'EOF'
::sysinit:/bin/mount -t proc proc /proc 2>/dev/null || true
::sysinit:/bin/mount -t sysfs sysfs /sys 2>/dev/null || true
::sysinit:/bin/mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
::sysinit:/bin/mount -t tmpfs tmpfs /run 2>/dev/null || true
::sysinit:/bin/mount -o remount,rw /
::sysinit:/bin/hostname -F /etc/hostname 2>/dev/null || hostname alpine-ch
::sysinit:/sbin/ip link set lo up
::sysinit:/sbin/ip link set eth0 up
::sysinit:/sbin/ip addr add 192.168.100.2/24 dev eth0
::sysinit:/sbin/ip route add default via 192.168.100.1
ttyS0::respawn:-/bin/sh
tty1::respawn:-/bin/sh
::shutdown:/bin/umount -a -r
EOF

    tee "$ROOTFS_DIR/etc/resolv.conf" >/dev/null <<'EOF'
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

    echo "    Creating the ext4 image"

    # mkfs.ext4 copies the directory into the filesystem it creates, with
    # the owners and modes of the files, so the image is not mounted on
    # the host.
    DISK_IMAGE="$TMP_DIR/alpine-100m.raw"
    truncate -s 100M "$DISK_IMAGE"

    "$MKFS_BIN" \
        -q \
        -F \
        -O ^metadata_csum,^64bit \
        -L alpine-root \
        -d "$ROOTFS_DIR" \
        "$DISK_IMAGE"

    # The target user cannot read root's temporary directory, so root
    # opens the image and the target user writes the copy. The copy gets
    # the disk's name only when it is complete, so that a run that stops
    # halfway leaves no partial disk for the next run to boot.
    run_as_target dd of="$DISK.new" bs=1M conv=sparse status=none < "$DISK_IMAGE"
    run_as_target chmod 600 "$DISK.new"
    run_as_target mv -fT "$DISK.new" "$DISK"

    echo "    Alpine $ALPINE_VERSION installed on a new disk."

fi

# ------------------------------------------------------------
# Build Cloud Hypervisor Linux kernel
# ------------------------------------------------------------

echo
echo "==> Preparing Cloud Hypervisor Linux kernel"

# A release tag has a kernel version and a date, as in
# ch-release-v6.12.8-20250613. Other tags that start with ch-release-v are
# left out, because the name becomes a git argument and the newest name
# is the one that is built.
RELEASE_TAG_PATTERN='^ch-release-v[0-9]+(\.[0-9]+)*(-[0-9]+)?$'

# The tag that the kernel from an earlier run was built from. It stays
# empty when there is no kernel that the target user can read.
BUILT_REF=""

if run_as_target test -r "$KERNEL" && run_as_target test -s "$KERNEL"; then
    BUILT_REF="$(run_as_target cat "$KERNEL_REF_FILE" 2>/dev/null || true)"
    [[ "$BUILT_REF" =~ $RELEASE_TAG_PATTERN ]] || BUILT_REF=""
fi

# The kernel is fetched and built as the target user. Neither step needs
# root, and the build runs code from the downloaded tree.
latest_release_tag() {
    run_as_target "${GIT_LOOKUP[@]}" ls-remote --tags --refs "$CH_KERNEL_REPO" 'ch-release-v*' \
        | awk '{sub("refs/tags/", "", $2); print $2}' \
        | grep -E "$RELEASE_TAG_PATTERN" \
        | sort -V \
        | tail -n1
}

# The lookup gets a second try. A server that is slow to answer one
# request usually answers the next one at once, so a second try gets the
# tag more often than a longer wait for the first answer would.
LATEST_REF="$(latest_release_tag)" || LATEST_REF=""

if [[ -z "$LATEST_REF" ]]; then
    echo "    Could not get the latest release tag; trying once more."
    LATEST_REF="$(latest_release_tag)" || LATEST_REF=""
fi

if [[ -z "$LATEST_REF" ]]; then

    # A kernel from an earlier run still boots the VM, which lets the
    # demo run on a host that is offline.
    [[ -n "$BUILT_REF" ]] \
        || error "Could not get the latest release tag from $CH_KERNEL_REPO, and there is no kernel from an earlier run to use instead."

    echo "    WARNING: Could not get the latest release tag from $CH_KERNEL_REPO; using the kernel from an earlier run."

elif [[ "$BUILT_REF" == "$LATEST_REF" ]]; then

    echo "    Latest release: $LATEST_REF"
    echo "    Kernel already built from the latest release; skipping build."

else

    echo "    Latest release: $LATEST_REF"

    # A source tree that root cloned belongs to root, as on a host where
    # a version of this demo that built the kernel as root ran. git
    # refuses to work in a repository that another user owns, and the
    # target user can neither write to such a tree nor remove it, so root
    # hands it over. This is the one path in the VM directory that root
    # changes; -h keeps chown from following a symbolic link.
    if [[ -d "$KERNEL_SRC" && "$(stat -c %u "$KERNEL_SRC")" != "$(id -u "$TARGET_USER")" ]]; then
        chown -hR "$TARGET_USER:$TARGET_GROUP" "$KERNEL_SRC"
    fi

    if run_as_target test -d "$KERNEL_SRC/.git"; then
        echo "    Updating Cloud Hypervisor Linux source to $LATEST_REF"

        run_as_target "${GIT[@]}" -C "$KERNEL_SRC" fetch --depth 1 origin tag "$LATEST_REF"
        run_as_target "${GIT[@]}" -C "$KERNEL_SRC" checkout -q --force "$LATEST_REF"
    else
        echo "    Cloning Cloud Hypervisor Linux: $LATEST_REF"

        run_as_target "${GIT[@]}" clone \
            --depth 1 \
            --branch "$LATEST_REF" \
            "$CH_KERNEL_REPO" \
            "$KERNEL_SRC"
    fi

    echo "    Configuring kernel"
    run_as_target make -C "$KERNEL_SRC" ch_defconfig

    echo "    Checking required VM features"

    # Cloud Hypervisor starts the kernel at its PVH entry point. The other
    # options are built in so that the guest needs no initramfs.
    for opt in PVH VIRTIO_PCI VIRTIO_BLK VIRTIO_NET VIRTIO_MEM EXT4_FS; do
        run_as_target grep -q "^CONFIG_${opt}=y" "$KERNEL_SRC/.config" \
            || error "Cloud Hypervisor kernel lacks CONFIG_${opt}=y"
    done

    echo "    Building x86-64 kernel"
    run_as_target make -C "$KERNEL_SRC" -j"$(nproc)" bzImage

    KERNEL_BUILD="$KERNEL_SRC/arch/x86/boot/compressed/vmlinux.bin"

    run_as_target test -s "$KERNEL_BUILD" \
        || error "Cloud Hypervisor kernel build failed."

    # The kernel and its tag are written under other names and then
    # renamed. A rename never leaves a partly written kernel under the
    # final name, and it also replaces a file that belongs to another
    # user, which the target user could not write to.
    run_as_target cp "$KERNEL_BUILD" "$KERNEL.new"
    run_as_target chmod 600 "$KERNEL.new"
    run_as_target mv -fT "$KERNEL.new" "$KERNEL"

    run_as_target tee "$KERNEL_REF_FILE.new" >/dev/null <<<"$LATEST_REF"
    run_as_target mv -fT "$KERNEL_REF_FILE.new" "$KERNEL_REF_FILE"

    BUILT_REF="$LATEST_REF"

fi

echo "    Kernel: $BUILT_REF ($(run_as_target du -h "$KERNEL" | awk '{print $1}'))"

# ------------------------------------------------------------
# KVM
# ------------------------------------------------------------

echo
echo "==> Checking KVM"

# This check comes after the kernel build and just before the VM starts,
# because an ACL entry on /dev/kvm can be gone again within minutes: udev
# rewrites the device's ACL whenever a VM starts or stops on the host.
KVM_TEST_CMD="exec 3<>/dev/kvm"

if ! run_as_target bash -c "$KVM_TEST_CMD" 2>/dev/null; then
    # The target user cannot open /dev/kvm when the installer ran for
    # another user. An ACL entry lets this user open it too.
    setfacl -m "u:$TARGET_USER:rw" /dev/kvm 2>/dev/null || true

    run_as_target bash -c "$KVM_TEST_CMD" 2>/dev/null \
        || error "$TARGET_USER cannot access /dev/kvm. Run install-cloud-hypervisor.sh first."
fi

echo "    /dev/kvm: accessible by $TARGET_USER"

# ------------------------------------------------------------
# Host Networking (TAP + NAT via nftables)
# ------------------------------------------------------------

echo
echo "==> Configuring host networking (nftables)"

# `ip route get` fails on a host that has no route to the internet. That
# must not end the script, because the VM runs without outbound access
# too.
HOST_IF="$(
    ip route get 1.1.1.1 2>/dev/null \
        | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}' \
        || true
)"

# Prints the first route on its input that is neither the default route
# nor on the TAP interface. A route on the TAP interface is one that a
# killed run of this demo left behind.
first_other_route() {
    awk -v tap="$TAP_IF" '
        $1 == "default" { next }
        { for (i = 1; i < NF; i++) if ($i == "dev" && $(i + 1) == tap) next }
        { sub(/ +$/, ""); print; exit }
    '
}

# The routes are read before the host's network is changed. A query that
# fails stops the demo, because without its answer the demo cannot tell
# whether the network is free.
ROUTES_INSIDE="$(ip -4 route show root "$VM_SUBNET")" \
    || error "Could not read this host's routes to see whether $VM_SUBNET is in use."
ROUTES_AROUND="$(ip -4 route show match "$VM_SUBNET")" \
    || error "Could not read this host's routes to see whether $VM_SUBNET is in use."

# A route that the host already has for this network or a part of it
# means that the addresses are in use, by the LAN or a VPN for example.
# The same network on the TAP interface would cut the host off from them.
SUBNET_ROUTE="$(first_other_route <<<"$ROUTES_INSIDE")"

[[ -z "$SUBNET_ROUTE" ]] \
    || error "This host already has a route in the demo's network $VM_SUBNET ($SUBNET_ROUTE). The guest's address is fixed, so the demo cannot run while that route exists."

# A wider route that contains the network, such as a VPN's route for half
# of all addresses, does not stop the demo: the TAP interface's route is
# the more specific one and wins for these addresses only.
WIDER_ROUTE="$(first_other_route <<<"$ROUTES_AROUND")"

if [[ -n "$WIDER_ROUTE" ]]; then
    echo "    Note: this host has the route '$WIDER_ROUTE'. While the VM runs, the addresses in $VM_SUBNET lead to the VM instead."
fi

# IPv4 forwarding is a setting of the interface that a packet arrives on,
# so the demo turns it on for the TAP interface and the outbound interface
# and nowhere else. It does not write the host-wide net.ipv4.ip_forward:
# that switch also rewrites the forwarding setting of every interface and
# net.ipv4.conf.all.accept_redirects, and turning it off again does not
# bring their earlier values back.
#
# The outbound interface's setting is saved so that the cleanup can
# restore it when the VM exits. A state file that is already present comes
# from a run that could not restore the host. The setting in effect is
# then that run's change and the file has the host's own value, so the
# value in the file is the one to restore.
#
# The key is written with slashes because an interface name can contain a
# dot, as in eth0.100, and sysctl reads a dot as a separator.
SYSCTL_KEYS=()

if [[ -n "$HOST_IF" ]]; then
    SYSCTL_KEYS+=("net/ipv4/conf/$HOST_IF/forwarding")
fi

if [[ -f "$SYSCTL_STATE_FILE" ]]; then
    while IFS='=' read -r key value; do
        if [[ -n "$key" ]]; then
            SAVED_SYSCTL[$key]="$value"
        fi
    done < "$SYSCTL_STATE_FILE"
fi

for key in "${SYSCTL_KEYS[@]}"; do
    [[ -n "${SAVED_SYSCTL[$key]+saved}" ]] && continue

    # A setting that cannot be read cannot be put back, so the demo stops
    # here, before it has changed the host's network.
    value="$(sysctl -n "$key" 2>/dev/null)" \
        || error "Could not read the host setting $key, which the demo has to change and restore."

    SAVED_SYSCTL[$key]="$value"
    echo "$key=$value" >> "$SYSCTL_STATE_FILE"
done

NET_CONFIGURED=1

# The TAP interface is deleted first so that one left by a killed run
# does not keep that run's owner and settings.
ip link delete "$TAP_IF" 2>/dev/null || true

ip tuntap add dev "$TAP_IF" mode tap user "$TARGET_USER"
ip addr replace 192.168.100.1/24 dev "$TAP_IF"
ip link set "$TAP_IF" up

# TX checksum offload on the TAP interface can make the guest drop
# packets, so it is turned off when ethtool is installed.
if command -v ethtool >/dev/null 2>&1; then
    ethtool -K "$TAP_IF" tx off 2>/dev/null || true
fi

if [[ -n "$HOST_IF" ]]; then
    sysctl -q -w "net/ipv4/conf/$TAP_IF/forwarding=1"
    sysctl -q -w "net/ipv4/conf/$HOST_IF/forwarding=1"
fi

# The table is deleted first so that rules left by a killed run are not
# kept.
nft delete table ip "$NFT_TABLE" 2>/dev/null || true

if [[ -n "$HOST_IF" ]]; then
    # Only packets from the VM's network are masqueraded. Anything else
    # that the host forwards through the same interface keeps its source
    # address.
    nft -f - <<EOF
table ip $NFT_TABLE {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $VM_SUBNET oifname "$HOST_IF" masquerade
    }
}
EOF
    echo "    NAT: $TAP_IF -> $HOST_IF"
else
    echo "    WARNING: This host has no route to the internet; the VM will have no outbound network access."
fi

# ------------------------------------------------------------
# Start VM
# ------------------------------------------------------------

echo
echo "============================================================"
echo " Starting the Alpine Linux VM"
echo " Run 'poweroff' inside the VM to stop it."
echo "============================================================"
echo

run_as_target rm -f "$CH_SOCK"

# Cloud Hypervisor runs as a child process and not through exec, so that
# this script's EXIT trap restores the host's networking after the VM
# stops.
run_as_target "$CH" \
    --kernel "$KERNEL" \
    --disk "path=$DISK,image_type=raw" \
    --net "tap=$TAP_IF" \
    --cpus "boot=1,max=4" \
    --api-socket "$CH_SOCK" \
    --memory "size=256M,hotplug_method=virtio-mem,hotplug_size=2G" \
    --serial tty \
    --console off \
    --cmdline "console=ttyS0,115200 root=/dev/vda rootfstype=ext4 rw init=/sbin/init"
