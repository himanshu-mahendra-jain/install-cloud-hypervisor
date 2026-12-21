#!/bin/bash
set -euo pipefail

# ============================================================
# Cloud Hypervisor Unattended Installer
#
# Installs the latest stable Cloud Hypervisor release that the
# host kernel supports, on the latest Debian or a Debian
# derivative such as Ubuntu, x86_64 or aarch64. README.md
# describes each step.
#
# Optional environment variables:
#   FORCE=1           reinstall even when the target version or
#                     a newer one is already installed
#   TARGET_USER=name  the non-root user who gets KVM access
#                     (default: the user who ran sudo)
# ============================================================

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
Install the latest stable Cloud Hypervisor release that the host kernel supports

Usage: sudo $0

Environment:
  FORCE=1            reinstall even when the target version or a newer one is already installed
  TARGET_USER=name   the non-root user who gets KVM access (default: the user who ran sudo)
EOF
}

# The installer takes no arguments. It stops at any argument, because a
# mistyped option or a request for help must not start an installation.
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
        || error "Cannot re-run through sudo when the script is piped. Save it to a file, then run: sudo bash install-cloud-hypervisor.sh"

    echo "Root privileges required. Re-running with sudo..."
    exec sudo --preserve-env=FORCE,TARGET_USER -- bash "$SCRIPT_PATH" "$@"
fi

# groupadd, usermod and modprobe are in the sbin directories, which root's
# PATH lacks after a plain `su` on Debian.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# The non-root user who gets KVM access. Defaults to the user who ran sudo;
# the TARGET_USER environment variable names another account.
TARGET_USER="${TARGET_USER:-${SUDO_USER:-$(id -un)}}"

# id also accepts a user ID, while runuser and usermod below need the name.
TARGET_NAME="$(id -un -- "$TARGET_USER" 2>/dev/null)" \
    || error "User '$TARGET_USER' does not exist. Set TARGET_USER to an existing account."
TARGET_USER="$TARGET_NAME"

run_as_target() {
    if [[ "$TARGET_USER" == "root" ]]; then
        "$@"
    elif command -v runuser >/dev/null 2>&1; then
        runuser -u "$TARGET_USER" -- "$@"
    else
        sudo -u "$TARGET_USER" -- "$@"
    fi
}

# Two runs at the same time would write the same staged binary, and each
# would remove the other's on exit. The lock is taken before the exit trap
# is set, so a run that is refused here removes nothing.
exec 9>/run/install-cloud-hypervisor.lock
flock -n 9 || error "Another run of this installer is in progress."

# ------------------------------------------------------------
# Paths
# ------------------------------------------------------------

BIN_DIR="/usr/local/bin"
DATA_ROOT="/var/lib/cloud-hypervisor-data"
BASE_IMAGES_DIR="$DATA_ROOT/base"
INSTANCES_DIR="$DATA_ROOT/instances"
SNAPSHOTS_DIR="$DATA_ROOT/snapshots"

REPO="cloud-hypervisor/cloud-hypervisor"
RELEASES_URL="https://github.com/$REPO/releases"

# Every request is limited to HTTPS, redirects included. The digest that
# the download is compared with comes from GitHub, as the download does,
# so TLS is what protects both in transit. Without the connection timeout,
# a server that does not answer holds each attempt for about two minutes.
CURL=(curl -fL --proto '=https' --connect-timeout 20 --retry-delay 2 --retry-all-errors)

TMP_DIR=""

# The downloaded binary is staged here, next to its final path, so that
# moving it into place is an atomic rename on the same filesystem.
STAGED_BINARY="$BIN_DIR/.cloud-hypervisor.new"

cleanup() {
    # Both removals must run even when the first one fails or another
    # signal arrives, as it does when sudo closes its terminal after
    # passing on a hangup.
    set +e
    trap '' HUP INT PIPE TERM

    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi

    # The staged binary exists at exit only when the install stopped
    # before the rename.
    rm -f -- "$STAGED_BINARY"
}

# A signal ends the script through exit, so that the cleanup runs and the
# exit status names the signal.
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# ------------------------------------------------------------
# Check distribution
# ------------------------------------------------------------

echo "==> Verifying distribution"

if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release

    # ID_LIKE is a list of names with spaces between them. With a space at
    # both ends of the list, " debian " matches a whole name only.
    if [[ "${ID:-}" != "debian" && " ${ID_LIKE:-} " != *" debian "* ]]; then
        error "Unsupported distribution: ${PRETTY_NAME:-Linux}. Debian or a Debian derivative is required."
    fi
else
    error "Cannot detect operating system (/etc/os-release missing)."
fi

command -v apt-get >/dev/null 2>&1 \
    || error "apt-get was not found. This script needs a Debian-based host that uses apt."

# ------------------------------------------------------------
# Detect architecture
# ------------------------------------------------------------

echo "==> Detecting architecture"

case "$(uname -m)" in
    x86_64)
        ARCH="x86_64"
        RELEASE_ASSET="cloud-hypervisor-static"
        ;;
    aarch64|arm64)
        ARCH="aarch64"
        RELEASE_ASSET="cloud-hypervisor-static-aarch64"
        ;;
    *)
        error "Unsupported architecture: $(uname -m). This installer supports x86_64 and aarch64."
        ;;
esac

echo "    Architecture: $ARCH"
echo "    Release asset: $RELEASE_ASSET"

# ------------------------------------------------------------
# KVM / virtualization
# ------------------------------------------------------------

echo "==> Checking KVM and CPU virtualization"

# The flags are matched as whole words. A CPU whose firmware has turned
# AMD-V off has no svm flag, but it can still have svm_lock.
if [[ "$ARCH" == "x86_64" ]] && ! grep -qE -m1 '\b(vmx|svm)\b' /proc/cpuinfo; then
    error "Hardware virtualization (VT-x/AMD-V) is disabled or not supported by the CPU."
fi

if [[ ! -e /dev/kvm ]]; then
    error "/dev/kvm does not exist. Ensure virtualization is enabled and the KVM kernel module is loaded."
fi

if [[ ! -c /dev/kvm ]]; then
    error "/dev/kvm exists but is not a character device."
fi

# ------------------------------------------------------------
# TUN/TAP
# ------------------------------------------------------------

echo "==> Checking TUN/TAP support"

if [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null || true

    if [[ ! -c /dev/net/tun ]]; then
        error "/dev/net/tun is missing. TAP networking will not work."
    fi
fi

# ------------------------------------------------------------
# Packages
#
# The packages are installed after the checks above, so that a
# host that cannot run Cloud Hypervisor is left as it was.
# ------------------------------------------------------------

echo "==> Checking packages"

# The installer needs only these packages. The Alpine demo installs its
# own build and networking packages.
REQUIRED_PACKAGES=(
    acl
    ca-certificates
    curl
    file
)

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

# ------------------------------------------------------------
# Temporary directory
# ------------------------------------------------------------

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"

# ------------------------------------------------------------
# Version helpers
# ------------------------------------------------------------

# Succeeds when version $1 sorts after version $2, e.g. 55.0 after 54.1.
version_newer() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

# Prints the version that the Cloud Hypervisor binary $1 reports, without
# the leading "v" (`--version` prints e.g. "cloud-hypervisor v55.0").
# Prints nothing when the binary can't run or exits with an error, because
# a binary that prints its version and then fails is not a working one.
# The binary runs as the target user: asking for a version needs no
# privileges, and the file can be one that was downloaded a moment ago.
reported_version() {
    local output

    output="$(run_as_target "$1" --version 2>/dev/null)" || return 0
    awk '/^cloud-hypervisor / {sub(/^v/, "", $NF); print $NF; exit}' <<<"$output"
}

# ------------------------------------------------------------
# Find latest stable release
# ------------------------------------------------------------

echo "==> Finding latest Cloud Hypervisor release"

# github.com/<repo>/releases/latest redirects to the newest release that
# is neither a draft nor a prerelease. Reading the redirect target needs
# no API call, so there is no rate limit and no token.
LATEST_URL="$(
    "${CURL[@]}" -sS --retry 5 --max-time 60 \
        -o /dev/null \
        -w '%{url_effective}' \
        "$RELEASES_URL/latest"
)" || error "Could not reach $RELEASES_URL/latest."

LATEST_TAG="${LATEST_URL##*/}"

[[ "$LATEST_TAG" =~ ^v[0-9]+(\.[0-9]+)*$ ]] \
    || error "Unexpected latest-release redirect target: $LATEST_URL"

LATEST_VERSION="${LATEST_TAG#v}"
echo "    Latest release: $LATEST_TAG"

# ------------------------------------------------------------
# Host kernel
#
# Upstream states the supported host kernel in its README ("the minimum
# supported host kernel version is X.Y"), and a release can refuse to
# start VMs on an older kernel (v55.0 needs KVM_CAP_USER_MEMORY2 from
# Linux 6.8). The installer reads the minimum from the README at each
# release tag, so the check follows upstream without a hardcoded value.
# Releases before v55.0 call the version in that sentence the recommended
# one. The installer holds them to it all the same, because the sentence
# gives it as the version for "required KVM functionality".
# When the host is too old for the latest release, the installer falls
# back to the newest release that supports it.
# ------------------------------------------------------------

echo "==> Checking host kernel"

HOST_KERNEL="$(uname -r)"
HOST_KERNEL_LINE="$(grep -oE '^[0-9]+\.[0-9]+' <<<"$HOST_KERNEL" || true)"

# Prints the minimum host kernel (e.g. 6.8) that release $1 documents,
# or nothing when its README doesn't state one. Fails when the README
# can't be fetched: guessing there could install a release that can't
# run on this host.
required_kernel() {
    local readme
    readme="$(
        "${CURL[@]}" -sS --retry 3 --max-time 30 \
            "https://raw.githubusercontent.com/$REPO/$1/README.md"
    )" || return 1
    tr -s '[:space:]' ' ' <<<"$readme" \
        | grep -oE 'host kernel version is [0-9]+\.[0-9]+' \
        | head -n1 \
        | grep -oE '[0-9]+\.[0-9]+$' \
        || true
}

RELEASE_TAG="$LATEST_TAG"
REQUIRED_KERNEL="$(required_kernel "$LATEST_TAG")" \
    || error "Could not fetch the README for $LATEST_TAG to check the supported host kernel. Retry later."

if [[ -z "$HOST_KERNEL_LINE" ]]; then
    echo "    Note: could not read a kernel version from '$HOST_KERNEL'; skipping this check."
elif [[ -z "$REQUIRED_KERNEL" ]]; then
    echo "    Note: the $LATEST_TAG README doesn't state a supported host kernel; skipping this check."
elif ! version_newer "$REQUIRED_KERNEL" "$HOST_KERNEL_LINE"; then
    echo "    Host kernel $HOST_KERNEL meets the minimum for $LATEST_TAG ($REQUIRED_KERNEL)"
else
    echo "    $LATEST_TAG needs host kernel $REQUIRED_KERNEL or newer; this host runs $HOST_KERNEL."
    echo "    Looking for the newest release that supports this kernel"

    # The releases feed lists the most recent releases. Like the
    # redirect above, it needs no API call.
    CANDIDATE_TAGS="$(
        "${CURL[@]}" -sS --retry 5 --max-time 60 "$RELEASES_URL.atom" \
            | grep -oE '/releases/tag/v[0-9]+(\.[0-9]+)*"' \
            | sed 's#.*/##; s/"$//' \
            | sort -u -V -r
    )" || error "Could not read the release list from $RELEASES_URL.atom."

    FALLBACK_TAG=""
    FALLBACK_KERNEL=""
    for tag in $CANDIDATE_TAGS; do
        version_newer "$LATEST_VERSION" "${tag#v}" || continue
        candidate_kernel="$(required_kernel "$tag")" \
            || error "Could not fetch the README for $tag to check the supported host kernel. Retry later."
        [[ -n "$candidate_kernel" ]] || continue
        if ! version_newer "$candidate_kernel" "$HOST_KERNEL_LINE"; then
            FALLBACK_TAG="$tag"
            FALLBACK_KERNEL="$candidate_kernel"
            break
        fi
    done

    [[ -n "$FALLBACK_TAG" ]] \
        || error "No recent Cloud Hypervisor release supports host kernel $HOST_KERNEL. Upgrade the host kernel to $REQUIRED_KERNEL or newer."

    RELEASE_TAG="$FALLBACK_TAG"
    echo "    Using $RELEASE_TAG, which supports host kernel $FALLBACK_KERNEL or newer."
    echo "    Upgrade the host kernel to get $LATEST_TAG and later releases."
fi

VERSION="${RELEASE_TAG#v}"

# ------------------------------------------------------------
# Compare with the installed version
# ------------------------------------------------------------

echo "==> Checking installed version"

INSTALLED_VERSION=""
if [[ -x "$BIN_DIR/cloud-hypervisor" ]]; then
    INSTALLED_VERSION="$(reported_version "$BIN_DIR/cloud-hypervisor")"
fi
echo "    Installed version: ${INSTALLED_VERSION:-none}"
echo "    Target version:    $VERSION"

# The version that ends up installed. It differs from the target when a
# newer installed build is kept or the downloaded binary reports another
# version than its release tag.
FINAL_VERSION="$VERSION"

SKIP_DOWNLOAD=0
if [[ -n "$INSTALLED_VERSION" && "${FORCE:-0}" != "1" ]]; then
    if [[ "$INSTALLED_VERSION" == "$VERSION" ]]; then
        SKIP_DOWNLOAD=1
        echo "    Target version already installed; skipping download (set FORCE=1 to reinstall)."
    elif version_newer "$INSTALLED_VERSION" "$LATEST_VERSION"; then
        # The installed version is newer than the latest release, as with
        # a source build, or when GitHub marks a backport to an older
        # series as the latest release. The comparison is with the latest
        # release and not with the target, so that after a kernel fallback
        # an installed release that this host can't run is still replaced.
        SKIP_DOWNLOAD=1
        FINAL_VERSION="$INSTALLED_VERSION"
        echo "    Installed version is newer than the latest release; keeping it (set FORCE=1 to replace it)."
    fi
fi

# ------------------------------------------------------------
# KVM permissions
# ------------------------------------------------------------

echo "==> Configuring KVM permissions for $TARGET_USER"

if ! getent group kvm >/dev/null 2>&1; then
    groupadd -r kvm
fi

KVM_TEST_CMD="exec 3<>/dev/kvm"

bash -c "$KVM_TEST_CMD" 2>/dev/null \
    || error "/dev/kvm exists, but even root cannot open it, so KVM is not usable on this host."

# Root cannot change the device node on every host: a container, for
# example, can get /dev/kvm from its host read-only. The access test
# below then decides whether the node's own permissions are enough.
if ! { chgrp kvm /dev/kvm && chmod 660 /dev/kvm; } 2>/dev/null; then
    echo "    Note: could not set the group and mode of /dev/kvm; its own permissions stay in effect."
fi

# The rule gives the device the same group and mode whenever udev sets it
# up, as at boot. A host without udev, such as a container, has no rules
# directory and no use for the rule. A file of this name that lacks the
# rule is the administrator's own, with whatever else it sets for the
# device, so it is not overwritten.
KVM_RULE_FILE="/etc/udev/rules.d/99-kvm.rules"
KVM_RULE='KERNEL=="kvm", GROUP="kvm", MODE="0660"'

if [[ -d /etc/udev/rules.d ]]; then
    if [[ ! -e "$KVM_RULE_FILE" ]]; then
        echo "$KVM_RULE" > "$KVM_RULE_FILE"
    elif ! grep -qxF "$KVM_RULE" "$KVM_RULE_FILE"; then
        echo "    Note: $KVM_RULE_FILE exists without the installer's rule and was left as it is."
    fi
fi

if command -v udevadm >/dev/null 2>&1; then
    udevadm control --reload-rules 2>/dev/null || true
    udevadm trigger --name-match=kvm 2>/dev/null || true

    # The trigger only queues an event. Waiting for udev to handle it
    # keeps udev from rewriting the device's ACL after the entry below
    # has been set.
    udevadm settle --timeout=10 2>/dev/null || true
fi

# The membership is checked before usermod runs so that the closing note
# about a new login appears only on the run that adds the user.
ADDED_TO_KVM_GROUP=0

if [[ "$TARGET_USER" != "root" ]]; then
    if [[ " $(id -nG "$TARGET_USER") " == *" kvm "* ]]; then
        echo "    $TARGET_USER is already in the kvm group"
    else
        echo "    Adding $TARGET_USER to the kvm group"
        usermod -aG kvm "$TARGET_USER"
        ADDED_TO_KVM_GROUP=1
    fi

    # The test command starts with the groups that the user has in the
    # group database, so the membership added above already counts and a
    # failure here is not one that a new login would cure. The test runs
    # before the ACL entry below is set, because access that only the entry
    # gives does not last.
    run_as_target bash -c "$KVM_TEST_CMD" 2>/dev/null \
        || error "$TARGET_USER cannot open /dev/kvm for reading and writing (the device belongs to $(stat -c '%U:%G' /dev/kvm) and has mode $(stat -c '%a' /dev/kvm))."

    # The ACL entry lets a shell that the user already has open use
    # /dev/kvm, because group membership takes effect only at the next
    # login. On a host with systemd's uaccess rule the entry does not last:
    # the kernel sends an event for /dev/kvm when a VM starts or stops, and
    # udev then rewrites the device's ACL without the entry.
    if command -v setfacl >/dev/null 2>&1; then
        setfacl -m "u:$TARGET_USER:rw" /dev/kvm 2>/dev/null || true
    fi
fi

echo "    /dev/kvm: $TARGET_USER can open it for reading and writing"
echo "    /dev/net/tun: available"

# ------------------------------------------------------------
# Data directories
# ------------------------------------------------------------

echo "==> Preparing data directories"

mkdir -p "$BASE_IMAGES_DIR" "$INSTANCES_DIR" "$SNAPSHOTS_DIR"
chown root:root "$DATA_ROOT" "$BASE_IMAGES_DIR" "$INSTANCES_DIR" "$SNAPSHOTS_DIR"

chmod 755 "$DATA_ROOT"
chmod 755 "$BASE_IMAGES_DIR"
chmod 700 "$INSTANCES_DIR"
chmod 700 "$SNAPSHOTS_DIR"

# Prints the SHA-256 digest that GitHub has recorded for asset $2 of
# release $1, or nothing when GitHub's answer has no digest for that asset.
# Fails when the request fails. The request is not retried, because the
# usual failure is GitHub's limit on anonymous API requests from one IP
# address, and a retry does not get past that limit.
release_asset_sha256() {
    local json
    json="$(
        "${CURL[@]}" -sS --max-time 30 \
            -H 'Accept: application/vnd.github+json' \
            "https://api.github.com/repos/$REPO/releases/tags/$1"
    )" || return 1

    # The JSON is read as a sequence of strings and braces, so that the
    # braces and commas inside a string, as in the release notes, are not
    # taken for structure. An asset is an object one level below the
    # release, under its "assets" key. The "name" and "digest" of every
    # object are kept by nesting depth, and the digest is printed when an
    # asset closes that has the wanted name. The order of an asset's keys
    # and the objects nested in it therefore make no difference.
    awk -v wanted="\"$2\"" '
        { json = json $0 "\n" }
        END {
            depth = 0
            while (match(json, /"([^"\\]|\\.)*"|[{}]/)) {
                token = substr(json, RSTART, RLENGTH)
                json = substr(json, RSTART + RLENGTH)

                if (token == "{") {
                    depth++
                    name[depth] = digest[depth] = key[depth] = ""
                    is_value = 0
                } else if (token == "}") {
                    if (depth == 2 && key[1] == "\"assets\"" && name[2] == wanted \
                        && digest[2] ~ /^"sha256:[0-9a-f]+"$/) {
                        print substr(digest[2], 9, length(digest[2]) - 9)
                        exit
                    }
                    depth--
                    is_value = 0
                } else if (json ~ /^[[:space:]]*:/) {
                    key[depth] = token
                    is_value = 1
                } else {
                    if (is_value && key[depth] == "\"name\"") name[depth] = token
                    if (is_value && key[depth] == "\"digest\"") digest[depth] = token
                    is_value = 0
                }
            }
        }
    ' <<<"$json"
}

if [[ "$SKIP_DOWNLOAD" -eq 0 ]]; then

    # ------------------------------------------------------------
    # Download
    # ------------------------------------------------------------

    ARCHIVE="$TMP_DIR/$RELEASE_ASSET"

    BINARY_URL="$RELEASES_URL/download/$RELEASE_TAG/$RELEASE_ASSET"

    echo "==> Downloading Cloud Hypervisor"
    echo "    URL: $BINARY_URL"

    # The download has no overall time limit, because its size and the
    # speed of the connection are unknown. curl gives up on a transfer
    # that stays under 1 KiB/s for 30 seconds instead.
    "${CURL[@]}" --retry 5 --speed-limit 1024 --speed-time 30 \
        --progress-bar \
        -o "$ARCHIVE" \
        "$BINARY_URL" \
        || error "Could not download release asset '$RELEASE_ASSET' for $RELEASE_TAG."

    [[ -s "$ARCHIVE" ]] \
        || error "Downloaded Cloud Hypervisor binary is empty."

    # ------------------------------------------------------------
    # Validate the download
    #
    # Cloud Hypervisor publishes no checksum file or signature with
    # its releases. Integrity rests on the HTTPS download of the
    # official asset for this architecture, on the SHA-256 digest
    # that GitHub records for the asset, on the ELF, architecture
    # and static-linking checks below, and on running the binary
    # before it is installed.
    # ------------------------------------------------------------

    echo "==> Validating release binary"

    # The digest comes from GitHub, as the binary does, so the comparison
    # catches a download that was damaged on the way and nothing more. It
    # runs before anything executes the file. GitHub's API limits anonymous
    # requests and has no digest for releases older than the feature, so a
    # digest that can't be had does not stop the install.
    if EXPECTED_SHA256="$(release_asset_sha256 "$RELEASE_TAG" "$RELEASE_ASSET")" \
        && [[ "$EXPECTED_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
        ACTUAL_SHA256="$(sha256sum "$ARCHIVE" | awk '{print $1}')"

        [[ "$ACTUAL_SHA256" == "$EXPECTED_SHA256" ]] \
            || error "The downloaded $RELEASE_ASSET does not match the SHA-256 digest GitHub has for it in $RELEASE_TAG (expected $EXPECTED_SHA256, got $ACTUAL_SHA256), so $BIN_DIR/cloud-hypervisor was not changed."

        echo "    SHA-256: matches the digest GitHub has for this release asset"
    else
        echo "    Note: could not get a SHA-256 digest for $RELEASE_ASSET in $RELEASE_TAG from GitHub's API; skipping the checksum check."
    fi

    chmod 700 "$ARCHIVE"

    # -b leaves the file's path out of the description. The path has
    # random characters from mktemp and the asset's name in it, and either
    # could match one of the patterns below.
    FILE_TYPE="$(file -b "$ARCHIVE" 2>/dev/null || true)"

    [[ "$FILE_TYPE" == ELF* ]] \
        || error "The downloaded Cloud Hypervisor binary is not an ELF executable."

    case "$ARCH" in
        x86_64)
            [[ "$FILE_TYPE" =~ x86-64 ]] \
                || error "Downloaded binary does not appear to be an x86-64 executable."
            ;;
        aarch64)
            [[ "$FILE_TYPE" =~ ARM\ aarch64|ARM64|AArch64 ]] \
                || error "Downloaded binary does not appear to be an AArch64 executable."
            ;;
    esac

    # The official release asset is a static binary, so a file that needs
    # a dynamic loader is not that asset.
    if command -v ldd >/dev/null 2>&1; then
        LDD_OUT="$(ldd "$ARCHIVE" 2>&1 || true)"

        if [[ "$LDD_OUT" == *"not a dynamic executable"* || "$LDD_OUT" == *"statically linked"* ]]; then
            echo "    Static linking: verified via ldd"
        elif [[ "$LDD_OUT" == *"ld-linux"* || "$LDD_OUT" == *"libc.so"* || "$LDD_OUT" == *"=>"* ]]; then
            error "Cloud Hypervisor release binary appears to be dynamically linked."
        else
            echo "    Static linking: ldd gave no clear answer. Continuing, because the file is the official static asset."
        fi
    fi

    # ------------------------------------------------------------
    # Install
    # ------------------------------------------------------------

    echo "==> Installing Cloud Hypervisor to $BIN_DIR"

    # The binary is copied to a staged file and then renamed, so that an
    # interrupted install never leaves a partly written binary at the
    # final path.
    install -m 755 -o root -g root "$ARCHIVE" "$STAGED_BINARY"

    # Run the staged copy before it replaces the installed binary, because
    # a download that can't execute on this host must not take the place
    # of a working installation. The staged copy is run instead of the
    # download because the temporary directory can be on a noexec mount,
    # and because the target user, who runs it, cannot read that directory.
    STAGED_VERSION="$(reported_version "$STAGED_BINARY")"

    [[ -n "$STAGED_VERSION" ]] \
        || error "The downloaded $RELEASE_TAG binary does not run on this host, so $BIN_DIR/cloud-hypervisor was not changed."

    if [[ "$STAGED_VERSION" != "$VERSION" ]]; then
        echo "    Note: the $RELEASE_TAG binary reports version $STAGED_VERSION."
        FINAL_VERSION="$STAGED_VERSION"
    fi

    mv -f "$STAGED_BINARY" "$BIN_DIR/cloud-hypervisor"

fi

# ------------------------------------------------------------
# Test executable
# ------------------------------------------------------------

echo "==> Testing installed binary as $TARGET_USER"

run_as_target "$BIN_DIR/cloud-hypervisor" --version

# ------------------------------------------------------------
# Result
# ------------------------------------------------------------

echo
echo "============================================================"
echo " Cloud Hypervisor installed successfully"
echo "============================================================"
echo
echo "Architecture     : $ARCH"
echo "Version          : $FINAL_VERSION"
echo "Kernel           : $(uname -r)"
echo "KVM Status       : read/write for $TARGET_USER"
echo "TUN/TAP          : verified"
echo "Binary           : $BIN_DIR/cloud-hypervisor"
echo "Data Directory   : $DATA_ROOT"
echo "Base Images      : $BASE_IMAGES_DIR"
echo "Instances        : $INSTANCES_DIR"
echo "Snapshots        : $SNAPSHOTS_DIR"
echo

if [[ "$RELEASE_TAG" != "$LATEST_TAG" ]]; then
    echo "Note: $LATEST_TAG needs host kernel $REQUIRED_KERNEL or newer (this host runs $HOST_KERNEL); upgrade the host kernel to get it."
    echo
fi

if [[ "$TARGET_USER" == "root" ]]; then
    echo "Note: this run was for root, so no other user was given access to /dev/kvm. Run the installer with TARGET_USER=<name> to give a user access."
    echo
fi

if [[ "$ADDED_TO_KVM_GROUP" -eq 1 ]]; then
    echo "Note: $TARGET_USER was added to the kvm group. A shell that is already open gets the group at the next login; until then, run 'newgrp kvm' in it before using Cloud Hypervisor."
    echo
fi
