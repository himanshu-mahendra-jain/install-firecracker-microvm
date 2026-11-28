#!/bin/bash
set -euo pipefail

# ============================================================
# Firecracker - persistent Debian VM
#
#   sudo ./firecracker-demo-debian.sh create          build kernel + Debian disk
#   sudo ./firecracker-demo-debian.sh start           boot the VM in the background
#   sudo ./firecracker-demo-debian.sh console         attach to the serial console
#   sudo ./firecracker-demo-debian.sh stop            shut the VM down
#   sudo ./firecracker-demo-debian.sh restart
#   sudo ./firecracker-demo-debian.sh status
#   sudo ./firecracker-demo-debian.sh update-kernel   fetch the newest CI kernel
#   sudo ./firecracker-demo-debian.sh destroy         delete the VM disk
#
# The VM disk persists across stop/start and host reboots; only "destroy"
# deletes it. Firecracker runs through the jailer: chrooted, as an unprivileged
# system user, in its own PID namespace. Requires install-firecracker.sh.
#
# Environment (read by create unless noted):
#   DEBIAN_RELEASE      suite or codename to install      (default: stable)
#   DEBIAN_MIRROR       Debian mirror                     (default: http://deb.debian.org/debian)
#   ROOTFS_SIZE_GB      sparse disk size in GiB           (default: 10)
#   GUEST_USER          console user, password = name     (default: debian)
#   GUEST_TIMEZONE      guest time zone                   (default: Etc/UTC)
#   GUEST_DNS           guest name servers                (default: "1.1.1.1 8.8.8.8")
#   GUEST_SETUP_SCRIPT  script run as root in the guest chroot at the end of create
#   VCPU_COUNT          vCPUs, read by start              (default: 2)
#   MEMORY_MB           memory in MiB, read by start      (default: 2048)
# ============================================================

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

VM_NAME="debian"

DEBIAN_RELEASE="${DEBIAN_RELEASE:-stable}"
DEBIAN_MIRROR="${DEBIAN_MIRROR:-http://deb.debian.org/debian}"
DEBIAN_SECURITY_MIRROR="http://security.debian.org/debian-security"
ROOTFS_SIZE_GB="${ROOTFS_SIZE_GB:-10}"
GUEST_USER="${GUEST_USER:-debian}"
GUEST_TIMEZONE="${GUEST_TIMEZONE:-Etc/UTC}"
GUEST_DNS="${GUEST_DNS:-1.1.1.1 8.8.8.8}"
GUEST_SETUP_SCRIPT="${GUEST_SETUP_SCRIPT:-}"
VCPU_COUNT="${VCPU_COUNT:-2}"
MEMORY_MB="${MEMORY_MB:-2048}"

# Networking. The guest address is passed on the kernel command line at each
# start, so changes here take effect on the next start without a rebuild.
TAP_DEV="fc-$VM_NAME"
NFT_TABLE="fc_$VM_NAME"
HOST_IP="172.16.0.1"
GUEST_IP="172.16.0.2"
NETMASK="255.255.255.0"
PREFIX_LEN="24"
GUEST_MAC="06:00:AC:10:00:02"

FC="/usr/local/bin/firecracker"
JAILER="/usr/local/bin/jailer"

DATA_ROOT="/var/lib/firecracker-data"
BASE_DIR="$DATA_ROOT/base"
INSTANCE_DIR="$DATA_ROOT/instances/$VM_NAME"
RUNTIME_DIR="$INSTANCE_DIR/runtime"

ROOTFS="$INSTANCE_DIR/rootfs.ext4"
KERNEL="$BASE_DIR/firecracker-ci-vmlinux"
KERNEL_SHA="$KERNEL.sha256"
KERNEL_REF="$KERNEL.ref"

FC_LOG="$RUNTIME_DIR/firecracker.log"
JAILER_LOG="$RUNTIME_DIR/jailer.log"
SERIAL_LOG="$RUNTIME_DIR/serial.log"
CONSOLE_IN="$RUNTIME_DIR/console.in"
IP_FORWARD_SAVED="$RUNTIME_DIR/ip_forward.saved"
SERIAL_TRIMMER_PID="$RUNTIME_DIR/serial-trimmer.pid"
LOG_WRITER_PID="$RUNTIME_DIR/log-writer.pid"

# The guest can fill these logs, so each is capped at LOG_MAX_MB and rotated
# once to <name>.1, bounding each log at twice that size.
LOG_MAX_MB=16

# Guest traffic to these networks is dropped. 169.254.0.0/16 covers cloud
# metadata services (e.g. 169.254.169.254), which can hand out host credentials.
# Add private ranges such as 192.168.0.0/16 to keep the guest off your LAN.
GUEST_BLOCKED_NETS="169.254.0.0/16"

# cgroup v2 limits applied by the jailer: memory for the guest plus this much
# for Firecracker itself and disk caching, and CPU time for one more CPU than
# the guest has vCPUs.
CGROUP_MEMORY_HEADROOM_MB=256
CGROUP_DIR="/sys/fs/cgroup/firecracker/$VM_NAME"

# Jailer. Firecracker runs chrooted in JAIL_ROOT as the unprivileged JAIL_USER,
# in its own PID namespace. The jail is rebuilt at every start and removed at
# stop; the kernel and disk are hard links into it, so they must live on the
# same filesystem as the chroot base.
JAIL_USER="fc-$VM_NAME"
CHROOT_BASE="$DATA_ROOT/jailer"
JAIL_DIR="$CHROOT_BASE/firecracker/$VM_NAME"
JAIL_ROOT="$JAIL_DIR/root"

# Paths as Firecracker sees them inside the chroot, and their host paths.
JAILED_KERNEL="/vmlinux"
JAILED_ROOTFS="/rootfs.ext4"
JAILED_LOG="/firecracker.log"
JAILED_API_SOCK="/firecracker.socket"
API_SOCK="$JAIL_ROOT$JAILED_API_SOCK"
PID_FILE="$JAIL_ROOT/firecracker.pid"

CI_BUCKET="https://s3.amazonaws.com/spec.ccfc.min"

# ------------------------------------------------------------
# Helpers
# ------------------------------------------------------------

error() {
    echo
    echo "ERROR: $*" >&2
    echo
    exit 1
}

usage() {
    cat <<EOF
Persistent Debian VM on Firecracker

Usage: sudo $0 <command>

  create          download the guest kernel and build the Debian disk
  start           boot the VM in the background
  console         attach to the serial console (Ctrl+] detaches)
  stop            shut the VM down (graceful, then forced)
  restart         stop, then start
  status          show VM state and configuration
  update-kernel   replace the guest kernel with the newest Firecracker CI build
  destroy         stop the VM and delete its disk

The VM disk persists across stop/start; only "destroy" deletes it.
EOF
}

COMMAND="${1:-}"

case "$COMMAND" in
    create|start|stop|restart|status|console|update-kernel|destroy) ;;
    -h|--help|help) usage; exit 0 ;;
    *) usage; exit 1 ;;
esac

# ------------------------------------------------------------
# Root privileges
# ------------------------------------------------------------

if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 \
        || error "This script requires root privileges. Run it as root or install sudo."

    SCRIPT_PATH="$(realpath "$0" 2>/dev/null || echo "$0")"
    [[ -f "$SCRIPT_PATH" ]] \
        || error "Cannot re-run through sudo when the script is piped. Save it to a file first."

    exec sudo --preserve-env=DEBIAN_RELEASE,DEBIAN_MIRROR,ROOTFS_SIZE_GB,GUEST_USER,GUEST_TIMEZONE,GUEST_DNS,GUEST_SETUP_SCRIPT,VCPU_COUNT,MEMORY_MB \
        -- bash "$SCRIPT_PATH" "$@"
fi

# ------------------------------------------------------------
# Configuration checks
# ------------------------------------------------------------

[[ "$VCPU_COUNT" =~ ^[1-9][0-9]*$ ]] || error "VCPU_COUNT must be a positive integer."
[[ "$ROOTFS_SIZE_GB" =~ ^[1-9][0-9]*$ ]] || error "ROOTFS_SIZE_GB must be a positive integer."
[[ "$MEMORY_MB" =~ ^[1-9][0-9]*$ ]] || error "MEMORY_MB must be a positive integer."
(( MEMORY_MB % 2 == 0 )) || error "MEMORY_MB must be a multiple of 2 (transparent huge pages use 2 MiB pages)."
[[ "$GUEST_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || error "GUEST_USER '$GUEST_USER' is not a valid user name."
[[ "$GUEST_TIMEZONE" =~ ^[A-Za-z0-9_+/-]+$ ]] || error "GUEST_TIMEZONE '$GUEST_TIMEZONE' is not a valid time zone name."
[[ "$DEBIAN_RELEASE" =~ ^[a-z0-9-]+$ ]] || error "DEBIAN_RELEASE '$DEBIAN_RELEASE' is not a valid suite name."

if [[ -n "$GUEST_SETUP_SCRIPT" ]]; then
    GUEST_SETUP_SCRIPT="$(realpath "$GUEST_SETUP_SCRIPT" 2>/dev/null || true)"
    [[ -f "$GUEST_SETUP_SCRIPT" && -r "$GUEST_SETUP_SCRIPT" ]] \
        || error "GUEST_SETUP_SCRIPT is not a readable file."
fi

# ------------------------------------------------------------
# Host checks and dependencies
# ------------------------------------------------------------

case "$(uname -m)" in
    # Expected `file` output for a guest kernel: Firecracker CI ships an ELF
    # vmlinux on x86_64 and an ARM64 boot Image (still named vmlinux-*) on aarch64.
    x86_64) ARCH="x86_64"; KERNEL_FORMAT="ELF 64-bit LSB executable, x86-64" ;;
    aarch64|arm64) ARCH="aarch64"; KERNEL_FORMAT="Linux kernel ARM64 boot executable Image" ;;
    *) error "Unsupported architecture: $(uname -m)" ;;
esac

install_host_dependencies() {
    local packages=(
        ca-certificates
        curl
        debian-archive-keyring
        debootstrap
        e2fsprogs
        file
        grep
        iproute2
        nftables
        util-linux
    )
    local missing=() pkg

    for pkg in "${packages[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
            missing+=("$pkg")
        fi
    done

    [[ "${#missing[@]}" -eq 0 ]] && return 0

    echo "==> Installing missing host packages: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
}

require_firecracker() {
    [[ -x "$FC" ]] \
        || error "$FC not found. Run install-firecracker.sh first."

    local version
    version="$("$FC" --version 2>/dev/null | grep -oE -m1 'v[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^v//' || true)"

    [[ -n "$version" ]] || error "Could not read the Firecracker version from $FC."

    [[ -x "$JAILER" ]] \
        || error "$JAILER not found. Run install-firecracker.sh first."

    local jailer_version
    jailer_version="$("$JAILER" --version 2>/dev/null | grep -oE -m1 'v[0-9]+\.[0-9]+\.[0-9]+' | sed 's/^v//' || true)"
    [[ "$jailer_version" == "$version" ]] \
        || error "Jailer (${jailer_version:-unknown}) and Firecracker ($version) versions differ. Re-run install-firecracker.sh."
}

prepare_directories() {
    # Same layout and modes as install-firecracker.sh; existing modes are kept.
    [[ -d "$DATA_ROOT" ]] || install -d -m 755 "$DATA_ROOT"
    [[ -d "$BASE_DIR" ]] || install -d -m 755 "$BASE_DIR"
    [[ -d "$DATA_ROOT/instances" ]] || install -d -m 700 "$DATA_ROOT/instances"
    [[ -d "$CHROOT_BASE" ]] || install -d -m 700 "$CHROOT_BASE"
    install -d -m 700 "$INSTANCE_DIR" "$RUNTIME_DIR"
}

# System user the jailed Firecracker runs as: no home, no login shell.
ensure_jail_user() {
    if ! id "$JAIL_USER" >/dev/null 2>&1; then
        echo "==> Creating system user $JAIL_USER for the jailed Firecracker"
        useradd --system --user-group --no-create-home \
            --home-dir /nonexistent --shell /usr/sbin/nologin "$JAIL_USER"
    fi
    JAIL_UID="$(id -u "$JAIL_USER")"
    JAIL_GID="$(id -g "$JAIL_USER")"
}

# ------------------------------------------------------------
# Running state
# ------------------------------------------------------------

# True if PID is this VM's jailed Firecracker. The jailer pivots into the jail
# in a new mount namespace, so from the host its executable is "/firecracker";
# the jailer always passes --id first.
is_jailed_firecracker() {
    local pid="$1" cmdline

    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    cmdline="$( { tr '\0' ' ' < "/proc/$pid/cmdline"; } 2>/dev/null || true)"
    [[ "$cmdline" == "/firecracker --id $VM_NAME "* ]]
}

vm_pid() {
    local pid

    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    is_jailed_firecracker "$pid" || return 1
    echo "$pid"
}

is_running() {
    vm_pid >/dev/null
}

api_put() {
    local path="$1" body="$2" response

    if response="$(curl --silent --fail-with-body \
        --connect-timeout 5 --max-time 15 \
        --unix-socket "$API_SOCK" \
        -X PUT -H 'Content-Type: application/json' \
        -d "$body" \
        "http://localhost$path" 2>&1)"; then
        return 0
    fi

    echo "Firecracker API PUT $path failed: ${response:-no response}" >&2
    # The demo uses recent settings (transparent huge pages, drive discard)
    # that older Firecracker releases reject.
    if [[ "$response" == *fault_message* ]]; then
        echo "If Firecracker is outdated, update it by re-running install-firecracker.sh." >&2
    fi
    return 1
}

# ------------------------------------------------------------
# Networking
# ------------------------------------------------------------

host_default_iface() {
    ip -o route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
}

cleanup_network() {
    nft delete table inet "$NFT_TABLE" 2>/dev/null || true

    if ip link show "$TAP_DEV" >/dev/null 2>&1; then
        ip link delete "$TAP_DEV" 2>/dev/null || true
    fi

    if [[ -f "$IP_FORWARD_SAVED" ]]; then
        sysctl -qw "net.ipv4.ip_forward=$(cat "$IP_FORWARD_SAVED")" || true
        rm -f "$IP_FORWARD_SAVED"
    fi
}

setup_network() {
    local iface

    echo "==> Setting up network"

    cleanup_network

    iface="$(host_default_iface)"
    [[ -n "$iface" ]] || error "Could not determine the host's default network interface."

    # Owned by the jail user so the unprivileged Firecracker can attach to it.
    ip tuntap add dev "$TAP_DEV" mode tap user "$JAIL_UID" group "$JAIL_GID"
    ip addr add "$HOST_IP/$PREFIX_LEN" dev "$TAP_DEV"
    ip link set dev "$TAP_DEV" up

    # Remember the previous value so stop can restore it.
    cat /proc/sys/net/ipv4/ip_forward > "$IP_FORWARD_SAVED"
    sysctl -qw net.ipv4.ip_forward=1

    # Both filter chains accept by default so they never affect other traffic
    # on the host (containers, other VMs); they only act on the TAP device.
    #   input:   the guest may answer the host, but cannot open connections to
    #            the host itself (e.g. its SSH server)
    #   forward: the guest may reach the internet, except GUEST_BLOCKED_NETS;
    #            replies come back in; anything else to or from it is dropped
    nft -f - <<EOF
table inet $NFT_TABLE {
    chain input {
        type filter hook input priority filter; policy accept;
        iifname "$TAP_DEV" ct state established,related accept
        iifname "$TAP_DEV" counter drop
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "$TAP_DEV" ip daddr { ${GUEST_BLOCKED_NETS// /, } } counter drop
        iifname "$TAP_DEV" oifname "$iface" ip saddr $GUEST_IP accept
        iifname "$iface" oifname "$TAP_DEV" ip daddr $GUEST_IP ct state established,related accept
        iifname "$TAP_DEV" drop
        oifname "$TAP_DEV" drop
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "$iface" ip saddr $GUEST_IP masquerade
    }
}
EOF

    echo "    $TAP_DEV $HOST_IP/$PREFIX_LEN -> NAT via $iface"
}

# ------------------------------------------------------------
# Guest kernel
#
# Uses the newest kernel from Firecracker's CI artifacts, the same source
# as Firecracker's getting-started guide. The bucket publishes no checksum,
# so the SHA-256 recorded at download is checked before each start.
# ------------------------------------------------------------

latest_kernel_key() {
    local prefix key

    prefix="$(curl -fsSL "$CI_BUCKET?list-type=2&prefix=firecracker-ci/&delimiter=/" \
        | grep -oP '(?<=<Prefix>)firecracker-ci/[0-9]{8}-[^/]+/(?=</Prefix>)' \
        | sort | tail -n1)" || true
    [[ -n "$prefix" ]] || error "Could not find the latest Firecracker CI build."

    key="$(curl -fsSL "$CI_BUCKET?list-type=2&prefix=${prefix}${ARCH}/vmlinux-" \
        | grep -oP "(?<=<Key>)${prefix}${ARCH}/vmlinux-[0-9]+\.[0-9]+\.[0-9]+(?=</Key>)" \
        | sort -V | tail -n1)" || true
    [[ -n "$key" ]] || error "Could not find a guest kernel in $prefix."

    echo "$key"
}

download_kernel() {
    local mode="${1:-}" key tmp info

    if [[ -s "$KERNEL" && "$mode" != "update" ]]; then
        echo "==> Guest kernel already present: $(basename "$(cat "$KERNEL_REF" 2>/dev/null || echo unknown)")"
        return 0
    fi

    echo "==> Finding the newest Firecracker CI guest kernel"
    key="$(latest_kernel_key)"
    echo "    $key"

    if [[ -s "$KERNEL" && "$(cat "$KERNEL_REF" 2>/dev/null || true)" == "$key" ]]; then
        echo "    Already installed"
        return 0
    fi

    tmp="$(mktemp "$BASE_DIR/.vmlinux.XXXXXX")"
    if ! curl -fL --retry 5 --retry-delay 2 --retry-all-errors --progress-bar \
        -o "$tmp" "$CI_BUCKET/$key"; then
        rm -f "$tmp"
        error "Kernel download failed."
    fi

    info="$(file -b "$tmp")"
    if [[ "$info" != "$KERNEL_FORMAT"* ]]; then
        rm -f "$tmp"
        error "Downloaded kernel is not a $ARCH kernel image: $info"
    fi

    chmod 644 "$tmp"
    mv -f "$tmp" "$KERNEL"
    sha256sum "$KERNEL" > "$KERNEL_SHA"
    echo "$key" > "$KERNEL_REF"

    echo "    Installed $(basename "$key") to $KERNEL"
    echo "    SHA-256: $(awk '{print $1}' "$KERNEL_SHA")"
}

# ------------------------------------------------------------
# Debian root filesystem
# ------------------------------------------------------------

BUILD_DIR=""
ROOTFS_PARTIAL="$INSTANCE_DIR/.rootfs.ext4.partial"

cleanup_build() {
    local mnt

    [[ -n "$BUILD_DIR" ]] || return 0

    while read -r mnt; do
        [[ -n "$mnt" ]] || continue
        umount "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
    done < <(findmnt -rn -o TARGET | grep -E "^${BUILD_DIR}(/|$)" | sort -r)

    rmdir "$BUILD_DIR" 2>/dev/null || true
    rm -f "$ROOTFS_PARTIAL"
    BUILD_DIR=""
}

in_chroot() {
    chroot "$BUILD_DIR" /usr/bin/env -i \
        PATH=/usr/sbin:/usr/bin:/sbin:/bin \
        HOME=/root \
        LANG=C.UTF-8 \
        DEBIAN_FRONTEND=noninteractive \
        GUEST_USER="$GUEST_USER" \
        "$@"
}

suite_exists() {
    curl -fsSL -o /dev/null "$1/dists/$2/Release"
}

create_rootfs() {
    local codename keyring dns rc=0

    echo "==> Resolving Debian release '$DEBIAN_RELEASE'"
    codename="$(curl -fsSL "$DEBIAN_MIRROR/dists/$DEBIAN_RELEASE/Release" \
        | awk '/^Codename:/ { print $2; exit }')" || true
    [[ "$codename" =~ ^[a-z]+$ ]] \
        || error "Could not find Debian release '$DEBIAN_RELEASE' on $DEBIAN_MIRROR."
    echo "    Codename: $codename"

    BUILD_DIR="$(mktemp -d "$INSTANCE_DIR/.build.XXXXXX")"
    trap cleanup_build EXIT

    echo "==> Creating ${ROOTFS_SIZE_GB} GiB sparse disk"
    rm -f "$ROOTFS_PARTIAL"
    truncate -s "${ROOTFS_SIZE_GB}G" "$ROOTFS_PARTIAL"
    chmod 600 "$ROOTFS_PARTIAL"
    mkfs.ext4 -F -q -m 0 -L debian-root "$ROOTFS_PARTIAL"
    mount -o loop "$ROOTFS_PARTIAL" "$BUILD_DIR"

    echo "==> Running debootstrap ($codename, minbase)"
    debootstrap --variant=minbase --arch="$(dpkg --print-architecture)" \
        "$codename" "$BUILD_DIR" "$DEBIAN_MIRROR"

    mount --rbind /dev "$BUILD_DIR/dev"
    mount --make-rslave "$BUILD_DIR/dev"
    mount -t proc proc "$BUILD_DIR/proc"
    mount -t sysfs sysfs "$BUILD_DIR/sys"

    # Host resolver for the build only; replaced with GUEST_DNS at the end.
    rm -f "$BUILD_DIR/etc/resolv.conf"
    cp -L /etc/resolv.conf "$BUILD_DIR/etc/resolv.conf"

    # Keep package scripts from starting services inside the chroot.
    printf '#!/bin/sh\nexit 101\n' > "$BUILD_DIR/usr/sbin/policy-rc.d"
    chmod 755 "$BUILD_DIR/usr/sbin/policy-rc.d"

    echo "==> Configuring APT sources"
    keyring="/usr/share/keyrings/debian-archive-keyring.pgp"
    [[ -e "$BUILD_DIR$keyring" ]] || keyring="/usr/share/keyrings/debian-archive-keyring.gpg"

    rm -f "$BUILD_DIR/etc/apt/sources.list"
    {
        printf 'Types: deb\nURIs: %s\nSuites: %s' "$DEBIAN_MIRROR" "$codename"
        suite_exists "$DEBIAN_MIRROR" "$codename-updates" && printf ' %s' "$codename-updates"
        printf '\nComponents: main\nSigned-By: %s\n' "$keyring"
        if suite_exists "$DEBIAN_SECURITY_MIRROR" "$codename-security"; then
            printf '\nTypes: deb\nURIs: %s\nSuites: %s-security\nComponents: main\nSigned-By: %s\n' \
                "$DEBIAN_SECURITY_MIRROR" "$codename" "$keyring"
        fi
    } > "$BUILD_DIR/etc/apt/sources.list.d/debian.sources"
    sed 's/^/    /' "$BUILD_DIR/etc/apt/sources.list.d/debian.sources"

    echo "==> Installing guest packages"
    in_chroot apt-get update
    in_chroot apt-get dist-upgrade -y
    in_chroot apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        dbus-user-session \
        git \
        iproute2 \
        iputils-ping \
        systemd \
        systemd-sysv \
        tzdata \
        udev

    echo "==> Configuring guest"

    echo "$VM_NAME" > "$BUILD_DIR/etc/hostname"
    cat > "$BUILD_DIR/etc/hosts" <<EOF
127.0.0.1       localhost
127.0.1.1       $VM_NAME
::1             localhost ip6-localhost ip6-loopback
EOF

    [[ -e "$BUILD_DIR/usr/share/zoneinfo/$GUEST_TIMEZONE" ]] \
        || error "Unknown time zone: $GUEST_TIMEZONE"
    ln -sf "/usr/share/zoneinfo/$GUEST_TIMEZONE" "$BUILD_DIR/etc/localtime"
    echo "$GUEST_TIMEZONE" > "$BUILD_DIR/etc/timezone"

    # Console user. The password equals the user name; the guest has no SSH
    # server and no sudo, and is reachable only from this host.
    in_chroot useradd --create-home --shell /bin/bash --user-group "$GUEST_USER"
    echo "$GUEST_USER:$GUEST_USER" | in_chroot chpasswd
    chmod 700 "$BUILD_DIR/home/$GUEST_USER"

    # Allow systemd user services for the console user without a login.
    install -d -m 755 "$BUILD_DIR/var/lib/systemd/linger"
    touch "$BUILD_DIR/var/lib/systemd/linger/$GUEST_USER"

    # Log the console user in automatically on the serial console.
    install -d -m 755 "$BUILD_DIR/etc/systemd/system/serial-getty@ttyS0.service.d"
    cat > "$BUILD_DIR/etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $GUEST_USER --keep-baud 115200,57600,38400,9600 - \$TERM
EOF

    # Unprivileged ping (applied by systemd-sysctl at boot).
    install -d -m 755 "$BUILD_DIR/etc/sysctl.d"
    echo 'net.ipv4.ping_group_range = 0 2147483647' > "$BUILD_DIR/etc/sysctl.d/99-ping.conf"

    # The root device is passed by Firecracker on the kernel command line.
    echo '# Root filesystem is supplied by Firecracker (root=/dev/vda).' > "$BUILD_DIR/etc/fstab"

    if [[ -n "$GUEST_SETUP_SCRIPT" ]]; then
        echo "==> Running GUEST_SETUP_SCRIPT in the guest: $GUEST_SETUP_SCRIPT"
        install -m 700 "$GUEST_SETUP_SCRIPT" "$BUILD_DIR/root/guest-setup.sh"
        in_chroot /bin/bash /root/guest-setup.sh
        rm -f "$BUILD_DIR/root/guest-setup.sh"
    fi

    in_chroot apt-get clean
    rm -rf "$BUILD_DIR/var/lib/apt/lists/"*
    rm -f "$BUILD_DIR/usr/sbin/policy-rc.d"

    rm -f "$BUILD_DIR/etc/machine-id"
    in_chroot systemd-machine-id-setup >/dev/null

    rm -f "$BUILD_DIR/etc/resolv.conf"
    for dns in $GUEST_DNS; do
        echo "nameserver $dns"
    done > "$BUILD_DIR/etc/resolv.conf"

    echo "==> Unmounting and checking the filesystem"
    sync
    local build_dir="$BUILD_DIR"
    while read -r mnt; do
        umount "$mnt"
    done < <(findmnt -rn -o TARGET | grep -E "^${build_dir}(/|$)" | sort -r)

    e2fsck -f -p "$ROOTFS_PARTIAL" || rc=$?
    (( rc <= 1 )) || error "e2fsck reported errors on the new disk (exit $rc)."

    mv "$ROOTFS_PARTIAL" "$ROOTFS"
    rmdir "$build_dir"
    BUILD_DIR=""
    trap - EXIT
}

# ------------------------------------------------------------
# Commands
# ------------------------------------------------------------

create_vm() {
    [[ ! -f "$ROOTFS" ]] \
        || error "The VM already exists: $ROOTFS
Start it with '$0 start', or delete it with '$0 destroy'."

    require_firecracker
    install_host_dependencies
    prepare_directories
    download_kernel
    create_rootfs

    echo
    echo "============================================================"
    echo " Debian VM created"
    echo "============================================================"
    echo
    echo "Disk    : $ROOTFS"
    echo "Kernel  : $KERNEL ($(basename "$(cat "$KERNEL_REF")"))"
    echo "User    : $GUEST_USER (password: $GUEST_USER)"
    echo
    echo "Start it with: sudo $0 start"
    echo
}

JAILER_PID=""
START_DONE=0

# Firecracker's own log: copy its FIFO into FC_LOG, capping the file at
# LOG_MAX_MB and keeping one rotated copy (<file>.1). Runs detached and exits
# when Firecracker closes the FIFO. GNU head never reads past its byte count,
# so nothing is lost between rotations; stdbuf -o0 stops it from holding
# output back in its stdio buffer. Firecracker writes to the FIFO without
# blocking, so if the writer falls behind it drops log lines, which is harmless.
# (Firecracker opens the log path itself and does not append, so trimming a
# regular file in place, as for the serial log, would not work here.)
#
# The FIFO is opened read-write, which never blocks: a read-only open would
# wait for Firecracker to open it, and wait forever if start fails before
# that. As a side effect the writer never sees end-of-file, so
# stop_log_helpers always stops it.
start_capped_log_writer() {
    local fifo="$1" file="$2" pid_file="$3"

    rm -f "$file.1"
    # shellcheck disable=SC2016 # the inner script expands its own $1 and $2
    setsid bash -c '
        max="$1" file="$2"
        while :; do
            stdbuf -o0 head -c "$max" > "$file"
            [ "$(stat -c %s "$file")" -ge "$max" ] || exit 0
            mv -f "$file" "$file.1"
        done
    ' capped-log-writer "$((LOG_MAX_MB * 1024 * 1024))" "$file" \
        >/dev/null 2>&1 <>"$fifo" &
    echo $! > "$pid_file"
}

# Serial log: Firecracker appends to SERIAL_LOG directly. A regular file never
# refuses a write, while a full pipe would make Firecracker drop guest console
# output. Every 2 seconds this checks the file's size and, once it passes
# LOG_MAX_MB, copies it to <file>.1 and empties it. Appending keeps
# Firecracker's writes at the new end after a truncate. Output written between
# the copy and the truncate is lost, and the file can overshoot the cap by up
# to 2 seconds of output.
start_serial_log_trimmer() {
    local fc_pid="$1"

    # shellcheck disable=SC2016 # the inner script expands its own $1 to $3
    setsid bash -c '
        max="$1" file="$2" fc_pid="$3"
        while kill -0 "$fc_pid" 2>/dev/null; do
            sleep 2
            if [ "$(stat -c %s "$file" 2>/dev/null || echo 0)" -gt "$max" ]; then
                cp -f "$file" "$file.1" && truncate -s 0 "$file"
            fi
        done
    ' serial-log-trimmer "$((LOG_MAX_MB * 1024 * 1024))" "$SERIAL_LOG" "$fc_pid" \
        </dev/null >/dev/null 2>&1 &
    echo $! > "$SERIAL_TRIMMER_PID"
}

# Stop the log helpers (each runs as its own process group). The writer gets
# a moment to copy the last lines Firecracker wrote before it exited.
stop_log_helpers() {
    local pid_file pid

    sleep 0.2
    for pid_file in "$LOG_WRITER_PID" "$SERIAL_TRIMMER_PID"; do
        pid="$(cat "$pid_file" 2>/dev/null || true)"
        if [[ "$pid" =~ ^[0-9]+$ ]] && grep -qaE 'capped-log-writer|serial-log-trimmer' "/proc/$pid/cmdline" 2>/dev/null; then
            kill -- "-$pid" 2>/dev/null || true
        fi
        rm -f "$pid_file"
    done
}

# Jailer arguments for cgroup v2 limits, or none if the host does not offer the
# memory and cpu controllers.
CGROUP_ARGS=()
CGROUP_STATUS="none"

choose_cgroup_limits() {
    local controllers memory_bytes cpu_quota

    controllers="$(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || true)"
    if [[ " $controllers " != *" memory "* || " $controllers " != *" cpu "* ]]; then
        echo "    Warning: cgroup v2 memory and cpu controllers are not available;"
        echo "             starting without CPU and memory limits."
        return 0
    fi

    memory_bytes=$(( (MEMORY_MB + CGROUP_MEMORY_HEADROOM_MB) * 1024 * 1024 ))
    cpu_quota=$(( (VCPU_COUNT + 1) * 100000 ))
    CGROUP_ARGS=(--cgroup "memory.max=$memory_bytes" --cgroup "cpu.max=$cpu_quota 100000")
    CGROUP_STATUS="memory $((MEMORY_MB + CGROUP_MEMORY_HEADROOM_MB)) MiB, CPU $((VCPU_COUNT + 1)) cores"
}

# The jailer leaves the VM's cgroup and its parent behind; remove them once
# empty. A leftover parent would also break starts without limits: the jailer
# then tries to move Firecracker into it, which fails while it has
# controllers enabled.
remove_cgroup() {
    local _

    if [[ -d "$CGROUP_DIR" ]]; then
        for _ in $(seq 1 20); do
            rmdir "$CGROUP_DIR" 2>/dev/null && break
            sleep 0.05
        done
    fi
    rmdir "$(dirname "$CGROUP_DIR")" 2>/dev/null || true
}

# Kill a Firecracker started by this script, then remove the jail.
remove_jail() {
    local pid

    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if is_jailed_firecracker "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -rf -- "$JAIL_DIR"
}

start_failed() {
    [[ "$START_DONE" -eq 1 ]] && return 0
    if [[ -n "$JAILER_PID" ]]; then
        kill -KILL "$JAILER_PID" 2>/dev/null || true
        { wait "$JAILER_PID"; } 2>/dev/null || true
    fi
    remove_jail
    stop_log_helpers
    remove_cgroup
    local log
    for log in "$JAILER_LOG" "$FC_LOG"; do
        if [[ -s "$log" ]]; then
            echo "--- $log ---" >&2
            tail -n 20 "$log" >&2 || true
        fi
    done
    rm -f "$CONSOLE_IN"
    cleanup_network
}

# Build a fresh jail holding hard links to the kernel and the disk, and a FIFO
# for Firecracker's log.
prepare_jail() {
    rm -rf -- "$JAIL_DIR"
    install -d -m 755 "$CHROOT_BASE/firecracker"
    install -d -m 700 "$JAIL_DIR" "$JAIL_ROOT"

    # The jailed Firecracker needs read/write access to the disk.
    chown "$JAIL_UID:$JAIL_GID" "$ROOTFS"
    chmod 600 "$ROOTFS"

    if ! { ln "$KERNEL" "$JAIL_ROOT$JAILED_KERNEL" \
        && ln "$ROOTFS" "$JAIL_ROOT$JAILED_ROOTFS"; }; then
        error "Could not hard-link VM files into $JAIL_ROOT. $DATA_ROOT must be a single filesystem."
    fi

    mkfifo -m 600 "$JAIL_ROOT$JAILED_LOG"
    chown "$JAIL_UID:$JAIL_GID" "$JAIL_ROOT$JAILED_LOG"
}

start_vm() {
    ! is_running || error "$VM_NAME is already running."
    [[ -f "$ROOTFS" ]] || error "The VM does not exist. Run: sudo $0 create"

    require_firecracker
    install_host_dependencies
    prepare_directories
    ensure_jail_user

    [[ -s "$KERNEL" ]] || download_kernel
    [[ -s "$KERNEL_SHA" ]] || error "Kernel checksum missing: $KERNEL_SHA. Run: sudo $0 update-kernel"

    echo "==> Verifying guest kernel checksum"
    sha256sum --quiet -c "$KERNEL_SHA" || error "Guest kernel does not match $KERNEL_SHA."

    trap start_failed EXIT

    echo "==> Preparing jail in $JAIL_ROOT"
    prepare_jail

    rm -f "$CONSOLE_IN" "$SERIAL_LOG.1"
    mkfifo -m 600 "$CONSOLE_IN"
    install -m 600 /dev/null "$SERIAL_LOG"
    : > "$JAILER_LOG"
    start_capped_log_writer "$JAIL_ROOT$JAILED_LOG" "$FC_LOG" "$LOG_WRITER_PID"

    choose_cgroup_limits
    remove_cgroup

    setup_network

    echo "==> Starting Firecracker through the jailer (user $JAIL_USER)"

    # The jailer copies Firecracker into the chroot, creates /dev/kvm and
    # /dev/net/tun there, puts it in the cgroup $CGROUP_DIR with the limits from
    # choose_cgroup_limits (none if CGROUP_ARGS is empty, in which case no cgroup
    # is created), drops to the jail user and starts Firecracker in a new PID
    # namespace.
    #
    # Serial console wiring (the jailer passes stdio through to Firecracker):
    #   stdin  <- console FIFO, opened read-write so Firecracker always holds a
    #             writer and never sees end-of-file when a console detaches
    #   stdout -> serial log, a regular file opened for appending: writes to it
    #             never block or fail, so no guest output is lost, and the
    #             trimmer can empty it in place
    #   stderr -> jailer log, for startup errors
    # (PUT /serial with serial_out_path would disconnect serial input entirely.)
    # setsid detaches everything from this terminal so the VM keeps running
    # after the script exits.
    setsid "$JAILER" \
        --id "$VM_NAME" \
        --exec-file "$FC" \
        --uid "$JAIL_UID" \
        --gid "$JAIL_GID" \
        --chroot-base-dir "$CHROOT_BASE" \
        --cgroup-version 2 \
        "${CGROUP_ARGS[@]}" \
        --new-pid-ns \
        -- \
        --api-sock "$JAILED_API_SOCK" \
        <>"$CONSOLE_IN" >>"$SERIAL_LOG" 2>>"$JAILER_LOG" &
    JAILER_PID=$!

    local _ pid
    for _ in $(seq 1 200); do
        [[ -S "$API_SOCK" ]] && break
        if [[ -s "$PID_FILE" ]]; then
            pid="$(cat "$PID_FILE")"
            kill -0 "$pid" 2>/dev/null || error "Firecracker exited during startup."
        elif ! kill -0 "$JAILER_PID" 2>/dev/null && [[ ! -s "$PID_FILE" ]]; then
            error "The jailer exited before starting Firecracker."
        fi
        sleep 0.05
    done
    [[ -S "$API_SOCK" ]] || error "Firecracker API socket did not appear."
    is_running || error "Firecracker is not running from the jail."

    start_serial_log_trimmer "$(cat "$PID_FILE")"

    # Firecracker adds root=/dev/vda rw (root drive) and pci=off itself.
    local boot_args="console=ttyS0 reboot=k panic=1"
    boot_args+=" ip=$GUEST_IP::$HOST_IP:$NETMASK:$VM_NAME:eth0:off"

    # Paths below are inside the chroot. The log goes through a FIFO to its own
    # capped writer, which keeps Firecracker's messages out of the serial log.
    api_put /logger "{\"log_path\": \"$JAILED_LOG\", \"level\": \"Warning\"}"
    api_put /machine-config "{
        \"vcpu_count\": $VCPU_COUNT,
        \"mem_size_mib\": $MEMORY_MB,
        \"smt\": false,
        \"huge_pages\": \"Transparent\"
    }"
    api_put /boot-source "{
        \"kernel_image_path\": \"$JAILED_KERNEL\",
        \"boot_args\": \"$boot_args\"
    }"
    api_put /drives/rootfs "{
        \"drive_id\": \"rootfs\",
        \"path_on_host\": \"$JAILED_ROOTFS\",
        \"is_root_device\": true,
        \"is_read_only\": false,
        \"io_engine\": \"Sync\",
        \"discard\": true
    }"
    api_put /network-interfaces/eth0 "{
        \"iface_id\": \"eth0\",
        \"guest_mac\": \"$GUEST_MAC\",
        \"host_dev_name\": \"$TAP_DEV\"
    }"
    api_put /actions '{"action_type": "InstanceStart"}'

    START_DONE=1
    trap - EXIT

    echo
    echo "============================================================"
    echo " Debian VM started"
    echo "============================================================"
    echo
    echo "Guest IP   : $GUEST_IP"
    echo "Jail       : $JAIL_ROOT (user $JAIL_USER, PID $(cat "$PID_FILE"))"
    echo "Limits     : $CGROUP_STATUS"
    echo "Console    : sudo $0 console"
    echo "Serial log : $SERIAL_LOG"
    echo "VMM log    : $FC_LOG"
    echo
}

cleanup_runtime() {
    remove_jail
    stop_log_helpers
    remove_cgroup
    rm -f "$CONSOLE_IN"
    cleanup_network
}

stop_vm() {
    local pid _

    if ! pid="$(vm_pid)"; then
        echo "$VM_NAME is not running."
        cleanup_runtime
        return 0
    fi

    echo "==> Requesting guest shutdown"

    # Older Firecracker releases reject SendCtrlAltDel on aarch64.
    if api_put /actions '{"action_type": "SendCtrlAltDel"}' >/dev/null 2>&1; then
        for _ in $(seq 1 300); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
    else
        echo "    Graceful shutdown is not available; stopping Firecracker"
    fi

    if kill -0 "$pid" 2>/dev/null; then
        echo "    Guest did not shut down in time; terminating Firecracker"
        kill -TERM "$pid" 2>/dev/null || true
        for _ in $(seq 1 30); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
        kill -KILL "$pid" 2>/dev/null || true
    fi

    cleanup_runtime

    echo "    $VM_NAME stopped. Disk kept at $ROOTFS"
}

status_vm() {
    local pid

    echo
    echo "VM         : $VM_NAME"
    if pid="$(vm_pid)"; then
        echo "Status     : running (PID $pid, user $(ps -o user= -p "$pid" | tr -d ' '))"
        echo "Jail       : $JAIL_ROOT"
    else
        echo "Status     : stopped"
    fi
    echo "vCPUs      : $VCPU_COUNT"
    echo "Memory     : ${MEMORY_MB} MiB"
    echo "Guest IP   : $GUEST_IP"
    if [[ -f "$ROOTFS" ]]; then
        echo "Disk       : $ROOTFS ($(du -h "$ROOTFS" | awk '{print $1}') used of ${ROOTFS_SIZE_GB}G sparse)"
    else
        echo "Disk       : not created"
    fi
    if [[ -s "$KERNEL" ]]; then
        echo "Kernel     : $KERNEL ($(basename "$(cat "$KERNEL_REF" 2>/dev/null || echo unknown)"))"
    fi
    if [[ -x "$FC" ]]; then
        echo "Firecracker: $("$FC" --version 2>/dev/null | head -n1)"
    fi
    echo "Serial log : $SERIAL_LOG"
    echo
}

console_vm() {
    local old_tty tail_pid

    is_running || error "$VM_NAME is not running."
    [[ -p "$CONSOLE_IN" ]] || error "Console pipe $CONSOLE_IN not found. Restart the VM."
    [[ -t 0 ]] || error "The console needs an interactive terminal."

    echo "==> Attached to the $VM_NAME serial console. Press Ctrl+] to detach."
    echo "    (Press Enter if no prompt appears.)"

    old_tty="$(stty -g)"

    tail -n 40 -F "$SERIAL_LOG" 2>/dev/null &
    tail_pid=$!

    # shellcheck disable=SC2329 # invoked through the EXIT trap
    restore_console() {
        kill "$tail_pid" 2>/dev/null || true
        stty "$old_tty" 2>/dev/null || true
        echo
        echo "==> Detached from console"
    }
    trap restore_console EXIT
    trap 'exit 0' INT TERM

    # Raw mode passes every key, including Ctrl+C, to the guest. Signals stay on
    # with Ctrl+] as the interrupt key so it detaches.
    stty raw -echo isig intr '^]' quit undef susp undef

    cat > "$CONSOLE_IN" || true
}

update_kernel() {
    install_host_dependencies
    prepare_directories
    download_kernel update
    if is_running; then
        echo "    $VM_NAME is running; the new kernel is used from the next start."
    fi
}

destroy_vm() {
    local answer mnt

    echo
    echo "This permanently deletes $INSTANCE_DIR"
    echo "and every file inside the Debian VM, and removes the system user $JAIL_USER."
    echo "The shared kernel in $BASE_DIR is kept."
    echo
    read -r -p "Type DELETE to continue: " answer || true

    if [[ "$answer" != "DELETE" ]]; then
        echo "Aborted."
        exit 1
    fi

    stop_vm

    while read -r mnt; do
        [[ -n "$mnt" ]] || continue
        umount -R "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
    done < <(findmnt -rn -o TARGET | grep -E "^${INSTANCE_DIR}(/|$)" | sort -r)

    rm -rf -- "$INSTANCE_DIR"

    if id "$JAIL_USER" >/dev/null 2>&1; then
        userdel "$JAIL_USER" 2>/dev/null || true
        if getent group "$JAIL_USER" >/dev/null 2>&1; then
            groupdel "$JAIL_USER" 2>/dev/null || true
        fi
    fi

    echo "    $VM_NAME destroyed."
}

case "$COMMAND" in
    create)        create_vm ;;
    start)         start_vm ;;
    stop)          stop_vm ;;
    restart)       stop_vm; start_vm ;;
    status)        status_vm ;;
    console)       console_vm ;;
    update-kernel) update_kernel ;;
    destroy)       destroy_vm ;;
esac
