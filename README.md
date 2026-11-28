# Firecracker Unattended Installer

This repository installs [Firecracker](https://github.com/firecracker-microvm/firecracker) and its jailer on Debian, Ubuntu and other Debian-based systems, and includes a demo that runs a persistent Debian VM with them.

You run one script, and it takes care of the rest: it checks that your machine can run Firecracker, downloads the latest stable release, verifies it, sets up KVM access and installs both binaries. The demo then builds a small Debian system and boots it in a microVM, with networking and a serial console.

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

The installer treats any system whose `/etc/os-release` says `ID=debian`, or lists `debian` in `ID_LIKE`, as Debian-based.

## The installer

If you start it as a normal user, it re-runs itself with `sudo`. It can't do that when piped into a shell, so in that case pipe it into `sudo bash`. It installs a few packages if they're missing (`acl`, `ca-certificates`, `coreutils`, `curl`, `file`, `grep`, `tar`) and puts the binaries in `/usr/local/bin/firecracker` and `/usr/local/bin/jailer`, owned by root with mode `0755`.

Before changing anything, it checks your system: the distribution, the CPU's virtualization support, `/dev/kvm`, `/dev/net/tun`, the page size on aarch64, and the kernel. The kernel check has no versions written into the script. Instead, it reads the [kernel support policy](https://github.com/firecracker-microvm/firecracker/blob/main/docs/kernel-policy.md) that ships with the Firecracker release being installed. Under that policy, the oldest host kernel line is deprecated once a third one is added. So when three or more lines are listed, the installer refuses kernels older than the second-oldest. A newer kernel that isn't on the list is accepted with a note, since it usually works but isn't tested upstream. If the policy can't be downloaded, the installer says so and skips the kernel check.

To find the latest release, it follows GitHub's `releases/latest` redirect rather than calling the API, so there are no rate limits. It downloads the release archive and its `.sha256.txt`, and stops if the checksums don't match. Then it uses `file` to confirm that both binaries are statically linked executables for your architecture, installs them, and runs each one as root and as your user to make sure they work. The checksum comes from the same release as the archive, so it catches a corrupted download, not a tampered release.

Running it again is safe. It downloads only when a newer release is out, and keeps a local install that's newer than the latest stable one. Set `FORCE=1` to reinstall anyway. The two binaries are staged next to their final paths and moved into place together, so a failed run never leaves a half-written binary or a mismatched pair.

**KVM access.** The installer gives KVM access to the user who ran `sudo`, or to `TARGET_USER` if you set it. It adds that user to the `kvm` group and writes the udev rule `KERNEL=="kvm", GROUP="kvm", MODE="0660"` to `/etc/udev/rules.d/99-kvm.rules`. It also sets an ACL on `/dev/kvm` so access works straight away. The ACL disappears at reboot, but by then the group membership has taken over, since it applies from your next login. The final summary says whether access was confirmed or whether you need to log in again.

**Data directories.** Everything Firecracker-related lives under one directory:

```text
/var/lib/firecracker-data/   root:root 0755
├── base/                    root:root 0755   shared kernels and base images
├── instances/               root:root 0700   per-VM disks, sockets and logs
└── jailer/                  root:root 0700   jails built by the jailer (the demo uses this)
```

## The Debian VM demo

`firecracker-demo-debian.sh` manages a single Debian VM. Its disk survives stops, starts and host reboots until you run `destroy`. The VM doesn't start by itself after a reboot.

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

It uses the Firecracker and jailer that the installer put in place, and installs its own host packages when missing, such as `debootstrap`, `debian-archive-keyring`, `e2fsprogs`, `nftables` and `iproute2`.

**The disk.** `create` looks up which release `DEBIAN_RELEASE` points to (`stable` by default) and installs that release by name, so the guest stays on it rather than following `stable` to the next release. It builds a minimal Debian with `debootstrap` into a sparse ext4 image, configures APT with the release's updates and security suites, and adds systemd, udev, `ca-certificates`, `curl`, `git`, `iproute2` and `iputils-ping`. The image only gets its final name once the build has finished, so a failed `create` leaves nothing behind.

**The kernel.** The demo uses the newest guest kernel from Firecracker's CI builds, the same place Firecracker's getting-started guide uses, and keeps it in `base/firecracker-ci-vmlinux`. Those builds don't publish checksums, so the demo records the kernel's SHA-256 when it downloads it and checks it before every start.

**Logging in.** The serial console logs in as `GUEST_USER` (`debian` by default) automatically. The password is the same as the user name, and the user has no `sudo`. There's no SSH server, and only your machine can reach the VM. That's fine for a local demo, but **don't treat it as a production setup**.

**Networking.** On start, the host creates a TAP device called `fc-debian` with address `172.16.0.1/24`, and the guest gets `172.16.0.2` through the kernel command line. Because the address is passed at boot, you can change the addresses at the top of the script and they take effect on the next start without rebuilding. The script turns on IPv4 forwarding and adds an nftables table, `inet fc_debian`, that NATs the guest's traffic out through your default network interface. The guest can reach the internet, but it can't open connections to the host itself, so services such as the host's SSH server are off limits. It also can't reach `169.254.0.0/16`, where cloud providers serve instance metadata and credentials. To keep it off your LAN as well, add your private ranges to `GUEST_BLOCKED_NETS` at the top of the script. The table only filters traffic to and from the TAP device, so containers and other VMs on the host aren't affected. `stop` removes the TAP device and the table and puts IPv4 forwarding back the way it was. On hosts running Docker, Docker's own firewall rules can still block the guest's traffic.

**The jailer.** Firecracker never runs as root here. Each `start` builds a fresh jail in `jailer/firecracker/debian/root/` and hard-links the kernel and the disk into it, which is why `/var/lib/firecracker-data` has to be on one filesystem. The jailer adds the device nodes Firecracker needs (`/dev/kvm`, `/dev/net/tun` and `/dev/urandom`), moves into the jail inside new mount and PID namespaces, and switches to the system user `fc-debian`, which owns the disk and the TAP device. From there, Firecracker runs with no capabilities and its seccomp filter on, and it can see only the files in the jail. `stop` removes the jail, and `destroy` also removes the `fc-debian` user. The jailer also puts Firecracker in its own cgroup, `/sys/fs/cgroup/firecracker/debian`, capped at the guest's memory plus 256 MiB and at one more CPU than the guest has vCPUs. If your host doesn't offer cgroup v2 memory and CPU controllers, the demo warns you and starts without limits.

**The console.** The guest's serial output is written to `runtime/serial.log`, so the VM never stalls waiting for someone to read it. Anything running in the guest could flood that log, so a small helper caps it: once the file passes 16 MiB, it moves to `serial.log.1` and a new one starts. Firecracker's own log is capped the same way. Each log therefore uses at most about 32 MiB. `console` shows the end of that log and sends what you type through a FIFO. Ctrl+C goes to the guest, and Ctrl+] detaches you. The VM keeps running when you detach or close the terminal. `stop` asks the guest to shut down with `SendCtrlAltDel`. Older Firecracker releases reject that on aarch64, so there `stop` simply ends Firecracker.

### Settings

Set these as environment variables, for example `sudo DEBIAN_RELEASE=sid ./firecracker-demo-debian.sh create`. Most are read by `create`; the last two are read by `start`.

| Variable | Default | What it does |
| --- | --- | --- |
| `DEBIAN_RELEASE` | `stable` | release to install, by suite or codename (e.g. `sid`) |
| `DEBIAN_MIRROR` | `http://deb.debian.org/debian` | Debian mirror |
| `ROOTFS_SIZE_GB` | `10` | disk size; the image is sparse, so it only uses what's written |
| `GUEST_USER` | `debian` | console user |
| `GUEST_TIMEZONE` | `Etc/UTC` | guest time zone |
| `GUEST_DNS` | `1.1.1.1 8.8.8.8` | guest name servers |
| `GUEST_SETUP_SCRIPT` | none | your own script, run as root inside the guest at the end of `create` |
| `VCPU_COUNT` | `2` | number of vCPUs |
| `MEMORY_MB` | `2048` | memory in MiB (must be even) |

`GUEST_SETUP_SCRIPT` runs with network access and with `GUEST_USER` set, so you can use it to install extra packages, or tools for the console user with `runuser -u "$GUEST_USER" -- ...`.

### Where the files are

```text
/var/lib/firecracker-data/instances/debian/                (0700)
├── rootfs.ext4              the VM's disk (ext4, label debian-root, owned by fc-debian)
└── runtime/
    ├── serial.log, .1       guest console output, capped and cleared at each start
    ├── firecracker.log, .1  Firecracker's own log, capped the same way
    ├── jailer.log           jailer errors from startup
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

Firecracker's [production host setup guide](https://github.com/firecracker-microvm/firecracker/blob/main/docs/prod-host-setup.md) goes further than a demo needs. The VM shares the host's network namespace and has no network rate limits, the serial console stays on so you can log in (the guide suggests turning it off in production), and disk I/O isn't throttled.

## When something goes wrong

Both scripts stop at the first error. The installer stops when your system doesn't meet the requirements above, when a download fails or doesn't match its checksum, or when a binary turns out not to be a static executable for your machine or doesn't run.

The demo checks its settings before touching anything and won't overwrite an existing VM. It doesn't require any particular Firecracker release. If Firecracker rejects one of its settings at start, as an older release might, you'll see Firecracker's error with a suggestion to re-run the installer. A failed `create` or `start` cleans up after itself, removing the partial disk, the Firecracker process, the jail, its cgroup, the log helpers, the TAP device and the nftables table.

## Files in this repository

```text
.
├── README.md
├── LICENSE
├── install-firecracker.sh
└── firecracker-demo-debian.sh
```

## License

This project is separate from Firecracker, which is an independent open-source project with its own license.

This project is licensed under the [MIT License](LICENSE).
