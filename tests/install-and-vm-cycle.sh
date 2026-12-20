#!/bin/bash
set -euo pipefail

# ============================================================
# Installer and VM cycle test
#
# Runs the installer and then takes the demo's VM through its
# whole cycle on this machine: create, start, a command in the
# guest, stop, a start whose Firecracker is killed, and destroy.
# After each step it checks what the step must have left on the
# host, and it stops at the first check that fails.
#
# The workflow .github/workflows/vm-cycle.yml runs this script on
# a GitHub runner. To run it by hand:
#
#   sudo tests/install-and-vm-cycle.sh
#
# The test creates and destroys the demo's VM, so it refuses to
# run on a machine where that VM already exists.
# ============================================================

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="$REPO/install-firecracker.sh"
DEMO="$REPO/firecracker-demo-debian.sh"

# The names and paths that firecracker-demo-debian.sh gives its VM.
DATA_ROOT="/var/lib/firecracker-data"
INSTANCE_DIR="$DATA_ROOT/instances/debian"
RUNTIME_DIR="$INSTANCE_DIR/runtime"
JAIL_DIR="$DATA_ROOT/jailer/firecracker/debian"
KERNEL="$DATA_ROOT/base/firecracker-ci-vmlinux"
CGROUP_DIR="/sys/fs/cgroup/firecracker/debian"
TAP_DEV="fc-debian"
NFT_TABLE="fc_debian"
JAIL_USER="fc-debian"
GUEST_IP="172.16.0.2"

step() {
    echo
    echo "=== $*"
}

fail() {
    echo
    echo "FAILED: $*" >&2
    exit 1
}

[[ "$EUID" -eq 0 ]] || fail "Run this test as root: sudo $0"

[[ ! -e "$INSTANCE_DIR/rootfs.ext4" ]] \
    || fail "The demo's VM already exists ($INSTANCE_DIR/rootfs.ext4). This test creates and destroys that VM, so it does not run here."

# The logs are printed when the test fails, because on a GitHub runner
# nothing of the machine is left to look at afterwards. The VM that the test
# created is then removed, so that a failed run on someone's own machine
# leaves no VM behind either.
VM_CREATED=0

# The file that keeps a copy of create's output for the test to search.
CREATE_OUTPUT=""

on_exit() {
    local status=$? log

    trap - EXIT
    set +e

    if [[ "$status" -ne 0 ]]; then
        step "The test failed. The VM's state and logs follow."
        "$DEMO" status
        for log in jailer.log firecracker.log serial.log; do
            echo "--- last lines of $RUNTIME_DIR/$log ---"
            tail -n 40 "$RUNTIME_DIR/$log" 2>/dev/null
        done
    fi

    if [[ "$VM_CREATED" -eq 1 ]]; then
        step "Removing the test's VM"
        "$DEMO" stop
        echo DELETE | "$DEMO" destroy
    fi

    [[ -z "$CREATE_OUTPUT" ]] || rm -f "$CREATE_OUTPUT"
    exit "$status"
}
trap on_exit EXIT

# Runs the command in $3 and after it once a second until it succeeds, and
# fails the test when it has not succeeded after $2 seconds. $1 says what
# the test is waiting for.
wait_for() {
    local what="$1" seconds="$2" _
    shift 2

    for _ in $(seq 1 "$seconds"); do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    fail "Waited $seconds seconds for $what."
}

# Prints what a running VM puts on the host and what is still there, one
# thing on each line, and prints nothing when all of it is gone.
left_on_host() {
    if ip link show "$TAP_DEV" >/dev/null 2>&1; then
        echo "the TAP device $TAP_DEV"
    fi
    if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
        echo "the nftables table inet $NFT_TABLE"
    fi
    if [[ -e "$JAIL_DIR" ]]; then
        echo "the jail $JAIL_DIR"
    fi
    if [[ -e "$CGROUP_DIR" ]]; then
        echo "the cgroup $CGROUP_DIR"
    fi
    if pgrep -f '^/firecracker --id debian ' >/dev/null; then
        echo "a Firecracker process"
    fi
    if pgrep -f 'capped-log-writer|serial-log-trimmer' >/dev/null; then
        echo "a log helper"
    fi
}

host_is_clean() {
    [[ -z "$(left_on_host)" ]]
}

assert_host_clean() {
    local left

    left="$(left_on_host | paste -sd, | sed 's/,/, /g')"
    [[ -z "$left" ]] || fail "$1 left this on the host: $left"
    echo "    Nothing of the running VM is left on the host."
}

# Succeeds when no automatic cleanup of the demo is running. When Firecracker
# ends, a helper of the demo starts that cleanup, and the cleanup has the
# demo's lock for a moment, also after a "stop" that has removed everything
# itself. A demo command that starts in that moment stops with "another
# command is running", so the test waits for the cleanup to end first.
no_cleanup_running() {
    ! pgrep -f 'cleanup-after-exit [0-9]' >/dev/null
}

# Succeeds when the guest's console output has a line that is exactly $1.
# The guest's shell ends its lines with a carriage return and puts terminal
# control sequences, which begin with an escape character, around the output
# of a command. Both are removed before the lines are compared.
serial_log_has_line() {
    tr -d '\r' < "$RUNTIME_DIR/serial.log" \
        | sed 's/\x1b\[[?0-9;]*[a-zA-Z]//g' \
        | grep -qxF -- "$1"
}

# Types the line $1 into the guest's serial console. The console's pipe is
# there only while the VM runs. Without this check, the redirection would
# create a regular file of that name after the VM has stopped.
type_into_console() {
    [[ -p "$RUNTIME_DIR/console.in" ]] || fail "The console pipe is gone, so the VM has stopped."
    printf '%s\n' "$1" > "$RUNTIME_DIR/console.in"
}

# Types the command line $1 into the guest's serial console every 5 seconds
# until the guest has printed the line $2, and fails the test after $3
# seconds. The command is typed more than once because the guest's shell is
# not ready to read it for the first seconds after start. $2 must differ
# from the text of $1, which the console prints back as it is typed.
guest_prints() {
    local command="$1" expected="$2" seconds="$3" second

    for second in $(seq 1 "$seconds"); do
        if serial_log_has_line "$expected"; then
            return 0
        fi
        if (( second % 5 == 1 )); then
            type_into_console "$command"
        fi
        sleep 1
    done
    fail "The guest did not print '$expected' within $seconds seconds."
}

# ------------------------------------------------------------
# The host, for the log of a failed run
# ------------------------------------------------------------

step "Host"
echo "    Kernel: $(uname -r)"
echo "    Distribution: $(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')"
echo "    CPUs: $(nproc), virtualization flag: $(grep -m1 -owE 'vmx|svm' /proc/cpuinfo || echo none)"
echo "    /dev/kvm: $(ls -l /dev/kvm 2>&1)"
echo "    /dev/net/tun: $(ls -l /dev/net/tun 2>&1)"
echo "    cgroup v2 controllers: $(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo none)"
echo "    Default route: $(ip -o route show default 2>/dev/null | head -n1)"
echo "    Docker: $(command -v docker >/dev/null 2>&1 && echo installed || echo "not installed")"
if command -v iptables >/dev/null 2>&1; then
    echo "    iptables FORWARD chain: $(iptables -S FORWARD 2>/dev/null | head -n1)"
fi

# ------------------------------------------------------------
# Installer
# ------------------------------------------------------------

step "Installer"
"$INSTALLER"

# The output is kept in a variable and searched there. In a pipeline, grep -q
# ends at the first match, and the installer would then be writing to a
# closed pipe.
step "Installer again, which must not download a second time"
output="$("$INSTALLER" 2>&1)" || { echo "$output"; fail "The second run of the installer failed."; }
echo "$output"
grep -qE 'Latest release already installed|Installed release is newer' <<< "$output" \
    || fail "The second run of the installer did not report the release as installed."

# ------------------------------------------------------------
# VM cycle
# ------------------------------------------------------------

# create ends with a check of the new disk. e2fsck prints "recovering journal"
# there when the disk is still mounted somewhere, which is the state the
# check must not run in.
step "create"
VM_CREATED=1
CREATE_OUTPUT="$(mktemp)"
"$DEMO" create 2>&1 | tee "$CREATE_OUTPUT"
! grep -q 'recovering journal' "$CREATE_OUTPUT" \
    || fail "create checked the new disk while it was still mounted."
[[ -f "$INSTANCE_DIR/rootfs.ext4" ]] || fail "create did not leave a disk image."
output="$("$DEMO" status)"
grep -q 'Status     : stopped' <<< "$output" || fail "status does not show the new VM as stopped."

step "start"
"$DEMO" start
wait_for "the guest to answer ping" 60 ping -c1 -W1 "$GUEST_IP"
echo "    The guest answers ping."
output="$("$DEMO" status)"
echo "$output"
grep -q 'Status     : running' <<< "$output" || fail "status does not show the VM as running."

# An answer to ping only shows that the guest's kernel is up. A command that
# the guest's shell runs shows that the system on the disk has booted and
# that the console works in both directions.
step "A command in the guest"
# shellcheck disable=SC2016 # the guest's shell expands the arithmetic
guest_prints 'echo "guest-shell-$((40 + 2))"' 'guest-shell-42' 120
echo "    The guest's shell ran a command from the console."

# The guest's way out is reported and not required, because the firewall
# rules of other software on the host, such as Docker, can block it.
step "The guest's internet access (reported, not required)"
# shellcheck disable=SC2016 # the guest's shell expands the arithmetic
type_into_console 'curl -s -o /dev/null -m 10 https://deb.debian.org/ && echo "guest-internet-$((40 + 2))" || echo "guest-offline-$((40 + 2))"'
for _ in $(seq 1 20); do
    if serial_log_has_line 'guest-internet-42' || serial_log_has_line 'guest-offline-42'; then
        break
    fi
    sleep 1
done
if serial_log_has_line 'guest-internet-42'; then
    echo "    The guest reached https://deb.debian.org/."
else
    echo "    The guest did not reach https://deb.debian.org/."
fi

step "stop"
"$DEMO" stop
assert_host_clean "stop"
wait_for "the demo's automatic cleanup to end" 30 no_cleanup_running

# When Firecracker ends without "stop", a helper of the demo removes what
# the VM left on the host.
step "start, then Firecracker is killed"
"$DEMO" start
wait_for "the guest to answer ping" 60 ping -c1 -W1 "$GUEST_IP"
kill -KILL "$(cat "$JAIL_DIR/root/firecracker.pid")"
wait_for "the demo to clean up after the killed Firecracker" 30 host_is_clean
assert_host_clean "The cleanup after a killed Firecracker"
wait_for "the demo's automatic cleanup to end" 30 no_cleanup_running

step "destroy"
echo DELETE | "$DEMO" destroy
VM_CREATED=0
[[ ! -e "$INSTANCE_DIR" ]] || fail "destroy left $INSTANCE_DIR."
! id "$JAIL_USER" >/dev/null 2>&1 || fail "destroy left the system user $JAIL_USER."
[[ -s "$KERNEL" ]] || fail "destroy removed the shared kernel $KERNEL."
assert_host_clean "destroy"

step "The installer and the VM cycle passed."
