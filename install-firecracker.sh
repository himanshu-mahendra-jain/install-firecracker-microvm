#!/bin/bash
set -euo pipefail

# ============================================================
# Firecracker & Jailer Unattended Installer
#
# Installs the latest stable Firecracker and Jailer release on Debian
# or a Debian derivative (e.g. Ubuntu), x86_64 or aarch64.
#
# Binaries:
#   /usr/local/bin/firecracker   root:root 0755
#   /usr/local/bin/jailer        root:root 0755
#
# Data directories:
#   /var/lib/firecracker-data             root:root 0755
#   /var/lib/firecracker-data/base        root:root 0755  shared kernels and base images
#   /var/lib/firecracker-data/instances   root:root 0700  per-VM disks, sockets and logs
#   /var/lib/firecracker-data/jailer      root:root 0700  chroot base for the jailer
#                                                         (pass --chroot-base-dir)
#
# Packages installed when missing:
#   acl, ca-certificates, coreutils, curl, file, grep, tar
#
# Environment:
#   FORCE=1            reinstall even if the latest version is already installed
#   TARGET_USER=name   non-root user to grant KVM access (default: the sudo caller)
#
# The installer:
#   - re-executes itself with sudo when needed
#   - resolves the latest stable release through the GitHub releases redirect
#     (no API calls, so no rate limits)
#   - checks the distribution, CPU virtualization, /dev/kvm, /dev/net/tun,
#     (on aarch64) the 4 KiB page size, and the host kernel against the kernel
#     support policy published with that release, before changing anything
#   - verifies the archive against the release's SHA-256 file, then checks that
#     both binaries are static ELF executables for the host architecture
#   - installs both binaries atomically, skipping the download when the
#     latest release is already installed
#   - grants the target user access to /dev/kvm and confirms both binaries run
# ============================================================

REPO="firecracker-microvm/firecracker"
RELEASES_URL="https://github.com/$REPO/releases"
POLICY_BASE_URL="https://raw.githubusercontent.com/$REPO"

BIN_DIR="/usr/local/bin"
DATA_ROOT="/var/lib/firecracker-data"
BASE_IMAGES_DIR="$DATA_ROOT/base"
INSTANCES_DIR="$DATA_ROOT/instances"
JAILER_DIR="$DATA_ROOT/jailer"

CURL=(curl -fsSL --proto '=https' --tlsv1.2 --retry 5 --retry-delay 2 --retry-all-errors)

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

error() {
    echo
    echo "ERROR: $*" >&2
    echo
    exit 1
}

# ------------------------------------------------------------
# Root privileges
# ------------------------------------------------------------

if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 \
        || error "This script requires root privileges. Run it as root or install sudo."

    SCRIPT_PATH="$(realpath "$0" 2>/dev/null || echo "$0")"
    [[ -f "$SCRIPT_PATH" ]] \
        || error "Cannot re-run through sudo when the script is piped. Save it to a file, then run: sudo bash install-firecracker.sh"

    echo "Root privileges required. Re-running with sudo..."
    exec sudo --preserve-env=FORCE,TARGET_USER -- bash "$SCRIPT_PATH" "$@"
fi

# Non-root user to configure KVM access for and to test execution as.
TARGET_USER="${TARGET_USER:-${SUDO_USER:-root}}"

id "$TARGET_USER" >/dev/null 2>&1 \
    || error "Target user '$TARGET_USER' does not exist."

run_as_target() {
    if [[ "$TARGET_USER" == "root" ]]; then
        "$@"
    else
        runuser -u "$TARGET_USER" -- "$@"
    fi
}

TMP_DIR=""

cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
    rm -f -- "$BIN_DIR/.firecracker.new" "$BIN_DIR/.jailer.new"
}

trap cleanup EXIT

# ------------------------------------------------------------
# Distribution and packages
# ------------------------------------------------------------

echo "==> Checking distribution"

[[ -f /etc/os-release ]] \
    || error "Cannot detect the operating system (/etc/os-release is missing)."

# shellcheck disable=SC1091
. /etc/os-release

if [[ "${ID:-}" != "debian" && " ${ID_LIKE:-} " != *" debian "* ]]; then
    error "Unsupported distribution: ${PRETTY_NAME:-unknown}. Debian or a Debian derivative is required."
fi

command -v apt-get >/dev/null 2>&1 \
    || error "apt-get not found. Debian or a Debian derivative is required."

echo "    Distribution: ${PRETTY_NAME:-$ID}"

REQUIRED_PACKAGES=(
    acl
    ca-certificates
    coreutils
    curl
    file
    grep
    tar
)

MISSING_PACKAGES=()
for pkg in "${REQUIRED_PACKAGES[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        MISSING_PACKAGES+=("$pkg")
    fi
done

if [[ "${#MISSING_PACKAGES[@]}" -gt 0 ]]; then
    echo "    Installing missing packages: ${MISSING_PACKAGES[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}"
else
    echo "    All required packages are installed"
fi

# ------------------------------------------------------------
# Architecture
# ------------------------------------------------------------

echo "==> Detecting architecture"

case "$(uname -m)" in
    x86_64)
        ARCH="x86_64"
        ELF_ARCH="x86-64"
        ;;
    aarch64|arm64)
        ARCH="aarch64"
        ELF_ARCH="ARM aarch64"
        ;;
    *)
        error "Unsupported architecture: $(uname -m). Firecracker supports x86_64 and aarch64."
        ;;
esac

echo "    Architecture: $ARCH"

# ------------------------------------------------------------
# Latest release
# ------------------------------------------------------------

echo "==> Finding latest Firecracker release"

# GitHub redirects /releases/latest to the newest non-prerelease tag.
LATEST_URL="$("${CURL[@]}" -o /dev/null -w '%{url_effective}' "$RELEASES_URL/latest")" \
    || error "Could not reach $RELEASES_URL/latest."

RELEASE_TAG="${LATEST_URL##*/}"

[[ "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || error "Unexpected release tag from GitHub: '$RELEASE_TAG'"

VERSION="${RELEASE_TAG#v}"

echo "    Latest release: $VERSION"

binary_version() {
    "$1" --version 2>/dev/null | grep -oE -m1 'v[0-9]+\.[0-9]+\.[0-9]+' | head -n1 | sed 's/^v//' || true
}

INSTALLED_FC=""
INSTALLED_JAILER=""
[[ -x "$BIN_DIR/firecracker" ]] && INSTALLED_FC="$(binary_version "$BIN_DIR/firecracker")"
[[ -x "$BIN_DIR/jailer" ]] && INSTALLED_JAILER="$(binary_version "$BIN_DIR/jailer")"

echo "    Installed:      firecracker ${INSTALLED_FC:-none}, jailer ${INSTALLED_JAILER:-none}"

UPDATE_REQUIRED=1

if [[ "${FORCE:-0}" == "1" ]]; then
    echo "    FORCE=1: reinstalling"
elif [[ -n "$INSTALLED_FC" && "$INSTALLED_FC" == "$INSTALLED_JAILER" ]]; then
    NEWEST="$(printf '%s\n' "$INSTALLED_FC" "$VERSION" | sort -V | tail -n1)"
    if [[ "$INSTALLED_FC" == "$VERSION" ]]; then
        UPDATE_REQUIRED=0
        echo "    Latest release already installed; skipping download (set FORCE=1 to reinstall)"
    elif [[ "$NEWEST" == "$INSTALLED_FC" ]]; then
        UPDATE_REQUIRED=0
        echo "    Installed release is newer than the latest stable release; keeping it"
    fi
fi

# ------------------------------------------------------------
# Host kernel and page size
# ------------------------------------------------------------

echo "==> Checking host kernel"

HOST_KERNEL="$(uname -r)"

if [[ "$HOST_KERNEL" =~ ^([0-9]+)\.([0-9]+) ]]; then
    HOST_MAJOR="${BASH_REMATCH[1]}"
    HOST_MINOR="${BASH_REMATCH[2]}"
else
    error "Could not parse host kernel version: $HOST_KERNEL"
fi

HOST_LINE="$HOST_MAJOR.$HOST_MINOR"

echo "    Host kernel: $HOST_KERNEL"

# Supported host kernel lines come from docs/kernel-policy.md of the release
# that will be installed, so nothing here needs updating when upstream changes
# its policy. The policy deprecates the oldest line once a third one is added,
# so with three or more lines listed the oldest is not accepted.
if [[ "$UPDATE_REQUIRED" -eq 0 ]]; then
    POLICY_TAG="v$INSTALLED_FC"
else
    POLICY_TAG="$RELEASE_TAG"
fi
POLICY_URL="$POLICY_BASE_URL/$POLICY_TAG/docs/kernel-policy.md"

POLICY_LINES=()
if POLICY="$("${CURL[@]}" "$POLICY_URL" 2>/dev/null)"; then
    mapfile -t POLICY_LINES < <(
        awk '
            /^### / { in_host = ($0 ~ /^### Host Kernel/); next }
            in_host && /^[|][[:space:]]*4K[[:space:]]*[|]/ {
                if (match($0, /v[0-9]+\.[0-9]+/)) print substr($0, RSTART + 1, RLENGTH - 1)
            }
        ' <<< "$POLICY" | sort -V -u
    )
fi

if [[ "${#POLICY_LINES[@]}" -eq 0 ]]; then
    echo "    Note: could not read Firecracker's kernel support policy from"
    echo "          $POLICY_URL"
    echo "          Skipping the host kernel check."
else
    SUPPORTED_LINES=("${POLICY_LINES[@]}")
    if [[ "${#SUPPORTED_LINES[@]}" -ge 3 ]]; then
        SUPPORTED_LINES=("${SUPPORTED_LINES[@]:1}")
    fi
    MIN_LINE="${SUPPORTED_LINES[0]}"

    if [[ "$(printf '%s\n' "$MIN_LINE" "$HOST_LINE" | sort -V | head -n1)" != "$MIN_LINE" ]]; then
        error "Host kernel $HOST_KERNEL is older than $MIN_LINE, the oldest non-deprecated host kernel line in Firecracker's kernel support policy ($POLICY_TAG)."
    fi

    echo "    Supported lines (policy $POLICY_TAG): ${SUPPORTED_LINES[*]}"

    if [[ " ${SUPPORTED_LINES[*]} " != *" $HOST_LINE "* ]]; then
        echo "    Note: $HOST_LINE is not one of the host kernel lines Firecracker tests;"
        echo "          it usually works but is not upstream-tested."
    fi
fi

if [[ "$ARCH" == "aarch64" ]]; then
    PAGE_SIZE="$(getconf PAGESIZE 2>/dev/null || echo 0)"
    [[ "$PAGE_SIZE" -eq 4096 ]] \
        || error "Firecracker on aarch64 requires a 4 KiB host page size. Detected: $PAGE_SIZE bytes."
    echo "    Host page size: 4096 bytes"
fi

# ------------------------------------------------------------
# KVM, TUN/TAP and cgroups
# ------------------------------------------------------------

echo "==> Checking KVM and devices"

if [[ "$ARCH" == "x86_64" ]] && ! grep -qE -m1 '\b(vmx|svm)\b' /proc/cpuinfo; then
    error "Hardware virtualization (VT-x/AMD-V) is disabled or not supported by the CPU."
fi

[[ -e /dev/kvm ]] \
    || error "/dev/kvm does not exist. Enable virtualization in firmware and load the kvm kernel module."

[[ -c /dev/kvm ]] \
    || error "/dev/kvm exists but is not a character device."

if [[ ! -c /dev/net/tun ]]; then
    modprobe tun 2>/dev/null || true
    [[ -c /dev/net/tun ]] \
        || error "/dev/net/tun is missing. TAP networking for microVMs will not work."
fi

[[ -d /sys/fs/cgroup ]] \
    || error "No cgroup filesystem at /sys/fs/cgroup. The jailer needs cgroups."

echo "    /dev/kvm and /dev/net/tun present"

# ------------------------------------------------------------
# Data directories
# ------------------------------------------------------------

echo "==> Preparing data directories"

install -d -m 755 -o root -g root "$DATA_ROOT" "$BASE_IMAGES_DIR"
install -d -m 700 -o root -g root "$INSTANCES_DIR" "$JAILER_DIR"

echo "    $DATA_ROOT"

# ------------------------------------------------------------
# KVM permissions
# ------------------------------------------------------------

echo "==> Configuring KVM access for $TARGET_USER"

getent group kvm >/dev/null 2>&1 || groupadd -r kvm

echo 'KERNEL=="kvm", GROUP="kvm", MODE="0660"' > /etc/udev/rules.d/99-kvm.rules
udevadm control --reload-rules 2>/dev/null || true
udevadm trigger --name-match=kvm 2>/dev/null || true

chgrp kvm /dev/kvm 2>/dev/null || true
chmod 660 /dev/kvm 2>/dev/null || true

KVM_STATUS="read/write (root)"

if [[ "$TARGET_USER" != "root" ]]; then
    usermod -aG kvm "$TARGET_USER"

    # The ACL gives access right away, before the user logs in again to pick up
    # the kvm group. It does not survive a reboot; the group membership does.
    setfacl -m "u:$TARGET_USER:rw" /dev/kvm 2>/dev/null || true

    if run_as_target bash -c 'exec 3<>/dev/kvm' 2>/dev/null; then
        KVM_STATUS="read/write for $TARGET_USER (verified)"
    elif id -nG "$TARGET_USER" | grep -qw kvm; then
        KVM_STATUS="$TARGET_USER added to kvm group (log in again to use it)"
        echo "    Note: $TARGET_USER must log in again before /dev/kvm is accessible."
    else
        error "Could not give $TARGET_USER read/write access to /dev/kvm."
    fi
fi

echo "    /dev/kvm: $KVM_STATUS"

# ------------------------------------------------------------
# Download, verify and install
# ------------------------------------------------------------

check_binary() {
    local bin="$1" name="$2" info

    info="$(file -b "$bin")"

    [[ "$info" == ELF* ]] \
        || error "$name is not an ELF executable: $info"

    [[ "$info" == *"$ELF_ARCH"* ]] \
        || error "$name is not built for $ARCH: $info"

    [[ "$info" == *"statically linked"* || "$info" == *"static-pie linked"* ]] \
        || error "$name is not statically linked: $info"

    echo "    $name: static ELF for $ARCH"
}

if [[ "$UPDATE_REQUIRED" -eq 1 ]]; then
    TMP_DIR="$(mktemp -d)"
    chmod 700 "$TMP_DIR"

    ARCHIVE_NAME="firecracker-${RELEASE_TAG}-${ARCH}.tgz"
    ARCHIVE_URL="$RELEASES_URL/download/$RELEASE_TAG/$ARCHIVE_NAME"
    CHECKSUM_URL="$ARCHIVE_URL.sha256.txt"
    ARCHIVE="$TMP_DIR/$ARCHIVE_NAME"

    echo "==> Downloading $ARCHIVE_NAME"

    "${CURL[@]}" -o "$ARCHIVE" "$ARCHIVE_URL" \
        || error "Download failed: $ARCHIVE_URL"
    "${CURL[@]}" -o "$TMP_DIR/checksum.txt" "$CHECKSUM_URL" \
        || error "Download failed: $CHECKSUM_URL"

    echo "==> Verifying archive checksum"

    EXPECTED_HASH="$(awk -v f="$ARCHIVE_NAME" '$2 == f || $2 == "*" f { print $1; exit }' "$TMP_DIR/checksum.txt")"
    [[ "$EXPECTED_HASH" =~ ^[0-9a-f]{64}$ ]] \
        || error "Could not read a SHA-256 hash from $CHECKSUM_URL"

    ACTUAL_HASH="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
    [[ "$EXPECTED_HASH" == "$ACTUAL_HASH" ]] \
        || error "SHA-256 mismatch for $ARCHIVE_NAME (expected $EXPECTED_HASH, got $ACTUAL_HASH)."

    echo "    SHA-256: $ACTUAL_HASH (matches)"

    echo "==> Extracting release"

    EXTRACT_DIR="$TMP_DIR/extract"
    mkdir -m 700 "$EXTRACT_DIR"
    tar -xzf "$ARCHIVE" --no-same-owner --no-same-permissions -C "$EXTRACT_DIR" \
        || error "Release archive is not a valid gzip tar archive."

    FC_SRC="$(find "$EXTRACT_DIR" -type f -name "firecracker-${RELEASE_TAG}-${ARCH}" -print -quit)"
    JAILER_SRC="$(find "$EXTRACT_DIR" -type f -name "jailer-${RELEASE_TAG}-${ARCH}" -print -quit)"

    [[ -n "$FC_SRC" ]] || error "firecracker-${RELEASE_TAG}-${ARCH} not found in the archive."
    [[ -n "$JAILER_SRC" ]] || error "jailer-${RELEASE_TAG}-${ARCH} not found in the archive."

    echo "==> Verifying binaries"

    check_binary "$FC_SRC" "firecracker"
    check_binary "$JAILER_SRC" "jailer"

    echo "==> Installing to $BIN_DIR"

    # Stage both binaries next to their targets, then rename them into place,
    # so a failure never leaves a half-written binary or mismatched versions.
    install -m 755 -o root -g root "$FC_SRC" "$BIN_DIR/.firecracker.new"
    install -m 755 -o root -g root "$JAILER_SRC" "$BIN_DIR/.jailer.new"
    mv -f "$BIN_DIR/.firecracker.new" "$BIN_DIR/firecracker"
    mv -f "$BIN_DIR/.jailer.new" "$BIN_DIR/jailer"
fi

# ------------------------------------------------------------
# Test
# ------------------------------------------------------------

echo "==> Testing installed binaries"

"$BIN_DIR/firecracker" --version | head -n1
"$BIN_DIR/jailer" --version | head -n1

INSTALLED_FC="$(binary_version "$BIN_DIR/firecracker")"

if [[ "$TARGET_USER" != "root" ]]; then
    run_as_target "$BIN_DIR/firecracker" --version >/dev/null \
        || error "firecracker does not run as $TARGET_USER."
    run_as_target "$BIN_DIR/jailer" --version >/dev/null \
        || error "jailer does not run as $TARGET_USER."
    echo "    Both binaries run as $TARGET_USER"
fi

# ------------------------------------------------------------
# Result
# ------------------------------------------------------------

echo
echo "============================================================"
echo " Firecracker & Jailer installed successfully"
echo "============================================================"
echo
echo "Architecture     : $ARCH"
echo "Version          : $INSTALLED_FC"
echo "Kernel           : $HOST_KERNEL"
echo "KVM Status       : $KVM_STATUS"
echo "TUN/TAP          : verified"
echo "Binaries         : $BIN_DIR/firecracker"
echo "                   $BIN_DIR/jailer"
echo "Data Directory   : $DATA_ROOT"
echo "Base Images      : $BASE_IMAGES_DIR"
echo "Instances        : $INSTANCES_DIR"
echo "Jailer Chroot    : $JAILER_DIR"
echo
