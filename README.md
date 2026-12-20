# Firecracker Unattended Installer

This repository installs [Firecracker](https://github.com/firecracker-microvm/firecracker) and its jailer on Debian, Ubuntu and other Debian-based systems. It also has a demo that runs a persistent Debian VM with them.

The installer checks that your machine can run Firecracker, downloads the latest stable release, verifies it, sets up KVM access and installs both binaries. The demo builds a small Debian system and boots it in a microVM with networking and a serial console.

## Quick start

```bash
sudo ./install-firecracker.sh                     # install Firecracker and the jailer
sudo ./firecracker-demo-debian.sh create          # build the Debian VM (a few minutes)
sudo ./firecracker-demo-debian.sh start           # boot it
sudo ./firecracker-demo-debian.sh console         # log in; press Ctrl+] to leave
```

## What you need

* Debian or a Debian-based distribution with `apt-get`, on x86_64 or aarch64 (aarch64 hosts need 4 KiB pages)
* Hardware virtualization turned on: Intel VT-x, AMD-V, or nested KVM inside a VM
* `/dev/kvm`, `/dev/net/tun`, and root access or `sudo`

The installer treats a system as Debian-based when its `/etc/os-release` says `ID=debian` or lists `debian` in `ID_LIKE`.

## The installer

Started as a normal user, the installer runs itself again through `sudo`. It can't do that when you pipe it into a shell, so pipe it into `sudo bash` instead. It installs these packages if they are missing: `acl`, `ca-certificates`, `coreutils`, `curl`, `file`, `grep` and `tar`. The binaries go to `/usr/local/bin/firecracker` and `/usr/local/bin/jailer`, owned by root with mode `0755`.

Before it changes anything, the installer checks the distribution, the CPU's virtualization support, `/dev/kvm`, `/dev/net/tun` and, on aarch64, the page size. The kernel check comes after the packages, because it needs `curl`. The script has no kernel versions written into it. It reads the [kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md) of the Firecracker release it installs. That policy deprecates the oldest host kernel line once a third one is added. So when three or more lines are listed, the installer refuses kernels older than the second-oldest line, and with fewer lines it refuses kernels older than the oldest. A kernel that is new enough but not on the list is accepted with a note, because it usually works but upstream doesn't test it. If the policy can't be downloaded, the installer says so and skips the kernel check.

The installer finds the latest release by following GitHub's `releases/latest` redirect. That needs no API call, so no rate limit applies. It downloads the release archive and its `.sha256.txt`, and stops if the checksum doesn't match. The checksum comes from the same release as the archive, so it catches a corrupted download but can't catch a tampered release. The installer then uses `file` to confirm that both binaries are statically linked executables for your architecture, and runs each one as your user. Only then does it replace the installed pair, so a download that doesn't run leaves your installation alone.

Running the installer again is safe. A run that starts while another is in progress stops at once. The installer downloads only when a newer release is out, and it keeps a local install that is newer than the latest stable release. Set `FORCE=1` to reinstall anyway. Both binaries are staged next to their final paths and renamed into place at the end, so a binary is never half-written and a run that fails earlier changes neither of them.

**KVM access.** The installer gives KVM access to the user who ran `sudo`, or to `TARGET_USER` if you set it. It stops unless both root and that user can open `/dev/kvm`. It adds the user to the `kvm` group. On a host with udev it also writes the rule `KERNEL=="kvm", GROUP="kvm", MODE="0660"` to `/etc/udev/rules.d/99-kvm.rules`, unless a file of that name already exists without the rule. The group applies from your next login, or after `newgrp kvm`, and the installer tells you so on the run that adds you. For a shell you already have open, the installer also sets an ACL entry on `/dev/kvm`. With systemd's udev that entry doesn't last: the kernel sends an event for `/dev/kvm` whenever a VM starts or stops, and udev then rewrites the ACL without it. None of this affects the demo, because root starts Firecracker there.

**Data directories.** Everything that the installer and the demo store is under one directory:

```text
/var/lib/firecracker-data/   root:root 0755
├── base/                    root:root 0755   shared kernels and base images
├── instances/               root:root 0700   per-VM disks, sockets and logs
└── jailer/                  root:root 0700   jails built by the jailer (the demo uses this)
```

## The Debian VM demo

`firecracker-demo-debian.sh` manages one Debian VM. Its disk survives stops, starts and host reboots until you run `destroy`. The VM doesn't start by itself after a reboot.

```bash
sudo ./firecracker-demo-debian.sh create          # download a kernel and build the Debian disk
sudo ./firecracker-demo-debian.sh start           # boot in the background
sudo ./firecracker-demo-debian.sh console         # attach to the serial console
sudo ./firecracker-demo-debian.sh stop            # shut down cleanly, or force it after 30 seconds
sudo ./firecracker-demo-debian.sh restart
sudo ./firecracker-demo-debian.sh status
sudo ./firecracker-demo-debian.sh update-kernel   # fetch the newest kernel; used from the next start
sudo ./firecracker-demo-debian.sh destroy         # delete the VM (asks you to type DELETE)
```

The demo uses the Firecracker and jailer that the installer installed. It installs the host packages it needs when they are missing, such as `debootstrap`, `debian-archive-keyring`, `e2fsprogs`, `nftables` and `iproute2`.

**The disk.** `create` looks up which release `DEBIAN_RELEASE` points to (`stable` by default) and installs that release by its codename, so the guest stays on it when `stable` moves on to the next release. It builds a minimal Debian with `debootstrap` in a sparse ext4 image, sets up APT with the release's updates and security suites, tells APT to ask an https mirror for one file at a time (it otherwise stalls for about 30 seconds on larger downloads), and adds systemd, udev, `ca-certificates`, `curl`, `git`, `iproute2` and `iputils-ping`. `create` stops when a mirror doesn't answer, when APT can't fetch a suite, or when the security mirror has no security suite for the release, so it never builds a guest that lacks its security updates. The one exception is `sid`, which has no such suite. The image gets its final name only when the build has finished, so a failed `create` leaves nothing behind.

**The kernel.** The demo uses the newest guest kernel from Firecracker's CI builds, which is also where Firecracker's getting-started guide gets its kernel. It keeps the kernel in `base/firecracker-ci-vmlinux`. Those builds publish no checksums, so the demo records the kernel's SHA-256 at download and checks it before every start. If the check fails, `update-kernel` downloads the kernel again.

**Logging in.** The serial console logs you in as `GUEST_USER` (`debian` by default) without asking for a password. The password is the same as the user name, and the user has no `sudo`. The guest has no SSH server, and only your machine can reach it. That's fine for a local demo, but **don't treat it as a production setup**.

**Networking.** `start` creates a TAP device called `fc-debian` with the address `172.16.0.1/24`, and the guest gets `172.16.0.2` through the kernel command line. Because the address is passed at boot, you can change both addresses at the top of the script, and the change takes effect at the next start without a rebuild. `start` refuses to run if the host already has a route inside that network, because taking the network over would cut the host off from those addresses. The script turns on IPv4 forwarding for the TAP device and your default network interface only, and leaves the host-wide `net.ipv4.ip_forward` as it is. It adds an nftables table, `inet fc_debian`, that NATs the guest's traffic out through that interface. `stop` removes the TAP device and the table and sets the interface's forwarding back to what it was.

The guest can reach the internet, but it can't open connections to the host, so it can't reach the host's SSH server, for example. It also can't reach `169.254.0.0/16`, where cloud providers serve instance metadata and credentials. To keep it off your LAN as well, add your private ranges to `GUEST_BLOCKED_NETS` at the top of the script. The table filters only traffic to and from the TAP device, so containers and other VMs on the host aren't affected. On a host that runs Docker, Docker's own firewall rules can still block the guest's traffic.

**The jailer.** Firecracker never runs as root here. Each `start` builds a new jail in `jailer/firecracker/debian/root/` and hard-links the kernel and the disk into it, which is why `/var/lib/firecracker-data` has to be on one filesystem. The jailer adds the device nodes that Firecracker needs (`/dev/kvm`, `/dev/net/tun` and `/dev/urandom`), moves into the jail in new mount and PID namespaces, and switches to the system user `fc-debian`, which owns the disk and the TAP device. Firecracker then runs with no capabilities and with its seccomp filter on, and it can see only the files in the jail. `stop` removes the jail, and `destroy` also removes the `fc-debian` user. The demo recognizes its user by its setup: no home directory, no login shell and a group of the same name. `start` refuses any other account called `fc-debian`, and `destroy` leaves it alone.

The jailer also puts Firecracker in its own cgroup, `/sys/fs/cgroup/firecracker/debian`. The cgroup limits memory to the guest's memory plus 256 MiB, and CPU time to one CPU more than the guest has vCPUs. If your host doesn't offer the cgroup v2 memory and CPU controllers, the demo warns you and starts the VM without limits.

**The console.** Firecracker writes the guest's serial output to `runtime/serial.log`, so the VM never stalls while nobody reads the console. Anything that runs in the guest could flood that log, so a small helper caps it: once the file passes 16 MiB, the helper copies it to `serial.log.1` and empties it. Firecracker's own log is capped the same way, so each log uses at most about 32 MiB. `console` shows the end of the serial log and sends what you type to the guest through a FIFO. Ctrl+C goes to the guest, and Ctrl+] detaches you. The VM keeps running when you detach or close the terminal. `stop` asks the guest to shut down with `SendCtrlAltDel`. Older Firecracker releases reject that on aarch64, and `stop` then ends Firecracker instead.

### Settings

Set these as environment variables, for example `sudo DEBIAN_RELEASE=sid ./firecracker-demo-debian.sh create`. `create` reads all but the last two, which `start` reads.

| Variable | Default | What it does |
| --- | --- | --- |
| `DEBIAN_RELEASE` | `stable` | release to install, by suite or codename (e.g. `sid`) |
| `DEBIAN_MIRROR` | `https://deb.debian.org/debian` | Debian mirror, as an http or https address |
| `ROOTFS_SIZE_GB` | `10` | disk size in GiB; the image is sparse, so it uses only the space that is written |
| `GUEST_USER` | `debian` | console user; the password is the same as the name |
| `GUEST_TIMEZONE` | `Etc/UTC` | guest time zone |
| `GUEST_DNS` | `1.1.1.1 8.8.8.8` | guest name servers, as IPv4 addresses separated by spaces (the guest has no IPv6 address) |
| `GUEST_SETUP_SCRIPT` | none | your own script, which `create` runs as root in a chroot of the new disk as its last step |
| `VCPU_COUNT` | `2` | number of vCPUs |
| `MEMORY_MB` | `2048` | memory in MiB (must be even) |

`GUEST_SETUP_SCRIPT` runs with network access and with `GUEST_USER` set. Use it to install extra packages, or tools for the console user with `runuser -u "$GUEST_USER" -- ...`. No VM runs during `create`: the script runs on your host, as root in a chroot of the new disk, with the host's kernel, `/dev`, `/proc`, `/sys` and network. It can therefore change the host, so trust it as much as any script you run as root.

### Where the files are

```text
/var/lib/firecracker-data/instances/debian/                (0700)
├── rootfs.ext4              the VM's disk (ext4, label debian-root, owned by fc-debian)
└── runtime/
    ├── serial.log, .1       guest console output, capped and cleared at each start
    ├── firecracker.log, .1  Firecracker's own log, capped the same way
    ├── jailer.log           jailer errors from startup
    ├── demo-at-start.sh     the script as it was at start, which cleans up when Firecracker ends by itself
    └── console.in           console input FIFO
/var/lib/firecracker-data/jailer/firecracker/debian/root/  (only while running)
├── firecracker              the jailer's copy of the binary
├── firecracker.socket       API socket
├── firecracker.pid          Firecracker's process ID on the host
└── vmlinux, rootfs.ext4, firecracker.log, dev/   hard links, log FIFO, device nodes
```

## Checking that it works

```bash
firecracker --version && jailer --version     # binaries installed
ls -l /dev/kvm /dev/net/tun                   # devices present
sudo ./firecracker-demo-debian.sh status      # VM state, PID and the user it runs as
ip addr show fc-debian                        # the VM's TAP device
sudo nft list table inet fc_debian            # the VM's NAT rules
ping -c1 172.16.0.2                           # the guest answers
```

### What the demo leaves out

Firecracker's [production host setup guide](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md) goes further than this demo. Here the VM shares the host's network namespace, and neither its network nor its disk I/O is rate-limited. The serial console stays on so that you can log in, while the guide suggests turning it off in production.

## When something goes wrong

Both scripts stop at the first error. The installer stops when your system doesn't meet the requirements above, when a download fails, stalls or doesn't match its checksum, and when a binary isn't a static executable for your machine or doesn't run.

The demo checks the format of its settings before it touches anything, and it won't overwrite an existing VM. A time zone that Debian doesn't know, or a user name that Debian already uses (such as `root`), fails only partway through `create`. `start` and `destroy` refuse a disk that the host has attached to a loop device, as it is while you have the image mounted. A VM that writes to a mounted image damages it, and deleting a mounted image frees no space until you unmount it. Only one command that changes the VM runs at a time. A second one stops at once, while `status` and `console` always work. The demo doesn't require a particular Firecracker release. If Firecracker rejects one of the demo's settings at start, as an older release might, you see Firecracker's error and a suggestion to run the installer again.

A failed or interrupted `create` or `start` cleans up after itself, even when its terminal has gone away. It removes the partial disk, the Firecracker process, the jail, its cgroup, the log helpers, the TAP device and the nftables table. If Firecracker ends without `stop` (it crashed, was killed, or the guest rebooted itself), the demo notices within a few seconds, removes the same things as `stop` does, and says so in `runtime/firecracker.log`. It does that with a copy of the script that `start` saves in `runtime/`, which only root can change, so it works after you change, move or delete the script. A script that you piped into a shell has no file to copy, and the next `stop` or `start` cleans up instead.

## Files in this repository

```text
.
├── .github/
│   ├── dependabot.yml          # Weekly updates for the workflows' actions
│   └── workflows/
│       ├── lint.yml            # Runs shellcheck on the scripts
│       └── vm-cycle.yml        # Runs the test below on a GitHub runner, on each pull request and weekly
├── LICENSE
├── README.md
├── install-firecracker.sh      # The installer
├── firecracker-demo-debian.sh  # The Debian VM demo
└── tests/
    └── install-and-vm-cycle.sh # Runs the installer and the VM's whole cycle, and checks each step
```

## License

This project is licensed under the [MIT License](LICENSE). It is separate from Firecracker, an independent open-source project with its own license.
