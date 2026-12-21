# Cloud Hypervisor Unattended Installer

An unattended installer for the latest stable [Cloud Hypervisor](https://github.com/cloud-hypervisor/cloud-hypervisor) release on the latest Debian and Debian derivatives such as Ubuntu, together with a small Alpine Linux VM demo.

The installer downloads the official static Cloud Hypervisor binary, checks the binary and the host, sets up KVM access, creates the data directories, and installs Cloud Hypervisor system-wide. The demo script creates a persistent 100 MiB Alpine Linux root filesystem and boots it directly with Cloud Hypervisor, using a kernel built from the Cloud Hypervisor Linux tree.

## Requirements

* The latest Debian or a Debian derivative (e.g. Ubuntu) with `apt-get`, x86_64 or aarch64
* Hardware virtualization enabled (Intel VT-x, AMD-V, or nested KVM)
* `/dev/kvm`, `/dev/net/tun`, and root privileges or `sudo`

The installer accepts any distribution whose `/etc/os-release` has `ID=debian` or `debian` in `ID_LIKE`. Before it installs a package or downloads Cloud Hypervisor, it checks the architecture, CPU virtualization support on x86_64, `/dev/kvm`, and TUN/TAP. If `/dev/net/tun` is missing, it tries to load the `tun` module and stops if the device is still missing. The demo needs TUN/TAP because it attaches a host TAP interface to the VM.

## What It Installs

The installer installs only the packages it needs, and only when they are missing: `acl`, `ca-certificates`, `curl`, `file`. The demo installs its own kernel build and networking packages (see below).

Cloud Hypervisor itself comes from the official static release asset for the host architecture, the pre-built binary that upstream's README recommends: `cloud-hypervisor-static` on x86_64 (the host needs `vmx` or `svm` in `/proc/cpuinfo` and `/dev/kvm`) or `cloud-hypervisor-static-aarch64` on AArch64 (the installer does not check the host page size).

## Installation

```bash
chmod +x install-cloud-hypervisor.sh
sudo ./install-cloud-hypervisor.sh
```

Run as a non-root user, the installer re-runs itself through `sudo`. It can't do that when it is piped into a shell, so pipe it into `sudo bash` instead. It needs root to manage the system-wide binary, the KVM permissions, the udev rule, and the data directories. Neither script takes arguments: `-h`, `--help` and `help` print a short usage text, and any other argument stops the script before it changes anything. The binary is installed to `/usr/local/bin/cloud-hypervisor` (`root:root`, `0755`), so it is on the normal `PATH`. Verify with `cloud-hypervisor --version`. The installer itself runs the binary as the target user.

The installer is safe to re-run, and a run that starts while another is in progress stops at once. Each run repeats the host checks, installs missing packages, looks up the latest stable release, sets up KVM permissions, creates the data directories if they are missing, and tests the installed binary. It downloads and replaces the binary only when a newer release exists, and it keeps an installed version that is newer than the latest release (a source build, say); `FORCE=1` reinstalls anyway. The new binary replaces the old one in one atomic rename.

Each release's README states a minimum host kernel, and a release can refuse to start VMs on an older kernel (v55.0 does). Releases before v55.0 call that version the recommended one, and the installer holds them to it all the same. If the host kernel is too old for the latest release, the installer installs the newest recent release that supports it and says so; if none does, it stops. The latest release is found through the `github.com/cloud-hypervisor/cloud-hypervisor/releases/latest` redirect, which needs no GitHub API call. The installer needs no token: its one API call, for the download's checksum, is anonymous.

## Data Directories

```text
/var/lib/cloud-hypervisor-data/   root:root 0755
├── base/                         root:root 0755   base VM images and reusable assets
├── instances/                    root:root 0700   VM-specific instance data
└── snapshots/                    root:root 0700   VM snapshots
```

## Target User and KVM

When run through `sudo`, both scripts take the target user from `SUDO_USER`; set `TARGET_USER` to the name or the user ID of another existing account. Run directly as root without `TARGET_USER`, they use root: the installer then gives no other user access to KVM, the demo builds the kernel and runs the VM as root, and both say so. The installer gives the target user access to KVM and runs the installed binary as that user. In the demo, that user owns the VM files, builds the kernel and runs the VM. Cloud Hypervisor is never placed in the user's home directory.

The installer checks that `/dev/kvm` exists and is a character device, and stops unless both root and the target user can open it for reading and writing. It creates the `kvm` group if needed, adds the target user to it, and on a host with udev writes `/etc/udev/rules.d/99-kvm.rules`, unless a file of that name already exists without this rule:

```text
KERNEL=="kvm", GROUP="kvm", MODE="0660"
```

It also tries to set an ACL entry on `/dev/kvm`, so that a shell the user already has open can use KVM at once. It tests the user's access before it sets that entry, so the access it reports comes from the user's groups. On a host with systemd's `uaccess` udev rule that entry does not last: the kernel sends an event for `/dev/kvm` when a VM starts or stops, and udev then rewrites the device's ACL without it. After that, a shell opened before the install needs a new login, or `newgrp kvm`, to get the `kvm` group. The installer says so on the run that adds the user to the group. The scripts are not affected, because they start the user's commands with the user's current groups.

## Release Download and Validation

The installer selects the static asset for the host architecture from the release it chose and downloads it over HTTPS, refusing any redirect to plain HTTP and giving up on a transfer that stalls. It then checks that the file is an ELF executable for the host architecture, checks static linking with `ldd` when available, and runs the binary as the target user before it replaces the installed one, so a download that can't run, or that exits with an error, leaves the existing installation as it was.

Cloud Hypervisor publishes no checksum file with its releases, but GitHub records a SHA-256 digest for each release asset. Before any of those checks, the installer reads that digest from GitHub's API and stops if the download does not match it. The API limits anonymous requests per IP address, and releases older than the feature have no digest; in both cases the installer says so and carries on. The digest comes from GitHub, as the binary does, so it catches a damaged download and not a compromised release. Beyond that, integrity rests on the official asset URL, the ELF, architecture and static-linking checks, and a successful run of `--version`.

## Alpine Linux Demo

`cloud-hypervisor-demo-alpine.sh` creates and boots an Alpine Linux VM (x86_64 hosts only) from the latest stable Alpine release. It shows direct kernel boot without firmware, a persistent ext4 root filesystem, virtio block and network devices, TAP networking with IPv4 NAT through the host, the API socket, serial-console access, and CPU and memory hotplug.

```bash
chmod +x cloud-hypervisor-demo-alpine.sh
sudo ./cloud-hypervisor-demo-alpine.sh
```

The script re-runs itself through `sudo` in the same way as the installer, and installs missing packages (`e2fsprogs`, `iproute2`, `nftables`, `git`, `gcc`, `make`, `libc6-dev`, `bc`, `bison`, `flex`, `perl`, `pkgconf`, `libssl-dev`, `libelf-dev`, `dwarves`, and others). Only one instance can run at a time. The VM runs in the foreground with its serial console attached to the terminal; run `poweroff` inside the VM to stop it. The demo keeps its files in a directory with mode `0700` that the target user owns. Root creates the directory and then reads and writes everything in it as the target user, so a link placed there cannot lead root to another file; the demo stops if the directory belongs to someone else or is writable by other users.

```text
/var/lib/cloud-hypervisor-data/test-alpine/
├── alpine-100m.raw              persistent 100 MiB ext4 root disk (label alpine-root)
├── vmlinux                      guest kernel
├── vmlinux.ref                  kernel release tag the guest kernel was built from
├── linux-cloud-hypervisor/      kernel source and build tree, kept between runs
└── ch-alpine.sock               API socket (passed via --api-socket)
```

**Root filesystem.** On the first run the demo reads the Alpine CDN's `latest-stable` release index to find the newest minirootfs, downloads it and its `.sha256` to a temporary directory, verifies it with `sha256sum -c`, configures the extracted files there, and builds the ext4 image from them with `mkfs.ext4 -d`, so the image is never mounted on the host. It writes the line `LABEL=alpine-root / ext4 defaults 0 1` to the guest's `/etc/fstab`; the kernel itself mounts the disk from `root=/dev/vda` on its command line, and the `apk` repositories are those of the Alpine release on the disk. A later run finds the disk and boots it as it is, without downloading or changing anything, so whatever the guest changed persists, a root password or a hostname included, while each run starts a new VM process. Delete `alpine-100m.raw` to get a fresh disk. The demo stops if the disk is attached to a loop device, or if it cannot find that out, because a VM that writes to an image mounted on the host damages it.

**Kernel.** Instead of Alpine's `linux-virt`, the demo builds a kernel from the newest `ch-release-v*` tag of the [Cloud Hypervisor Linux tree](https://github.com/cloud-hypervisor/linux) using `ch_defconfig`, and checks that the PVH entry point Cloud Hypervisor boots through is enabled and that virtio PCI, block, net, virtio-mem and ext4 are built in, so no initramfs is needed. The clone and the build run as the target user. Each run checks for a newer tag and rebuilds the kernel only when there is one. The rebuild uses the source tree kept from the last build, so it is incremental. The demo tries the tag lookup twice and waits at most 30 seconds for each try. If both fail, as on a host that is offline, it boots the kernel from an earlier run and says so; git never stops to ask for a login.

**VM configuration.** The VM boots with 1 vCPU and can grow to 4. It has 256 MiB of memory and room for 2 GiB more through virtio-mem hotplug, the 100 MiB disk, a TAP interface on 192.168.100.0/24, the serial port on the terminal, the virtio console disabled, and no firmware. Kernel command line:

```text
console=ttyS0,115200 root=/dev/vda rootfstype=ext4 rw init=/sbin/init
```

**Hotplug.** While the VM runs, resize it through the API socket from a second terminal, as the target user or root. Added memory shows up in the guest at once; an added CPU stays offline until the guest runs `echo 1 > /sys/devices/system/cpu/cpu<N>/online`:

```bash
curl --unix-socket /var/lib/cloud-hypervisor-data/test-alpine/ch-alpine.sock -X PUT -H 'Content-Type: application/json' -d '{"desired_vcpus": 4, "desired_ram": 1073741824}' http://localhost/api/v1/vm.resize
```

**Networking.** The host creates the TAP interface `ch-alpine` at `192.168.100.1/24`; the VM uses `192.168.100.2/24` with gateway `192.168.100.1` and DNS `1.1.1.1` and `8.8.8.8`. The host turns on IPv4 forwarding for the TAP interface and the outbound interface only, leaving the host-wide `net.ipv4.ip_forward` and the reverse-path filters as they are, and replaces an nftables table `ch_nat` that masquerades traffic from `192.168.100.0/24` through the normal outbound interface. The table has no filter rules, so a host firewall that drops forwarded packets still blocks the VM. Before it changes the host's network, the demo stops if the host already has a route in `192.168.100.0/24`; a wider route that contains that network only gets a note. On a host with no route to the internet it starts the VM without outbound access. It tries to turn off TAP TX checksum offload when `ethtool` is installed. When the VM exits or the script is interrupted, the demo removes `ch-alpine` and `ch_nat` and sets the outbound interface's forwarding back to its earlier value; if a run is killed before it can do that, or the restore fails, the next run does it. While the VM runs, inspect them with `ip addr show ch-alpine` and `sudo nft list table ip ch_nat`.

**Init and console.** BusyBox is the init (`/sbin/init -> /bin/busybox`). A minimal `/etc/inittab` remounts root read/write, mounts `/proc`, `/sys`, `/dev`, and `/run`, sets the hostname (`alpine-ch` at first), brings up `lo`, configures `eth0`, starts shells on `ttyS0` (the primary console) and `tty1`, and unmounts the filesystems at shutdown. It is written when the disk is created, so an existing disk keeps the `inittab` it has.

**Root account.** The demo creates the disk with an empty root password on purpose (`root::`), and the console shells start without a login. That suits a throwaway local demo but **is not appropriate for a production VM**. Do not expose the VM to an untrusted network without authentication and access controls.

## Useful Verification Commands

```bash
cloud-hypervisor --version                               # Cloud Hypervisor
ls -l /dev/kvm                                           # KVM
ls -l /dev/net/tun                                       # TUN/TAP
ip addr show ch-alpine                                   # demo TAP interface
sudo nft list table ip ch_nat                            # NAT rules
sudo ls -la /var/lib/cloud-hypervisor-data/test-alpine/  # demo directory
```

## Safety and Failure Handling

Both scripts use `set -euo pipefail`. The installer stops when another run is in progress, and on an unsupported distribution or architecture, missing hardware virtualization, a missing or inaccessible `/dev/kvm`, a missing `/dev/net/tun`, a required package that can't be installed, an unexpected answer to the release lookup, a missing release asset, a download that does not match GitHub's SHA-256 digest, a file that is not an ELF binary, an architecture mismatch, or a binary that does not run.

The demo stops on a non-x86_64 host, when `/dev/kvm` or `/dev/net/tun` is missing, when another instance is running, when the VM directory belongs to another user or is writable by others, when the disk is attached to a loop device or the target user cannot read and write it, when a download or the Alpine release lookup fails, when the kernel tag lookup fails and there is no kernel from an earlier run, when the checksum does not match, when creating the disk, installing a package or building the kernel fails, when the target user cannot open `/dev/kvm`, when the host already has a route in the demo's network or its routes cannot be read, or when network setup fails.

## Project Files

```text
.
├── .github/
│   ├── dependabot.yml               # Weekly updates for the workflows' actions
│   └── workflows/
│       ├── lint.yml                 # Runs shellcheck on the scripts
│       └── vm-cycle.yml             # Runs the test below on a GitHub runner, on each pull request and weekly
├── LICENSE
├── README.md
├── install-cloud-hypervisor.sh      # The installer
├── cloud-hypervisor-demo-alpine.sh  # The Alpine Linux VM demo
└── tests/
    └── install-and-vm-cycle.sh      # Runs the installer and the VM's whole cycle, and checks each step
```

## Result

A successful installation reports something like:

```text
============================================================
 Cloud Hypervisor installed successfully
============================================================

Architecture     : x86_64
Version          : <version>
Kernel           : <kernel>
KVM Status       : read/write for <user>
TUN/TAP          : verified
Binary           : /usr/local/bin/cloud-hypervisor
Data Directory   : /var/lib/cloud-hypervisor-data
Base Images      : /var/lib/cloud-hypervisor-data/base
Instances        : /var/lib/cloud-hypervisor-data/instances
Snapshots        : /var/lib/cloud-hypervisor-data/snapshots
```

## License

This project is licensed under the [MIT License](LICENSE). It is not part of Cloud Hypervisor, which is an independent open-source project; see upstream for its license terms.
