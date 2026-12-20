#!/bin/bash
set -euo pipefail

# ============================================================
# Firecracker and jailer unattended installer
#
# Installs the latest stable release of Firecracker and its
# jailer on Debian or a Debian derivative such as Ubuntu, on
# x86_64 or aarch64. It checks the host first, verifies the
# download, and gives one user access to /dev/kvm. README.md
# describes each step.
#
# Optional environment variables:
#   FORCE=1           reinstall even when the latest release is
#                     already installed
#   TARGET_USER=name  the non-root user who gets KVM access
#                     (default: the user who ran sudo)
# ============================================================

REPO="firecracker-microvm/firecracker"
RELEASES_URL="https://github.com/$REPO/releases"
POLICY_BASE_URL="https://raw.githubusercontent.com/$REPO"

BIN_DIR="/usr/local/bin"
DATA_ROOT="/var/lib/firecracker-data"
BASE_IMAGES_DIR="$DATA_ROOT/base"
INSTANCES_DIR="$DATA_ROOT/instances"

# The jailer builds its chroots under this directory when it is started with
# --chroot-base-dir set to it.
JAILER_DIR="$DATA_ROOT/jailer"

# Every request is limited to HTTPS, redirects included. Without the
# connection timeout, a server that does not answer keeps each attempt
# waiting for about two minutes.
CURL=(curl -fsSL --proto '=https' --tlsv1.2 --connect-timeout 20 --retry 5 --retry-delay 2 --retry-all-errors)

# The small requests use these limits as well. curl puts no limit of its own
# on a transfer, so a server that accepts the connection and then sends
# nothing would keep the installer waiting for good. Each attempt gets 60
# seconds and no retry starts after two minutes, so such a server costs about
# two minutes in all.
CURL_LOOKUP=("${CURL[@]}" --max-time 60 --retry-max-time 120)

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

error() {
    {
        echo
        echo "ERROR: $*"
        echo
    } >&2
    exit 1
}

usage() {
    cat <<EOF
Install the latest stable Firecracker and jailer

Usage: sudo $0

Environment:
  FORCE=1            reinstall even when the latest release is already installed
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
# Root privileges
# ------------------------------------------------------------

if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 \
        || error "This script requires root privileges. Run it as root or install sudo."

    # BASH_SOURCE is empty when bash reads the script from a pipe. $0 is then
    # the name of the shell, and a file of that name in the current directory
    # would pass the check below and be run through sudo.
    SCRIPT_PATH="$(realpath "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"
    [[ -f "$SCRIPT_PATH" ]] \
        || error "Cannot re-run through sudo when the script is piped. Save it to a file, then run: sudo bash install-firecracker.sh"

    echo "Root privileges required. Re-running with sudo..."
    exec sudo --preserve-env=FORCE,TARGET_USER -- bash "$SCRIPT_PATH" "$@"
fi

# usermod, groupadd, runuser and modprobe are in the sbin directories, which
# root's PATH lacks after a plain `su` on Debian.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# The non-root user who gets KVM access and who runs the binaries in the
# installer's tests. It is the user who ran sudo unless TARGET_USER names
# another account, and root when there is neither.
TARGET_USER="${TARGET_USER:-${SUDO_USER:-root}}"

# id also accepts a user ID, while runuser and usermod below need the name.
TARGET_NAME="$(id -un -- "$TARGET_USER" 2>/dev/null)" \
    || error "Target user '$TARGET_USER' does not exist."
TARGET_USER="$TARGET_NAME"

run_as_target() {
    if [[ "$TARGET_USER" == "root" ]]; then
        "$@"
    else
        runuser -u "$TARGET_USER" -- "$@"
    fi
}

# Two runs at the same time would write the same staged binaries, and each
# would remove the other's on exit. The lock is taken before the exit trap is
# set, so a run that is refused here removes nothing.
exec 9>/run/install-firecracker.lock
flock -n 9 || error "Another run of this installer is in progress."

TMP_DIR=""

cleanup() {
    # Both removals must run even when the first one fails or another signal
    # arrives, as it does when sudo closes its terminal after passing on a
    # hangup.
    set +e
    trap '' HUP INT PIPE TERM

    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
    rm -f -- "$BIN_DIR/.firecracker.new" "$BIN_DIR/.jailer.new"
}

# A signal ends the script through exit, so that the cleanup runs and the exit
# status names the signal.
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# ------------------------------------------------------------
# Distribution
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

# ------------------------------------------------------------
# Architecture and page size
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
# Packages
# ------------------------------------------------------------

echo "==> Checking packages"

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
    # apt-get runs without the lock's descriptor, because a service that a
    # package starts would inherit it and keep the lock after this script has
    # exited.
    apt-get update 9>&-
    apt-get install -y --no-install-recommends "${MISSING_PACKAGES[@]}" 9>&-
else
    echo "    All required packages are installed"
fi

# ------------------------------------------------------------
# Latest release
# ------------------------------------------------------------

echo "==> Finding latest Firecracker release"

# GitHub redirects /releases/latest to the page of the newest release that is
# not a prerelease. The tag is read from that address, which needs no call to
# GitHub's rate-limited API.
LATEST_URL="$("${CURL_LOOKUP[@]}" -o /dev/null -w '%{url_effective}' "$RELEASES_URL/latest")" \
    || error "Could not reach $RELEASES_URL/latest."

RELEASE_TAG="${LATEST_URL##*/}"

[[ "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
    || error "Unexpected release tag from GitHub: '$RELEASE_TAG'"

VERSION="${RELEASE_TAG#v}"

echo "    Latest release: $VERSION"

# Prints the version that the Firecracker or jailer binary $1 reports, without
# the leading "v". It prints nothing when the binary cannot run or exits with
# an error. The binary runs as the target user, because asking for a version
# needs no privileges and the file can be one that has only just been
# downloaded.
binary_version() {
    local output

    output="$(run_as_target "$1" --version 2>/dev/null)" || return 0
    grep -oE -m1 'v[0-9]+\.[0-9]+\.[0-9]+' <<< "$output" | head -n1 | sed 's/^v//' || true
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
# Host kernel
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

# The supported host kernel lines are read from docs/kernel-policy.md of the
# release that this run installs or keeps, so the script has no list of its
# own to update when upstream changes the policy. The policy deprecates the
# oldest line once a third one is added, so when three or more lines are
# listed the oldest one is not accepted.
if [[ "$UPDATE_REQUIRED" -eq 0 ]]; then
    POLICY_TAG="v$INSTALLED_FC"
else
    POLICY_TAG="$RELEASE_TAG"
fi
POLICY_URL="$POLICY_BASE_URL/$POLICY_TAG/docs/kernel-policy.md"

POLICY_LINES=()
if POLICY="$("${CURL_LOOKUP[@]}" "$POLICY_URL" 2>/dev/null)"; then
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
        error "Host kernel $HOST_KERNEL is older than $MIN_LINE, the oldest host kernel line that Firecracker's kernel support policy ($POLICY_TAG) still supports."
    fi

    echo "    Supported lines (policy $POLICY_TAG): ${SUPPORTED_LINES[*]}"

    if [[ " ${SUPPORTED_LINES[*]} " != *" $HOST_LINE "* ]]; then
        echo "    Note: Firecracker is not tested on host kernel line $HOST_LINE. It usually works there."
    fi
fi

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

KVM_TEST_CMD='exec 3<>/dev/kvm'

bash -c "$KVM_TEST_CMD" 2>/dev/null \
    || error "/dev/kvm exists, but even root cannot open it, so KVM is not usable on this host."

# Root cannot change the device node on every host: a container, for example,
# can get /dev/kvm from its host read-only. The access test below then decides
# whether the node's own permissions are enough.
if ! { chgrp kvm /dev/kvm && chmod 660 /dev/kvm; } 2>/dev/null; then
    echo "    Note: could not set the group and mode of /dev/kvm; its own permissions stay in effect."
fi

# The rule gives the device the same group and mode whenever udev sets it up,
# as at boot. A host without udev, such as a container, has no rules directory
# and no use for the rule. A file of this name that lacks the rule is the
# administrator's own, with whatever else it sets for the device, so it is not
# overwritten.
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

    # The trigger only queues an event. Waiting for udev to handle it keeps
    # udev from rewriting the device's ACL after the entry below has been set.
    udevadm settle --timeout=10 2>/dev/null || true
fi

# The membership is checked before usermod runs so that the closing note
# about a new login appears only on the run that adds the user.
ADDED_TO_KVM_GROUP=0
KVM_STATUS="read/write for root"

if [[ "$TARGET_USER" != "root" ]]; then
    if [[ " $(id -nG "$TARGET_USER") " == *" kvm "* ]]; then
        echo "    $TARGET_USER is already in the kvm group"
    else
        echo "    Adding $TARGET_USER to the kvm group"
        usermod -aG kvm "$TARGET_USER"
        ADDED_TO_KVM_GROUP=1
    fi

    # runuser starts the test with the groups that the user has in the group
    # database, so the membership added above already counts and a failure
    # here is not one that a new login would cure. The test runs before the
    # ACL entry below is set, because access that only the entry gives does
    # not last.
    run_as_target bash -c "$KVM_TEST_CMD" 2>/dev/null \
        || error "$TARGET_USER cannot open /dev/kvm for reading and writing (the device belongs to $(stat -c '%U:%G' /dev/kvm) and has mode $(stat -c '%a' /dev/kvm))."

    # The ACL entry lets a shell that the user already has open use /dev/kvm,
    # because group membership takes effect only at the next login. On a host
    # with systemd's uaccess rule the entry does not last: the kernel sends an
    # event for /dev/kvm when a VM starts or stops, and udev then rewrites the
    # device's ACL without the entry.
    setfacl -m "u:$TARGET_USER:rw" /dev/kvm 2>/dev/null || true

    KVM_STATUS="read/write for $TARGET_USER"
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

    # The archive has no overall time limit, because the speed of the
    # connection is unknown. curl gives up on a transfer that stays under
    # 1 KiB/s for 30 seconds instead.
    "${CURL[@]}" --speed-limit 1024 --speed-time 30 -o "$ARCHIVE" "$ARCHIVE_URL" \
        || error "Download failed: $ARCHIVE_URL"
    "${CURL_LOOKUP[@]}" -o "$TMP_DIR/checksum.txt" "$CHECKSUM_URL" \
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

    # Both binaries are staged next to their targets and renamed into place
    # after the checks below. A rename within one directory is atomic, so no
    # binary is ever half-written, and a run that fails before the renames
    # changes neither of the installed binaries.
    install -m 755 -o root -g root "$FC_SRC" "$BIN_DIR/.firecracker.new"
    install -m 755 -o root -g root "$JAILER_SRC" "$BIN_DIR/.jailer.new"

    # Each staged binary runs once before the rename, because a download that
    # cannot execute on this host must not take the place of a working
    # installation. The staged copies are run instead of the extracted files
    # because the temporary directory can be on a noexec mount, and because
    # the target user, who runs them, cannot read that directory.
    for name in firecracker jailer; do
        STAGED_VERSION="$(binary_version "$BIN_DIR/.$name.new")"

        [[ -n "$STAGED_VERSION" ]] \
            || error "The downloaded $name does not run on this host, so $BIN_DIR/firecracker and $BIN_DIR/jailer were not changed."

        [[ "$STAGED_VERSION" == "$VERSION" ]] \
            || error "The downloaded $name reports version $STAGED_VERSION instead of $VERSION, so $BIN_DIR/firecracker and $BIN_DIR/jailer were not changed."
    done

    mv -f "$BIN_DIR/.firecracker.new" "$BIN_DIR/firecracker"
    mv -f "$BIN_DIR/.jailer.new" "$BIN_DIR/jailer"
fi

# ------------------------------------------------------------
# Test
# ------------------------------------------------------------

echo "==> Testing installed binaries as $TARGET_USER"

INSTALLED_FC="$(binary_version "$BIN_DIR/firecracker")"
INSTALLED_JAILER="$(binary_version "$BIN_DIR/jailer")"

[[ -n "$INSTALLED_FC" ]] || error "$BIN_DIR/firecracker does not run as $TARGET_USER."
[[ -n "$INSTALLED_JAILER" ]] || error "$BIN_DIR/jailer does not run as $TARGET_USER."

echo "    firecracker $INSTALLED_FC"
echo "    jailer $INSTALLED_JAILER"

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

if [[ "$TARGET_USER" == "root" ]]; then
    echo "Note: this run was for root, so no other user was given access to /dev/kvm. Run the installer with TARGET_USER=<name> to give a user access."
    echo
fi

if [[ "$ADDED_TO_KVM_GROUP" -eq 1 ]]; then
    echo "Note: $TARGET_USER was added to the kvm group. A shell that is already open gets the group at the next login; until then, run 'newgrp kvm' in it before using /dev/kvm as $TARGET_USER."
    echo
fi
