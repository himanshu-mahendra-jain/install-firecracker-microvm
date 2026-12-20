#!/bin/bash
set -euo pipefail

# ============================================================
# Firecracker Debian VM demo
#
# Manages one persistent Debian VM that runs under Firecracker
# and its jailer: a sparse ext4 root disk built with debootstrap,
# a guest kernel from Firecracker's CI builds, a TAP interface
# with NAT, and a serial console. It uses the binaries that
# install-firecracker.sh installs. Run it with --help for the
# commands; README.md describes each part.
#
# Optional environment variables, read by create unless noted:
#   DEBIAN_RELEASE      suite or codename to install (default: stable)
#   DEBIAN_MIRROR       Debian mirror
#                       (default: https://deb.debian.org/debian)
#   ROOTFS_SIZE_GB      size of the sparse disk in GiB (default: 10)
#   GUEST_USER          console user, also its password (default: debian)
#   GUEST_TIMEZONE      guest time zone (default: Etc/UTC)
#   GUEST_DNS           guest name servers, as IPv4 addresses
#                       (default: "1.1.1.1 8.8.8.8")
#   GUEST_SETUP_SCRIPT  a script that create runs as its last step, as root
#                       on this host in a chroot of the new disk
#   VCPU_COUNT          vCPUs, read by start (default: 2)
#   MEMORY_MB           memory in MiB, read by start (default: 2048)
# ============================================================

# ------------------------------------------------------------
# Configuration
# ------------------------------------------------------------

VM_NAME="debian"

DEBIAN_RELEASE="${DEBIAN_RELEASE:-stable}"
# create asks these mirrors which release a suite name stands for and which
# suites the release has, and nothing signs those answers. Over https nobody
# between this host and the mirror can change them, to make create install an
# older release or leave out the security suite.
DEBIAN_MIRROR="${DEBIAN_MIRROR:-https://deb.debian.org/debian}"
DEBIAN_SECURITY_MIRROR="https://security.debian.org/debian-security"
ROOTFS_SIZE_GB="${ROOTFS_SIZE_GB:-10}"
GUEST_USER="${GUEST_USER:-debian}"
GUEST_TIMEZONE="${GUEST_TIMEZONE:-Etc/UTC}"
GUEST_DNS="${GUEST_DNS:-1.1.1.1 8.8.8.8}"
GUEST_SETUP_SCRIPT="${GUEST_SETUP_SCRIPT:-}"
VCPU_COUNT="${VCPU_COUNT:-2}"
MEMORY_MB="${MEMORY_MB:-2048}"

# The guest gets its address from the kernel command line at each start, so a
# change to these addresses takes effect at the next start and the disk does
# not have to be rebuilt.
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
SERIAL_TRIMMER_PID="$RUNTIME_DIR/serial-trimmer.pid"
LOG_WRITER_PID="$RUNTIME_DIR/log-writer.pid"

# start saves a copy of this script here, and the cleanup that runs when
# Firecracker ends without "stop" is run from the copy. Only root can enter
# the runtime directory, so that cleanup runs the code that started the VM,
# whatever has happened since to the file the script was started from.
SCRIPT_AT_START="$RUNTIME_DIR/demo-at-start.sh"

# start turns on IPv4 forwarding for a host interface and writes the value
# that the interface had before to this file, as an "<interface> <value>"
# line, so that stop can put the value back. The file is in /run because a
# reboot empties /run and resets the switches together, so a value from
# before a reboot is never written back after it.
FORWARDING_SAVED="/run/firecracker-demo-$VM_NAME.forwarding"

# The guest can write to the serial log and to Firecracker's log without
# limit, so each is capped at LOG_MAX_MB, with one earlier copy kept as
# <name>.1. Each log therefore uses at most twice that size.
LOG_MAX_MB=16

# Guest traffic to these networks is dropped. 169.254.0.0/16 covers cloud
# metadata services (e.g. 169.254.169.254), which can hand out host credentials.
# Add private ranges such as 192.168.0.0/16, separated by spaces, to keep the
# guest off your LAN. An empty value blocks nothing.
GUEST_BLOCKED_NETS="169.254.0.0/16"

# The jailer puts Firecracker in a cgroup v2 group with two limits. The
# memory limit is the guest's memory plus this headroom, which is for
# Firecracker itself and for the host's cache of the disk image. The CPU limit
# is one CPU more than the guest has vCPUs.
CGROUP_MEMORY_HEADROOM_MB=256
CGROUP_DIR="/sys/fs/cgroup/firecracker/$VM_NAME"

# Firecracker runs chrooted in JAIL_ROOT as the unprivileged user JAIL_USER,
# in its own PID namespace. start builds the jail and stop removes it. The
# kernel and the disk are hard-linked into the jail, so they must be on the
# same filesystem as CHROOT_BASE.
JAIL_USER="fc-$VM_NAME"
CHROOT_BASE="$DATA_ROOT/jailer"
JAIL_DIR="$CHROOT_BASE/firecracker/$VM_NAME"
JAIL_ROOT="$JAIL_DIR/root"

# The JAILED_ paths are what Firecracker sees inside the chroot. API_SOCK and
# PID_FILE are two files of the jail as the host sees them.
JAILED_KERNEL="/vmlinux"
JAILED_ROOTFS="/rootfs.ext4"
JAILED_LOG="/firecracker.log"
JAILED_API_SOCK="/firecracker.socket"
API_SOCK="$JAIL_ROOT$JAILED_API_SOCK"
PID_FILE="$JAIL_ROOT/firecracker.pid"

CI_BUCKET="https://s3.amazonaws.com/spec.ccfc.min"

# The small lookups use these limits. curl puts no limit of its own on a
# transfer, so a server that accepts the connection and then sends nothing
# would keep the command waiting for good, and a server that does not answer
# at all keeps each attempt waiting for about two minutes.
CURL_LOOKUP=(curl -fsSL --connect-timeout 20 --max-time 30 --retry 2 --retry-delay 2)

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

# A signal ends the script through exit, so that the EXIT trap of the command
# in progress cleans up and the exit status names the signal.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 141' PIPE
trap 'exit 143' TERM

# The cleanup functions call this first. Every one of their steps must run
# even when an earlier one fails: after a hangup even echo fails, because the
# terminal it writes to is gone, and under set -e that failure would end the
# cleanup early. A second signal must not end it either, and one often
# follows, as when sudo closes its terminal after passing on a hangup.
begin_cleanup() {
    set +e
    trap '' HUP INT PIPE TERM
}

usage() {
    cat <<EOF
Persistent Debian VM on Firecracker

Usage: sudo $0 <command>

  create          download the guest kernel and build the Debian disk
  start           boot the VM in the background
  console         attach to the serial console (Ctrl+] detaches)
  stop            shut the VM down, by force if the guest does not react
  restart         stop, then start
  status          show the VM's state and settings
  update-kernel   replace the guest kernel with the newest Firecracker CI build
  destroy         stop the VM and delete its disk

The VM's disk survives stop and start. Only "destroy" deletes it.
EOF
}

COMMAND="${1:-}"

case "$COMMAND" in
    create|start|stop|restart|status|console|update-kernel|destroy) ;;
    # The usage text leaves this command out, because the demo runs it itself,
    # with the PID of a Firecracker that has ended. cleanup_after_exit has the
    # details.
    cleanup-after-exit)
        [[ "${2:-}" =~ ^[0-9]+$ ]] || { usage >&2; exit 1; }
        ;;
    -h|--help|help) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
esac

# ------------------------------------------------------------
# Root privileges
# ------------------------------------------------------------

# The script runs itself again by this path through sudo below, and start
# copies the file at this path to SCRIPT_AT_START. The path is empty when
# bash reads the script from a pipe, because BASH_SOURCE is empty then. $0 is
# the name of the shell in that case, and a file of that name in the current
# directory would be run as root in place of the script.
SCRIPT_PATH="$(realpath "${BASH_SOURCE[0]:-}" 2>/dev/null || true)"

if [[ "$EUID" -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 \
        || error "This script requires root privileges. Run it as root or install sudo."

    [[ -f "$SCRIPT_PATH" ]] \
        || error "Cannot re-run through sudo when the script is piped. Save it to a file first."

    exec sudo --preserve-env=DEBIAN_RELEASE,DEBIAN_MIRROR,ROOTFS_SIZE_GB,GUEST_USER,GUEST_TIMEZONE,GUEST_DNS,GUEST_SETUP_SCRIPT,VCPU_COUNT,MEMORY_MB \
        -- bash "$SCRIPT_PATH" "$@"
fi

# ip, nft, debootstrap, mkfs.ext4, useradd and chroot are in the sbin
# directories, which root's PATH lacks after a plain `su` on Debian.
PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"

# ------------------------------------------------------------
# One command at a time
# ------------------------------------------------------------

# Two commands that change the VM at the same time would build, start and
# remove the same files and devices, and the cleanup of one would undo the
# work of the other. status and console change nothing, so they take no lock
# and stay usable while another command runs.
#
# A process that inherits descriptor 9 keeps the lock for as long as it runs.
# Everything that outlives a command (the jailer and the log helpers) or can
# start a service (apt-get, debootstrap and commands in the guest chroot) is
# therefore started with 9>&-.
LOCK_FILE="/run/firecracker-demo-$VM_NAME.lock"

case "$COMMAND" in
    status|console) ;;
    cleanup-after-exit)
        # This command runs in the background with nobody to try it again, so
        # it waits for the command that has the lock. The wait is limited so
        # that a lock which is never released does not keep it for good.
        exec 9>"$LOCK_FILE"
        flock -w 600 9 || exit 0
        ;;
    *)
        exec 9>"$LOCK_FILE"
        flock -n 9 || error "Another command of this demo is running for the VM. Try again when it has finished."
        ;;
esac

# ------------------------------------------------------------
# Configuration checks
#
# Each command checks only the settings it reads. A value that is wrong for
# "create" must not stop a command that does not use it, such as "stop".
# ------------------------------------------------------------

check_create_settings() {
    local octet ipv4

    [[ "$ROOTFS_SIZE_GB" =~ ^[1-9][0-9]*$ ]] || error "ROOTFS_SIZE_GB must be a positive integer."
    [[ "$GUEST_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || error "GUEST_USER '$GUEST_USER' is not a valid user name."
    [[ "$GUEST_TIMEZONE" =~ ^[A-Za-z0-9_+/-]+$ ]] || error "GUEST_TIMEZONE '$GUEST_TIMEZONE' is not a valid time zone name."
    [[ "$DEBIAN_RELEASE" =~ ^[a-z0-9-]+$ ]] || error "DEBIAN_RELEASE '$DEBIAN_RELEASE' is not a valid suite name."

    # create writes DEBIAN_MIRROR into the guest's APT sources, where white
    # space in it would start another address or another line.
    [[ "$DEBIAN_MIRROR" =~ ^https?://[^[:space:]]+$ ]] \
        || error "DEBIAN_MIRROR must be an http or https address without spaces."

    # create splits GUEST_DNS on spaces and writes each word to the guest's
    # resolv.conf as a name server. Each word must be an IPv4 address with
    # four numbers from 0 to 255. That keeps out file name patterns, which
    # the shell would expand, and host names, which resolv.conf does not
    # accept. It also keeps out IPv6 addresses, because the guest has an IPv4
    # address only and cannot reach a name server over IPv6. A number with a
    # leading zero is refused because the guest's resolver reads it as octal.
    octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    ipv4="$octet(\.$octet){3}"
    [[ "$GUEST_DNS" =~ ^$ipv4(\ +$ipv4)*$ ]] \
        || error "GUEST_DNS must be a list of IPv4 addresses separated by spaces."

    if [[ -n "$GUEST_SETUP_SCRIPT" ]]; then
        GUEST_SETUP_SCRIPT="$(realpath "$GUEST_SETUP_SCRIPT" 2>/dev/null || true)"
        [[ -f "$GUEST_SETUP_SCRIPT" && -r "$GUEST_SETUP_SCRIPT" ]] \
            || error "GUEST_SETUP_SCRIPT is not a readable file."
    fi
}

check_start_settings() {
    [[ "$VCPU_COUNT" =~ ^[1-9][0-9]*$ ]] || error "VCPU_COUNT must be a positive integer."
    [[ "$MEMORY_MB" =~ ^[1-9][0-9]*$ ]] || error "MEMORY_MB must be a positive integer."
    (( MEMORY_MB % 2 == 0 )) || error "MEMORY_MB must be a multiple of 2 (transparent huge pages use 2 MiB pages)."
}

case "$COMMAND" in
    create)        check_create_settings ;;
    start|restart) check_start_settings ;;
esac

# ------------------------------------------------------------
# Host checks and dependencies
# ------------------------------------------------------------

case "$(uname -m)" in
    # KERNEL_FORMAT is the start of what `file` prints for a guest kernel of
    # this architecture. Firecracker's CI publishes an ELF vmlinux for x86_64
    # and an ARM64 boot Image for aarch64, which it also names vmlinux-*.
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
    apt-get update 9>&-
    apt-get install -y --no-install-recommends "${missing[@]}" 9>&-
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
    # The directories get the layout and modes that install-firecracker.sh
    # gives them. A directory that exists keeps its mode, so the demo does not
    # undo a change that the administrator made.
    [[ -d "$DATA_ROOT" ]] || install -d -m 755 "$DATA_ROOT"
    [[ -d "$BASE_DIR" ]] || install -d -m 755 "$BASE_DIR"
    [[ -d "$DATA_ROOT/instances" ]] || install -d -m 700 "$DATA_ROOT/instances"
    [[ -d "$CHROOT_BASE" ]] || install -d -m 700 "$CHROOT_BASE"
    install -d -m 700 "$INSTANCE_DIR" "$RUNTIME_DIR"
}

# Succeeds when the account JAIL_USER is set up as ensure_jail_user sets it
# up: its home directory is /nonexistent, its shell is nologin and its group
# has its own name. An account of that name that is set up differently was
# made by someone else, for another purpose. The demo keeps no record of the
# account it created, so that an account from any earlier start is still
# recognized.
is_demo_jail_user() {
    local entry home shell

    entry="$(getent passwd "$JAIL_USER")" || return 1
    IFS=: read -r _ _ _ _ _ home shell <<< "$entry"
    [[ "$home" == "/nonexistent" && "$shell" == "/usr/sbin/nologin" \
        && "$(id -gn "$JAIL_USER" 2>/dev/null)" == "$JAIL_USER" ]]
}

# The jailed Firecracker runs as this system user. The user has no home
# directory and no login shell, because nothing ever logs in as it. An
# account of that name which the demo did not create stops the script: the
# jail is only a boundary when nothing else runs as its user, and Firecracker
# would run with that account's rights and own the VM's disk.
ensure_jail_user() {
    if ! id "$JAIL_USER" >/dev/null 2>&1; then
        echo "==> Creating system user $JAIL_USER for the jailed Firecracker"
        useradd --system --user-group --no-create-home \
            --home-dir /nonexistent --shell /usr/sbin/nologin "$JAIL_USER" \
            || error "Could not create the system user $JAIL_USER."
    elif ! is_demo_jail_user; then
        error "The account $JAIL_USER exists, but it is not set up like the system account that this demo creates, which has the home /nonexistent, the shell /usr/sbin/nologin and the group $JAIL_USER. The demo runs Firecracker as a user of that name, so remove or rename the account, or change VM_NAME at the top of the script."
    fi
    JAIL_UID="$(id -u "$JAIL_USER")"
    JAIL_GID="$(id -g "$JAIL_USER")"
}

# ------------------------------------------------------------
# Running state
# ------------------------------------------------------------

# Succeeds when the process with PID $1 is this VM's jailed Firecracker. The
# jailer starts Firecracker from inside the jail, so the host sees a command
# line that begins with "/firecracker", and the jailer always passes --id as
# the first argument.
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
    local path="$1" body="$2" response status="" curl_failed=0

    # curl prints the HTTP status on a line of its own after Firecracker's
    # answer, and the request counts as failed unless that status is 2xx.
    # curl's --fail is not used, because it drops the fault message that
    # Firecracker sends with an error. --fail-with-body keeps the message,
    # but curl releases before 7.76, such as the one in Debian 11, lack it.
    response="$(curl --silent --show-error --write-out '\n%{http_code}' \
        --connect-timeout 5 --max-time 15 \
        --unix-socket "$API_SOCK" \
        -X PUT -H 'Content-Type: application/json' \
        -d "$body" \
        "http://localhost$path" 2>&1)" || curl_failed=1

    if [[ "${response##*$'\n'}" =~ ^[0-9]{3}$ ]]; then
        status="${response##*$'\n'}"
        response="${response%$'\n'*}"
    fi
    [[ "$curl_failed" -eq 0 && "$status" == 2?? ]] && return 0

    # curl reports the status 000 when it got no answer at all, and its own
    # error message then says more than that number.
    [[ "$status" != "000" ]] || status=""
    echo "Firecracker API PUT $path failed${status:+ (HTTP $status)}: ${response:-no response}" >&2
    # A Firecracker release that lacks one of the demo's settings, such as
    # transparent huge pages or drive discard, rejects the request with a
    # fault message. The installer replaces such a release with the latest
    # one.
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

# Prints the path of interface $1's IPv4 forwarding switch. The switches are
# read and written through /proc because sysctl comes from procps, which
# minimal Debian installs lack.
forwarding_switch() {
    echo "/proc/sys/net/ipv4/conf/$1/forwarding"
}

cleanup_network() {
    local iface value failed=0

    nft delete table inet "$NFT_TABLE" 2>/dev/null || true

    # Deleting the TAP device also removes its forwarding switch.
    if ip link show "$TAP_DEV" >/dev/null 2>&1; then
        ip link delete "$TAP_DEV" 2>/dev/null || true
    fi

    if [[ -f "$FORWARDING_SAVED" ]]; then
        while read -r iface value; do
            # An interface that is gone took its switch with it.
            [[ -n "$iface" && -e "$(forwarding_switch "$iface")" ]] || continue

            if ! echo "$value" 2>/dev/null > "$(forwarding_switch "$iface")"; then
                echo "    Warning: could not set IPv4 forwarding on $iface back to '$value'." >&2
                failed=1
            fi
        done < "$FORWARDING_SAVED"

        # The file is kept when a value could not be written back, so that
        # the next start or stop still finds the host's own value in it.
        if [[ "$failed" -eq 0 ]]; then
            rm -f "$FORWARDING_SAVED"
        fi
    fi

    # Versions of this demo that turned on the host-wide net.ipv4.ip_forward
    # saved the switch's value in this file. It is put back here for a VM
    # that such a version started.
    if [[ -f "$RUNTIME_DIR/ip_forward.saved" ]]; then
        cat "$RUNTIME_DIR/ip_forward.saved" > /proc/sys/net/ipv4/ip_forward || true
        rm -f "$RUNTIME_DIR/ip_forward.saved"
    fi
}

setup_network() {
    local iface routes route net blocked_rules=""

    echo "==> Setting up network"

    cleanup_network

    iface="$(host_default_iface)"
    [[ -n "$iface" ]] || error "Could not determine the host's default network interface."

    # A route that the host already has inside the guest network means that
    # those addresses are in use, by the LAN or a VPN for example, and the
    # same network on the TAP device would cut the host off from them.
    # cleanup_network has run by this point, so a route on a TAP device that
    # an earlier start left behind is not counted.
    routes="$(ip -4 route show root "$HOST_IP/$PREFIX_LEN")" \
        || error "Could not read this host's routes to see whether the guest network is free."
    read -r route <<< "$routes" || true
    [[ -z "$route" ]] \
        || error "This host already has a route inside the guest network $HOST_IP/$PREFIX_LEN ($route). Change HOST_IP and GUEST_IP at the top of the script."

    # A wider route that contains the guest network does not stop the VM: the
    # TAP device's route is the more specific one and wins for the guest
    # network's addresses only.
    routes="$(ip -4 route show match "$HOST_IP/$PREFIX_LEN" | grep -v '^default ' || true)"
    read -r route <<< "$routes" || true
    if [[ -n "$route" ]]; then
        echo "    Note: this host has the route '$route'. While the VM runs, the addresses in $HOST_IP/$PREFIX_LEN lead to the VM instead."
    fi

    # The TAP device belongs to the jail user, because Firecracker opens it
    # after the jailer has switched to that user.
    ip tuntap add dev "$TAP_DEV" mode tap user "$JAIL_UID" group "$JAIL_GID"
    ip addr add "$HOST_IP/$PREFIX_LEN" dev "$TAP_DEV"
    ip link set dev "$TAP_DEV" up

    # IPv4 forwarding is a setting of the interface that a packet arrives on,
    # so it is turned on for the TAP device and the outbound interface and
    # nowhere else. The host-wide net.ipv4.ip_forward stays as it is: writing
    # it sets the switch of every interface, and writing it back does not
    # return those switches to the values they had.
    #
    # The outbound interface's value is saved so that stop can restore it. A
    # line that is already in the file comes from a run whose value could not
    # be written back, and has the host's own value, so it is kept.
    if ! awk -v iface="$iface" '$1 == iface { found = 1 } END { exit !found }' "$FORWARDING_SAVED" 2>/dev/null; then
        echo "$iface $(cat "$(forwarding_switch "$iface")")" >> "$FORWARDING_SAVED"
    fi
    echo 1 > "$(forwarding_switch "$TAP_DEV")"
    echo 1 > "$(forwarding_switch "$iface")"

    # Both filter chains accept by default and match only the TAP device, so
    # the host's other traffic, such as that of containers and other VMs,
    # passes untouched.
    #   input:   the guest may answer the host, but cannot open connections to
    #            the host itself, such as to its SSH server
    #   forward: the guest may reach the internet, except GUEST_BLOCKED_NETS,
    #            and replies come back in. Everything else to or from the
    #            guest is dropped.
    # Each blocked network gets a rule of its own, because nft rejects the
    # empty set that one rule for all of them would hold when
    # GUEST_BLOCKED_NETS is empty.
    for net in $GUEST_BLOCKED_NETS; do
        blocked_rules+="iifname \"$TAP_DEV\" ip daddr $net counter drop; "
    done

    nft -f - <<EOF
table inet $NFT_TABLE {
    chain input {
        type filter hook input priority filter; policy accept;
        iifname "$TAP_DEV" ct state established,related accept
        iifname "$TAP_DEV" counter drop
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        $blocked_rules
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
# The demo uses the newest kernel from Firecracker's CI builds, which is
# where Firecracker's getting-started guide takes its kernel from. The
# bucket publishes no checksums, so the demo records the kernel's SHA-256
# when it downloads the kernel and checks it before each start.
# ------------------------------------------------------------

# Stops the script when the bucket listing $1 is marked as truncated. The
# bucket puts at most 1000 entries in one answer, in the order of their
# names, and marks an answer that leaves entries out. The newest build and
# the newest kernel have the last names, so they are what a truncated answer
# leaves out, and the last entry in it would pass for the newest.
require_complete_listing() {
    [[ "$1" != *"<IsTruncated>true</IsTruncated>"* ]] \
        || error "Firecracker's CI bucket did not list all of its builds in one answer, so the newest guest kernel cannot be told from an older one."
}

latest_kernel_key() {
    local listing prefix key

    listing="$("${CURL_LOOKUP[@]}" --proto '=https' "$CI_BUCKET?list-type=2&prefix=firecracker-ci/&delimiter=/")" || true
    require_complete_listing "$listing"
    prefix="$(grep -oP '(?<=<Prefix>)firecracker-ci/[0-9]{8}-[^/]+/(?=</Prefix>)' <<< "$listing" \
        | sort | tail -n1)" || true
    [[ -n "$prefix" ]] || error "Could not find the latest Firecracker CI build."

    listing="$("${CURL_LOOKUP[@]}" --proto '=https' "$CI_BUCKET?list-type=2&prefix=${prefix}${ARCH}/vmlinux-")" || true
    require_complete_listing "$listing"
    key="$(grep -oP "(?<=<Key>)${prefix}${ARCH}/vmlinux-[0-9]+\.[0-9]+\.[0-9]+(?=</Key>)" <<< "$listing" \
        | sort -V | tail -n1)" || true
    [[ -n "$key" ]] || error "Could not find a guest kernel in $prefix."

    echo "$key"
}

# The file that download_kernel is downloading to. The EXIT trap removes it
# when the script ends before the download has become the kernel, as after a
# hangup or Ctrl+C. Without that, each interrupted download would leave tens
# of megabytes in the base directory.
KERNEL_PARTIAL=""

remove_partial_kernel() {
    [[ -n "$KERNEL_PARTIAL" ]] || return 0
    rm -f "$KERNEL_PARTIAL"
    KERNEL_PARTIAL=""
}

download_kernel() {
    local mode="${1:-}" key info

    if [[ -s "$KERNEL" && "$mode" != "update" ]]; then
        echo "==> Guest kernel already present: $(basename "$(cat "$KERNEL_REF" 2>/dev/null || echo unknown)")"
        return 0
    fi

    echo "==> Finding the newest Firecracker CI guest kernel"
    key="$(latest_kernel_key)"
    echo "    $key"

    if [[ -s "$KERNEL" && "$(cat "$KERNEL_REF" 2>/dev/null || true)" == "$key" ]]; then
        if sha256sum --status -c "$KERNEL_SHA" 2>/dev/null; then
            echo "    Already installed"
            return 0
        fi
        # start refuses a kernel that fails this check, so the copy is
        # replaced even though it is named as the newest build.
        echo "    The installed copy does not match its recorded checksum; downloading it again"
    fi

    # No other EXIT trap is set while the kernel downloads: create and start
    # set theirs after this function has returned.
    KERNEL_PARTIAL="$(mktemp "$BASE_DIR/.vmlinux.XXXXXX")"
    trap remove_partial_kernel EXIT

    # The download has no overall time limit, because the speed of the
    # connection is unknown. curl gives up on a transfer that stays under
    # 1 KiB/s for 30 seconds instead.
    curl -fL --proto '=https' --connect-timeout 20 --retry 5 --retry-delay 2 --retry-all-errors \
        --speed-limit 1024 --speed-time 30 --progress-bar \
        -o "$KERNEL_PARTIAL" "$CI_BUCKET/$key" \
        || error "Kernel download failed."

    info="$(file -b "$KERNEL_PARTIAL")"
    [[ "$info" == "$KERNEL_FORMAT"* ]] \
        || error "Downloaded kernel is not a $ARCH kernel image: $info"

    chmod 644 "$KERNEL_PARTIAL"
    mv -f "$KERNEL_PARTIAL" "$KERNEL"
    KERNEL_PARTIAL=""
    trap - EXIT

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

    begin_cleanup

    # The build binds the host's /dev into the image. Until that bind has been
    # made a slave, an unmount inside it is repeated on the host, where it
    # would take away /dev/pts and the other file systems under /dev. Making
    # the whole tree private first keeps every unmount inside the build
    # directory, whichever step of the build was interrupted.
    mount --make-rprivate "$BUILD_DIR" 2>/dev/null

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
        "$@" 9>&-
}

# Succeeds when mirror $1 has suite $2, and fails when the mirror answers
# that it has no such suite. Every other outcome stops the script. A mirror
# that did not answer, or answered with an error, must not count as one
# without the suite: the guest would be built without its security updates,
# and nothing would say so.
suite_exists() {
    local url="$1/dists/$2/Release" status

    status="$("${CURL_LOOKUP[@]}" -o /dev/null -w '%{http_code}' "$url" 2>/dev/null)" || true
    case "$status" in
        200) return 0 ;;
        404) return 1 ;;
        000) error "Could not reach $url to see whether the mirror has the suite $2." ;;
        *)   error "$url answered with HTTP status $status, so it is unknown whether the mirror has the suite $2." ;;
    esac
}

create_rootfs() {
    local codename keyring suites dns rc=0

    # awk reads the file to its end and prints the first match. An awk that
    # exits at the match closes the pipe while curl is still writing, and curl
    # then prints "Failure writing output to destination".
    echo "==> Resolving Debian release '$DEBIAN_RELEASE'"
    codename="$("${CURL_LOOKUP[@]}" "$DEBIAN_MIRROR/dists/$DEBIAN_RELEASE/Release" \
        | awk '/^Codename:/ && !found { print $2; found = 1 }')" || true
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

    # The mount is made private so that what the build mounts inside it stays
    # out of other mount namespaces. The image's mount is copied into the
    # private namespaces of services such as systemd-udevd. A copy that has
    # /dev mounted inside it survives the unmount at the end of the build, and
    # e2fsck would then check a file system that the kernel still has mounted.
    mount --make-private "$BUILD_DIR"

    # debootstrap adds ca-certificates by itself only when its own mirror is
    # https. APT in the image also reads the security suite, whose mirror is
    # https whatever DEBIAN_MIRROR is, and cannot verify that server without
    # the certificates.
    echo "==> Running debootstrap ($codename, minbase)"
    debootstrap --variant=minbase --include=ca-certificates --arch="$(dpkg --print-architecture)" \
        "$codename" "$BUILD_DIR" "$DEBIAN_MIRROR" 9>&-

    mount --rbind /dev "$BUILD_DIR/dev"
    mount --make-rslave "$BUILD_DIR/dev"
    mount -t proc proc "$BUILD_DIR/proc"
    mount -t sysfs sysfs "$BUILD_DIR/sys"

    # apt needs a resolver during the build, and the host's own is known to
    # work from here. GUEST_DNS replaces it at the end.
    rm -f "$BUILD_DIR/etc/resolv.conf"
    cp -L /etc/resolv.conf "$BUILD_DIR/etc/resolv.conf"

    # A policy-rc.d that exits with 101 tells package scripts not to start
    # services. A service started from the chroot would run on the host.
    printf '#!/bin/sh\nexit 101\n' > "$BUILD_DIR/usr/sbin/policy-rc.d"
    chmod 755 "$BUILD_DIR/usr/sbin/policy-rc.d"

    # APT sends an https mirror several requests at once, and a download of
    # many packages then stops for about 30 seconds partway through. With one
    # request at a time it does not stop. The file stays in the guest, whose
    # own APT reads the same https mirrors.
    cat > "$BUILD_DIR/etc/apt/apt.conf.d/99-https-one-request-at-a-time" <<'EOF'
// APT sends an https mirror several requests at once, and a download of many
// packages then stops for about 30 seconds partway through. With one request
// at a time it does not stop. Delete this file to get APT's default back.
Acquire::https::Pipeline-Depth "0";
EOF

    echo "==> Configuring APT sources"
    keyring="/usr/share/keyrings/debian-archive-keyring.pgp"
    [[ -e "$BUILD_DIR$keyring" ]] || keyring="/usr/share/keyrings/debian-archive-keyring.gpg"

    # Debian's unstable release, sid, has no updates suite and no security
    # suite. Every other release has a security suite, so a mirror's answer
    # that it has none stops create: the guest would never get a security
    # update, and nothing in it would say so. An updates suite that is
    # missing only costs the fixes between two point releases, so it is left
    # out with a note.
    suites="$codename"
    if [[ "$codename" == "sid" ]]; then
        echo "    sid has no updates suite and no security suite, so APT is set up without them."
    else
        if suite_exists "$DEBIAN_MIRROR" "$codename-updates"; then
            suites+=" $codename-updates"
        else
            echo "    Note: $DEBIAN_MIRROR has no suite $codename-updates, so APT is set up without it."
        fi
        suite_exists "$DEBIAN_SECURITY_MIRROR" "$codename-security" \
            || error "$DEBIAN_SECURITY_MIRROR has no suite $codename-security, so the guest would get no security updates. Only sid is built without that suite."
    fi

    rm -f "$BUILD_DIR/etc/apt/sources.list"
    {
        printf 'Types: deb\nURIs: %s\nSuites: %s\nComponents: main\nSigned-By: %s\n' \
            "$DEBIAN_MIRROR" "$suites" "$keyring"
        if [[ "$codename" != "sid" ]]; then
            printf '\nTypes: deb\nURIs: %s\nSuites: %s-security\nComponents: main\nSigned-By: %s\n' \
                "$DEBIAN_SECURITY_MIRROR" "$codename" "$keyring"
        fi
    } > "$BUILD_DIR/etc/apt/sources.list.d/debian.sources"
    sed 's/^/    /' "$BUILD_DIR/etc/apt/sources.list.d/debian.sources"

    # By default apt-get update only warns about a suite it could not fetch
    # and still succeeds. The upgrade below would then miss that suite's
    # packages, which for the security suite are the security updates.
    echo "==> Installing guest packages"
    in_chroot apt-get update --error-on=any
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

    # A zone is a file. The test must not pass for a directory of zones, such
    # as America, which exists under the same path.
    [[ -f "$BUILD_DIR/usr/share/zoneinfo/$GUEST_TIMEZONE" ]] \
        || error "Unknown time zone: $GUEST_TIMEZONE"
    ln -sf "/usr/share/zoneinfo/$GUEST_TIMEZONE" "$BUILD_DIR/etc/localtime"
    echo "$GUEST_TIMEZONE" > "$BUILD_DIR/etc/timezone"

    # The console user's password is the user name. That is acceptable here
    # because the guest has no SSH server and no sudo, and only this host can
    # reach it.
    in_chroot useradd --create-home --shell /bin/bash --user-group "$GUEST_USER"
    echo "$GUEST_USER:$GUEST_USER" | in_chroot chpasswd
    chmod 700 "$BUILD_DIR/home/$GUEST_USER"

    # Lingering lets the console user's systemd user services run when the
    # user has no login session.
    install -d -m 755 "$BUILD_DIR/var/lib/systemd/linger"
    touch "$BUILD_DIR/var/lib/systemd/linger/$GUEST_USER"

    # The serial console logs the console user in without asking for the
    # password, because only root on this host can reach the console.
    install -d -m 755 "$BUILD_DIR/etc/systemd/system/serial-getty@ttyS0.service.d"
    cat > "$BUILD_DIR/etc/systemd/system/serial-getty@ttyS0.service.d/autologin.conf" <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin $GUEST_USER --keep-baud 115200,57600,38400,9600 - \$TERM
EOF

    # This range lets every user in the guest use ping without extra
    # privileges. systemd-sysctl applies the file at boot.
    install -d -m 755 "$BUILD_DIR/etc/sysctl.d"
    echo 'net.ipv4.ping_group_range = 0 2147483647' > "$BUILD_DIR/etc/sysctl.d/99-ping.conf"

    # Firecracker names the root device on the kernel command line, so fstab
    # needs no entry for it.
    echo '# Firecracker passes the root filesystem on the kernel command line (root=/dev/vda).' > "$BUILD_DIR/etc/fstab"

    # No VM runs during create. The script runs on this host, as root in a
    # chroot of the new disk, with the host's kernel, /dev, /proc, /sys and
    # network. The chroot only makes the new disk the script's /, so the
    # script can change the host as any root process can.
    if [[ -n "$GUEST_SETUP_SCRIPT" ]]; then
        echo "==> Running GUEST_SETUP_SCRIPT as root on this host, in a chroot of the new disk: $GUEST_SETUP_SCRIPT"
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

# Firecracker writes its own log to a FIFO, and this helper copies the FIFO
# to FC_LOG. It starts a new file when the current one reaches LOG_MAX_MB and
# keeps the one before it as <file>.1. GNU head never reads past its byte
# count, so no bytes are lost between two files, and stdbuf -o0 makes head
# write what it has read at once instead of buffering it. Firecracker writes
# to the FIFO without blocking and drops log lines when the helper falls
# behind, which is harmless. The log needs a FIFO because Firecracker opens
# the log path itself and not for appending: after a truncate it would go on
# writing at its old offset, so the file could not be emptied in place as
# the serial log is.
#
# The helper opens the FIFO read-write, which never blocks. A read-only open
# would wait for Firecracker to open the FIFO, and wait for good when start
# fails before that. With the FIFO open for writing as well, the helper never
# sees end-of-file, so it runs until stop_log_helpers stops it.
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
        >/dev/null 2>&1 <>"$fifo" 9>&- &
    echo $! > "$pid_file"
}

# Firecracker appends the guest's console output to SERIAL_LOG itself. A
# regular file never refuses a write, while a full pipe would make Firecracker
# drop console output. Every 2 seconds this helper checks the file's size and,
# once it is over LOG_MAX_MB, copies the file to <file>.1 and empties it.
# Firecracker has the file open for appending, so its next write goes to the
# new end of the emptied file. Output written between the copy and the
# truncate is lost, and the file can pass the cap by up to 2 seconds of
# output.
#
# The loop ends when Firecracker is gone, and the helper then runs the
# cleanup-after-exit command of the script copy that start saved, which
# removes what Firecracker left behind unless "stop" has done so. Without a
# copy, as after a start from a pipe, the helper ends and the next "stop" or
# "start" cleans up. The helper replaces itself with the command through
# exec. As a child, the command would be in the helper's process group, and
# the cleanup stops that whole group when it stops the log helpers. The
# process that exec leaves does not have the helper's name, so
# stop_log_helpers does not touch it.
start_serial_log_trimmer() {
    local fc_pid="$1"

    # shellcheck disable=SC2016 # the inner script expands its own $1 to $4
    setsid bash -c '
        max="$1" file="$2" fc_pid="$3" script="$4"
        while kill -0 "$fc_pid" 2>/dev/null; do
            sleep 2
            if [ "$(stat -c %s "$file" 2>/dev/null || echo 0)" -gt "$max" ]; then
                cp -f "$file" "$file.1" && truncate -s 0 "$file"
            fi
        done
        [ -f "$script" ] || exit 0
        exec bash "$script" cleanup-after-exit "$fc_pid"
    ' serial-log-trimmer "$((LOG_MAX_MB * 1024 * 1024))" "$SERIAL_LOG" "$fc_pid" "$SCRIPT_AT_START" \
        </dev/null >/dev/null 2>&1 9>&- &
    echo $! > "$SERIAL_TRIMMER_PID"
}

# Saves this script as SCRIPT_AT_START. The copy is written under another
# name and renamed into place, because bash reads a script while it runs it,
# and the cleanup of an earlier run can be reading the earlier copy while it
# waits for this command's lock. A rename leaves that file as it is. When
# bash reads this script from a pipe there is no file to copy, and an earlier
# copy is removed so that the cleanup does not run code from another start.
save_script_for_cleanup() {
    if [[ ! -f "$SCRIPT_PATH" ]]; then
        rm -f "$SCRIPT_AT_START"
        return 0
    fi

    install -m 700 "$SCRIPT_PATH" "$SCRIPT_AT_START.new"
    mv -f "$SCRIPT_AT_START.new" "$SCRIPT_AT_START"
}

# Each log helper is the leader of its own process group, so killing the
# group also stops the head or sleep that the helper is waiting for. The
# short sleep first gives the log writer time to copy the last lines that
# Firecracker wrote before it ended. A PID file is trusted only while its
# process has a helper's name, because the PID can have gone to another
# process.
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

# CGROUP_ARGS are the jailer arguments that set the cgroup v2 limits. They
# stay empty on a host that does not offer the memory and cpu controllers, and
# the VM then starts without limits. --cgroup-version is one of them, because
# a jailer that is given version 2 looks for a cgroup v2 mount even when it
# has no limits to set, and stops on a host that has none.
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
    CGROUP_ARGS=(--cgroup-version 2 --cgroup "memory.max=$memory_bytes" --cgroup "cpu.max=$cpu_quota 100000")
    CGROUP_STATUS="memory $((MEMORY_MB + CGROUP_MEMORY_HEADROOM_MB)) MiB, CPU $((VCPU_COUNT + 1)) cores"
}

# The jailer does not remove the VM's cgroup or its parent when Firecracker
# ends, so both are removed here. The removal is tried for a second, because
# the kernel empties the cgroup a moment after Firecracker is killed.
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

# Firecracker is killed before its jail is removed, because a Firecracker
# that outlived the jail would run on with no PID file to find it by. The PID
# file is trusted only when its process is this VM's jailed Firecracker.
#
# Firecracker is the first process of its PID namespace, and the kernel
# passes such a process only the signals that it handles. Firecracker
# handles no SIGTERM, so SIGKILL is the signal that ends it.
#
# The signal only asks the kernel to end the process, and until the process
# is gone it has the VM's disk open. The function therefore waits until the
# PID is gone. If the PID is still there after 10 seconds, the function
# fails and leaves the jail with its PID file in place: "start" then refuses
# to put a second Firecracker on the same disk, and "stop" can be run again.
remove_jail() {
    local pid _

    pid="$(cat "$PID_FILE" 2>/dev/null || true)"
    if is_jailed_firecracker "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
        for _ in $(seq 1 200); do
            [[ -e "/proc/$pid" ]] || break
            sleep 0.05
        done
        if [[ -e "/proc/$pid" ]]; then
            echo "    Firecracker (PID $pid) is still there 10 seconds after SIGKILL, so its jail is kept." >&2
            return 1
        fi
    fi
    rm -rf -- "$JAIL_DIR"
}

start_failed() {
    [[ "$START_DONE" -eq 1 ]] && return 0

    begin_cleanup

    if [[ -n "$JAILER_PID" ]]; then
        kill -KILL "$JAILER_PID" 2>/dev/null || true
        { wait "$JAILER_PID"; } 2>/dev/null || true
    fi
    cleanup_runtime
    local log
    for log in "$JAILER_LOG" "$FC_LOG"; do
        if [[ -s "$log" ]]; then
            echo "--- $log ---" >&2
            tail -n 20 "$log" >&2 || true
        fi
    done
}

# Each start builds the jail from nothing, so no file of an earlier run is
# left in it. The kernel and the disk are hard-linked into the jail, because
# the chrooted Firecracker can open only files inside it, and a copy of the
# disk would not be the VM's persistent disk.
prepare_jail() {
    rm -rf -- "$JAIL_DIR"
    install -d -m 755 "$CHROOT_BASE/firecracker"
    install -d -m 700 "$JAIL_DIR" "$JAIL_ROOT"

    # The disk belongs to the jail user, because the jailed Firecracker opens
    # it for reading and writing as that user.
    chown "$JAIL_UID:$JAIL_GID" "$ROOTFS"
    chmod 600 "$ROOTFS"

    if ! { ln "$KERNEL" "$JAIL_ROOT$JAILED_KERNEL" \
        && ln "$ROOTFS" "$JAIL_ROOT$JAILED_ROOTFS"; }; then
        error "Could not hard-link VM files into $JAIL_ROOT. $DATA_ROOT must be a single filesystem."
    fi

    mkfifo -m 600 "$JAIL_ROOT$JAILED_LOG"
    chown "$JAIL_UID:$JAIL_GID" "$JAIL_ROOT$JAILED_LOG"
}

# Stops the script when the disk image is attached to a loop device, which
# means that the host has the image open as a block device, usually to mount
# it. $1 says what the caller is about to do, for the message. A VM that
# writes to the image at the same time damages its file system. Deleting the
# image would remove only its name: the mount would keep the image's space
# and its files, so the VM would not be gone. A check that fails says nothing
# about the disk, so it stops the script too.
require_detached_disk() {
    local action="$1" loop_list loop_devices

    loop_list="$(losetup -j "$ROOTFS")" \
        || error "Could not check whether $ROOTFS is attached to a loop device."
    loop_devices="$(cut -d: -f1 <<< "$loop_list" | paste -sd' ')"
    [[ -z "$loop_devices" ]] \
        || error "$ROOTFS is attached to $loop_devices. Unmount the image and detach the loop device (losetup -d) before $action the VM."
}

start_vm() {
    ! is_running || error "$VM_NAME is already running."
    [[ -f "$ROOTFS" ]] || error "The VM does not exist. Run: sudo $0 create"

    require_detached_disk starting

    require_firecracker
    install_host_dependencies
    prepare_directories
    ensure_jail_user

    [[ -s "$KERNEL" ]] || download_kernel
    [[ -s "$KERNEL_SHA" ]] || error "Kernel checksum missing: $KERNEL_SHA. Run: sudo $0 update-kernel"

    echo "==> Verifying guest kernel checksum"
    sha256sum --quiet -c "$KERNEL_SHA" \
        || error "Guest kernel does not match $KERNEL_SHA. Download it again with: sudo $0 update-kernel"

    # The log helpers of an earlier run can still be running. The cleanup
    # after a Firecracker that ended without "stop" does not always run, for
    # example when the script was started from a pipe, and the log writer
    # never ends by itself. The helpers are stopped here, before this start
    # overwrites the PID files that name them.
    stop_log_helpers

    trap start_failed EXIT

    echo "==> Preparing jail in $JAIL_ROOT"
    prepare_jail

    save_script_for_cleanup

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
    # /dev/net/tun there, moves the process into the cgroup CGROUP_DIR with
    # the limits in CGROUP_ARGS (it creates no cgroup when they are empty),
    # switches to the jail user and starts Firecracker in a new PID namespace.
    #
    # The jailer passes its standard streams on to Firecracker, which uses
    # them for the guest's serial console:
    #   stdin   the console FIFO, opened read-write. Firecracker is then a
    #           writer of the FIFO itself, so it never reads end-of-file when
    #           a console detaches.
    #   stdout  the serial log, a regular file opened for appending. A write
    #           to it never blocks or fails, so no guest output is lost, and
    #           the trimmer can empty the file in place.
    #   stderr  the jailer log, which gets the errors of a failed start.
    # PUT /serial with serial_out_path is not used, because it disconnects
    # the serial input.
    #
    # setsid starts the jailer in a session without a terminal, so the VM
    # keeps running after this script exits or its terminal closes.
    setsid "$JAILER" \
        --id "$VM_NAME" \
        --exec-file "$FC" \
        --uid "$JAIL_UID" \
        --gid "$JAIL_GID" \
        --chroot-base-dir "$CHROOT_BASE" \
        "${CGROUP_ARGS[@]}" \
        --new-pid-ns \
        -- \
        --api-sock "$JAILED_API_SOCK" \
        <>"$CONSOLE_IN" >>"$SERIAL_LOG" 2>>"$JAILER_LOG" 9>&- &
    JAILER_PID=$!

    # The jailer writes the PID file after it has started Firecracker, so the
    # API socket can appear before the file. The loop waits for both, because
    # the checks below and the cleanup find Firecracker through the PID file.
    local _ pid
    for _ in $(seq 1 200); do
        [[ -S "$API_SOCK" && -s "$PID_FILE" ]] && break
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

    # The first check of the disk, at the top of this function, comes before
    # steps that can take minutes, such as a kernel download. The disk can
    # have been attached during them, so it is checked again just before
    # Firecracker is told to open it.
    require_detached_disk starting

    # Firecracker appends root=/dev/vda rw for the root drive, and pci=off,
    # to these arguments itself.
    local boot_args="console=ttyS0 reboot=k panic=1"
    boot_args+=" ip=$GUEST_IP::$HOST_IP:$NETMASK:$VM_NAME:eth0:off"

    # The paths in these requests are paths inside the chroot. Firecracker's
    # log goes through a FIFO to its own capped writer, which keeps
    # Firecracker's messages out of the serial log.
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

# Removes what a run of the VM leaves on the host. The body is a subshell that
# ignores signals and carries on past a step that fails, because nothing
# finishes a teardown that is cut short: the helper that cleans up after a
# Firecracker which ends by itself is stopped in the second step. The subshell
# keeps both settings away from the caller, which goes on to start the VM in
# "restart".
#
# The function fails and removes nothing when Firecracker could not be ended,
# because Firecracker still uses everything that the other steps remove. The
# log helpers then keep running too, and one of them runs this cleanup when
# Firecracker does end.
cleanup_runtime() (
    begin_cleanup

    remove_jail || return 1
    stop_log_helpers
    remove_cgroup
    rm -f "$CONSOLE_IN"
    cleanup_network
    return 0
)

# The serial-log trimmer runs this when the Firecracker with PID $1 is gone.
# It cleans up after a Firecracker that ended without a "stop" that finished:
# Firecracker crashed, was killed, the guest rebooted itself, or "stop" was
# interrupted while it waited for the guest. Such a Firecracker leaves its
# jail, its cgroup, the log writer and the host's network setup behind, with
# IPv4 forwarding still turned on for the outbound interface.
#
# The jail's PID file names that Firecracker only while those remains are in
# place: "stop" removes the jail, and a later "start" writes the PID of its
# own Firecracker. In both cases nothing of the earlier run is left, and a VM
# that is running is never touched.
cleanup_after_exit() {
    local ended_pid="$1"

    [[ "$(cat "$PID_FILE" 2>/dev/null || true)" == "$ended_pid" ]] || return 0
    ! is_running || return 0

    cleanup_runtime || return 1

    # Someone who wonders why the VM stopped reads the VMM log, so the note
    # about this cleanup goes there too.
    echo "$(date -Is) [firecracker-demo] Firecracker (PID $ended_pid) ended without a completed \"stop\". The demo removed its jail, cgroup, log helpers and network setup." \
        >> "$FC_LOG" 2>/dev/null || true
}

stop_vm() {
    local pid _

    if ! pid="$(vm_pid)"; then
        echo "$VM_NAME is not running."
        cleanup_runtime || error "$VM_NAME was not cleaned up. Run stop again."
        return 0
    fi

    echo "==> Requesting guest shutdown"

    # Firecracker releases before 1.19 reject SendCtrlAltDel on aarch64, and
    # the VM is then stopped by ending Firecracker.
    if api_put /actions '{"action_type": "SendCtrlAltDel"}' >/dev/null 2>&1; then
        for _ in $(seq 1 300); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
        done
    else
        echo "    Firecracker did not accept the shutdown request"
    fi

    # The PID is looked at again, because during the wait Firecracker can
    # have ended and its PID can have gone to another process. cleanup_runtime
    # ends a Firecracker that is still running.
    if is_jailed_firecracker "$pid"; then
        echo "    The guest is still running; ending Firecracker"
    fi

    cleanup_runtime \
        || error "$VM_NAME was not stopped, and nothing of it was removed. Run stop again."

    echo "    $VM_NAME stopped. Disk kept at $ROOTFS"
}

status_vm() {
    local pid config vcpus memory kernel_name

    echo
    echo "VM         : $VM_NAME"
    if pid="$(vm_pid)"; then
        echo "Status     : running (PID $pid, user $(stat -c %U "/proc/$pid"))"
        echo "Jail       : $JAIL_ROOT"

        # A running VM keeps the vCPUs and memory it was started with, which
        # can differ from VCPU_COUNT and MEMORY_MB in this invocation, so
        # Firecracker is asked for them. A value that it does not report is
        # shown as unknown, because this invocation's settings say nothing
        # about a VM that is already running.
        vcpus="unknown (Firecracker did not answer)"
        memory="unknown (Firecracker did not answer)"
        config="$(curl --silent --fail --max-time 5 --unix-socket "$API_SOCK" \
            http://localhost/machine-config 2>/dev/null || true)"
        if [[ "$config" =~ \"vcpu_count\":[[:space:]]*([0-9]+) ]]; then
            vcpus="${BASH_REMATCH[1]}"
        fi
        if [[ "$config" =~ \"mem_size_mib\":[[:space:]]*([0-9]+) ]]; then
            memory="${BASH_REMATCH[1]} MiB"
        fi
    else
        echo "Status     : stopped"
        vcpus="$VCPU_COUNT (for the next start)"
        memory="$MEMORY_MB MiB (for the next start)"
    fi
    echo "vCPUs      : $vcpus"
    echo "Memory     : $memory"
    echo "Guest IP   : $GUEST_IP"
    if [[ -f "$ROOTFS" ]]; then
        # The size comes from the image itself; ROOTFS_SIZE_GB is only what a
        # new "create" would use.
        echo "Disk       : $ROOTFS ($(du -h "$ROOTFS" | awk '{print $1}') used of $(numfmt --to=iec "$(stat -c %s "$ROOTFS")") sparse)"
    else
        echo "Disk       : not created"
    fi
    if [[ -s "$KERNEL" ]]; then
        kernel_name="$(basename "$(cat "$KERNEL_REF" 2>/dev/null || echo unknown)")"

        # The jail's kernel is a hard link to the kernel file as it was at
        # start. update-kernel puts a new file under that name, so a running
        # VM whose link is to another file started with an earlier download.
        if [[ -n "$pid" && ! "$KERNEL" -ef "$JAIL_ROOT$JAILED_KERNEL" ]]; then
            echo "Kernel     : an earlier download, which the VM started with"
            echo "Next kernel: $KERNEL ($kernel_name)"
        else
            echo "Kernel     : $KERNEL ($kernel_name)"
        fi
    fi
    if [[ -x "$FC" ]]; then
        echo "Firecracker: $("$FC" --version 2>/dev/null | head -n1)"
    fi
    echo "Serial log : $SERIAL_LOG"
    echo
}

# The terminal settings from before the console changed them, and the PID of
# the tail that prints the serial log. They are global because the EXIT trap
# can run restore_console after console_vm has returned: cat ends by itself
# when the VM has stopped and a key is pressed, and the local variables of
# console_vm are gone by then.
CONSOLE_OLD_TTY=""
CONSOLE_TAIL_PID=""

restore_console() {
    begin_cleanup

    kill "$CONSOLE_TAIL_PID" 2>/dev/null
    stty "$CONSOLE_OLD_TTY" 2>/dev/null
    echo
    echo "==> Detached from console"
}

console_vm() {
    is_running || error "$VM_NAME is not running."
    [[ -p "$CONSOLE_IN" ]] || error "Console pipe $CONSOLE_IN not found. Restart the VM."
    [[ -t 0 ]] || error "The console needs an interactive terminal."

    echo "==> Attached to the $VM_NAME serial console. Press Ctrl+] to detach."
    echo "    (Press Enter if no prompt appears.)"

    CONSOLE_OLD_TTY="$(stty -g)"

    tail -n 40 -F "$SERIAL_LOG" 2>/dev/null &
    CONSOLE_TAIL_PID=$!

    trap restore_console EXIT
    trap 'exit 0' INT TERM

    # Raw mode passes every key to the guest, Ctrl+C included. Signal keys
    # stay enabled with Ctrl+] as the only one, so that key interrupts cat
    # and detaches the console.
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

# Prints the mount points at and under INSTANCE_DIR, the deepest first. It
# fails when findmnt fails, because a list that could not be read must not
# pass for an empty one.
instance_mounts() {
    local all

    all="$(findmnt -rn -o TARGET)" || return 1
    awk -v dir="$INSTANCE_DIR" '$0 == dir || index($0, dir "/") == 1' <<< "$all" | sort -r
}

destroy_vm() {
    local answer mnt mounts output

    [[ ! -f "$ROOTFS" ]] || require_detached_disk destroying

    echo
    echo "This permanently deletes $INSTANCE_DIR"
    if id "$JAIL_USER" >/dev/null 2>&1 && ! is_demo_jail_user; then
        echo "and every file inside the Debian VM. The account $JAIL_USER is kept,"
        echo "because it is not the system account that this demo creates."
    else
        echo "and every file inside the Debian VM, and removes the system user $JAIL_USER."
    fi
    echo "The shared kernel in $BASE_DIR is kept."
    echo
    read -r -p "Type DELETE to continue: " answer || true

    if [[ "$answer" != "DELETE" ]]; then
        echo "Aborted."
        exit 1
    fi

    stop_vm

    # The prompt can wait for any length of time, and the disk can have been
    # attached during it, so the check from before the prompt is repeated.
    [[ ! -f "$ROOTFS" ]] || require_detached_disk destroying

    # A create that was killed can have left its build directory mounted,
    # with the host's /dev bound into it. An unmount inside that bind is
    # repeated on the host's own /dev for as long as the mount around it is
    # shared, so every mount is made private before the first one is
    # unmounted, and nothing is unmounted when that fails.
    mounts="$(instance_mounts)" \
        || error "Could not list the mounts under $INSTANCE_DIR, so nothing was deleted."
    while read -r mnt; do
        [[ -n "$mnt" ]] || continue
        mount --make-private "$mnt" \
            || error "Could not make the mount $mnt private, so nothing was unmounted or deleted."
    done <<< "$mounts"
    while read -r mnt; do
        [[ -n "$mnt" ]] || continue
        umount -R "$mnt" 2>/dev/null || umount -l "$mnt" 2>/dev/null || true
    done <<< "$mounts"

    # rm would delete the files of anything that is still mounted under the
    # directory, and after a killed create that can be the host's /dev. The
    # mounts are therefore listed again, and destroy stops unless that list
    # is empty. --one-file-system keeps rm out of a mount that appears after
    # the list was read.
    mounts="$(instance_mounts)" \
        || error "Could not list the mounts under $INSTANCE_DIR, so nothing was deleted."
    [[ -z "$mounts" ]] \
        || error "Still mounted: $(paste -sd' ' <<< "$mounts"). Nothing was deleted. Unmount these, then run destroy again."

    rm -rf --one-file-system -- "$INSTANCE_DIR"

    # Only the account that the demo creates is removed. The test is made
    # here again, because the answer from before the prompt can be out of
    # date.
    if is_demo_jail_user; then
        if output="$(userdel "$JAIL_USER" 2>&1)"; then
            if getent group "$JAIL_USER" >/dev/null 2>&1; then
                groupdel "$JAIL_USER" 2>/dev/null || true
            fi
        else
            echo "    Warning: the system user $JAIL_USER was not removed: $output" >&2
        fi
    elif id "$JAIL_USER" >/dev/null 2>&1; then
        echo "    The account $JAIL_USER was kept, because it is not the system account that this demo creates."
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
    cleanup-after-exit) cleanup_after_exit "$2" ;;
esac
