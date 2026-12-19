# Spejder — Hardware Provisioning Runtime

> *Spejder* (Danish: scout/ranger) — sent ahead to gather intelligence and report back.

A minimal, stateless, multi-architecture provisioning runtime built on Debian Trixie.
Boots via iPXE, collects hardware inventory, and uploads it to a deployment share.
No persistent storage. No installer. No nonsense.

---

## What it does

1. Boots via PXE/iPXE into a fully self-contained initramfs
2. Waits for a routable network interface (rejects APIPA and loopback)
3. Collects a comprehensive hardware inventory as a JSON file named by MAC address
4. Drops to an autologin shell on tty1
5. Operator runs `spejder-report.sh`, enters the applet's address, and reports the inventory over HTTP to `spejder-server` on the Ansible node

The Ansible-node applet (`server/spejder-server`) receives each inventory, classifies the hardware, and offers to write a per-MAC iPXE autodeploy stanza into the boot server's `autodeploy/` directory — which the existing boot menu already chains before falling through to the interactive menu. Nothing is done to a machine without the operator choosing it.

---

## Architectures

| Architecture | Kernel | Status |
|---|---|---|
| `amd64` | 6.12.73+deb13-amd64 | ✅ Supported |
| `arm64` | 6.12.73+deb13-arm64 | ✅ Supported |

---

## Collected inventory

`hwcollect.sh` gathers the following and assembles them into a single JSON file at `/root/inventory/<MAC>.json`:

| Field | Source |
|---|---|
| Hostname | `hostname` |
| Kernel | `uname -a` |
| Primary MAC + IP | `ip route` / `ip addr` |
| Network interfaces | `ip -j addr` |
| Block devices | `lsblk -J` |
| PCI devices | `lspci -mm` |
| USB devices | `lsusb` |
| DMI/SMBIOS data | `dmidecode` |
| NVMe inventory | `nvme list` |
| IPMI/BMC FRU data | `ipmitool fru print` |
| RAID status | `/proc/mdstat` |
| SMART data | `smartctl -a` |

Missing tools or absent hardware produce empty fields rather than aborting the run.

---

## Repository layout

```
.
├── .github/
│   └── workflows/
│       ├── build.yml        # Builds initramfs for both arches
│       └── preflight.yml    # Warms caches, commits kernel debs to sources/
├── build/
│   ├── build_packages.txt   # Packages for the CI build environment only
│   ├── initrd_packages.txt  # Packages installed inside the initramfs
│   └── shared_packages.txt  # Packages needed in both contexts
├── ipxe/
│   └── discovery.ipxe       # iPXE boot menu entry
├── overlay/
│   ├── etc/                 # Configuration overlaid into the rootfs
│   │   ├── apt/sources.list
│   │   ├── default/locale
│   │   ├── modprobe.d/      # autofs4 alias, etc.
│   │   ├── ssh/sshd_config.d/10-appliance.conf
│   │   └── systemd/
│   │       ├── network/20-wired.network
│   │       └── system/
│   │           ├── getty@tty1.service.d/autologin.conf
│   │           ├── hwcollect.service
│   │           └── spejder-report.service
│   └── usr/local/bin/
│       ├── hwcollect.sh     # Hardware inventory collector
│       └── spejder-report.sh # Interactive HTTP reporter (posts to the applet)
├── server/
│   └── spejder-server.ps1   # Operator applet (pwsh Core): HTTP ingest + onboarding TUI
├── shared/
│   └── locale.gen           # Single source of truth for locale generation
│                            # (en_GB, da_DK, de_DE — everyone else can whistle)
└── sources/
    ├── *.deb                # Kernel debs committed by preflight.yml
    └── firmware-*/          # Firmware deb cache (gitignored, populated by preflight)
```

---

## Getting started

### Prerequisites

This repo uses [Git LFS](https://git-lfs.github.com) to store kernel `.deb` files
in `sources/`. Without LFS installed you'll get pointer files instead of the actual
binaries and the build will fall back to downloading them.

On Debian/Ubuntu:
```bash
sudo apt-get install git-lfs
git lfs install
```

On macOS:
```bash
brew install git-lfs
git lfs install
```

Fresh clone:
```bash
git clone https://github.com/knightmare2600/Spejder
cd Spejder
git lfs pull
```

---

## Build

Run **Preflight Cache Warmer** manually via Actions → `preflight.yml` → Run workflow.

This downloads the kernel debs for both arches, commits them to `sources/`, and
pre-warms the firmware and apt package caches. Takes ~15 minutes but only needs
running when you want to deliberately refresh cached artefacts.

### Normal build

Run **Build Provisioning Runtime** via Actions → `build.yml` → Run workflow.

With warm caches this is significantly faster — the kernel deb comes from `sources/`
in the repo, firmware and apt packages restore from cache, and only overlay changes
and final image assembly need to happen fresh.

### Cache layers

| Layer | Cache key | What it saves |
|---|---|---|
| Kernel `.deb` | committed to `sources/` | ~60MB download, eliminates mirror dependency |
| Firmware debs | hash of `initrd_packages.txt` | ~30MB download |
| Rootfs apt packages | hash of package lists | ~200–400MB download |
| Build host apt | hash of build package lists | ~150MB download |

### Build outputs

| File | Description |
|---|---|
| `initramfs-amd64.cpio.gz` | amd64 initramfs image |
| `initramfs-arm64.cpio.gz` | arm64 initramfs image |
| `linux-image-*.deb` | Pinned kernel package for each arch |
| `installed-manifest.txt` | Full `dpkg -l` output baked into the image at `/root/` |

---

## Boot

Point your iPXE server at `ipxe/discovery.ipxe`. The kernel line uses:

```
console=ttyS0,115200 console=tty0 rw net.ifnames=0 biosdevname=0
```

`net.ifnames=0` and `biosdevname=0` guarantee the primary NIC is always `eth0`,
which `systemd-networkd` picks up via `overlay/etc/systemd/network/20-wired.network`
(`Name=eth*`, DHCP=yes, DNS via Cloudflare and Quad9).

---

## Runtime operation

Once booted:

```
# Hardware collection runs automatically after network-online.target
# Check status:
systemctl status hwcollect.service

# View collected inventory:
ls /root/inventory/
cat /root/inventory/<MAC>.json | jq .

# Report to the onboarding applet:
spejder-report.sh
# → waits for hwcollect to finish
# → prompts for the spejder-server host/IP (the Ansible node) and port
# → probes /health, then POSTs each inventory JSON to /inventory
```

The scout's resolver is Cloudflare/Quad9 (`20-wired.network`), so internal names
do not resolve on a booted scout — the operator enters the applet's IP directly.
No credentials: this is a plain HTTP POST on the internal onboarding network.

---

## Onboarding (operator host)

`server/spejder-server.ps1` is a module-free **PowerShell Core** applet with two
modes, run on the operator / build-environment host (macOS, Linux or Windows —
pwsh Core is the one runtime the estate standardises on everywhere, so there is
a single cross-platform script and no Python dependency). Start it by hand when
you are ready to onboard hardware. It need not run on the boot server — only
`onboard` touches the web root, and only when writing an autodeploy file.

```bash
# 1. Receive inventory from the booted scouts:
pwsh server/spejder-server.ps1 serve -ListenIP 192.168.139.20
# → -ListenIP is required and must be a local IPv4; the applet validates it
#   against this host's interfaces and binds that one interface only (not all).
#   Run with no -ListenIP to list the available addresses and their interfaces.
# → listens on <ip>:8080, writes each POST to inventory/<MAC>.json (gitignored)
# → -Port / -InventoryDir override the defaults

# 2. Classify and offer deployment (in another shell, or after Ctrl-C):
pwsh server/spejder-server.ps1 onboard -AutodeployDir /path/to/bootstrap/web/autodeploy
# → lists each discovered node with vendor, CPU, RAM, NICs, disks, BMC
# → suggests a profile (Proxmox VE / PBS / pfSense) from the facts
# → C: write autodeploy/<MAC>.ipxe   P: print the stanza   R: remove it
```

**`-AutodeployDir` must point at the web-served `autodeploy/` directory**, i.e. the
one under the same web root `menu.ipxe`'s `${boot-url}` serves — otherwise a written
file is not reachable by the booting box and nothing deploys. The default
(`<script dir>/autodeploy`) is only correct when the applet runs from inside that
web root; when onboarding from elsewhere, pass the path explicitly. The canonical
boot-server layout is the `example_music_infra` repo
(<https://github.com/knightmare2600/example_music_infra>): the script sits in
`bootstrap/`, the web root is `bootstrap/web/`, and the target is
`bootstrap/web/autodeploy/`.

The boot menu (`bootstrap/web/menu.ipxe`) already chains
`autodeploy/${mac:hexhyp}.ipxe` before falling through to the interactive menu,
so a written file deploys that one box on its next PXE boot and no other. The
stanzas reuse the existing per-OS installer entries verbatim — Spejder does not
reimplement any installation path.

**No autonomous handoff.** Writing and removing autodeploy files are both explicit
operator actions. Remove a box's file once it is installed (option `R`) — a
`klargoring` install boots with `no-reboot` and halts, so it will not loop, but
leaving the file means it redeploys on the next PXE boot.

---

## Colour scheme

All console output uses the Solarized dark palette, chosen specifically for
**deuteranopes** (red/green colour blindness) and low-contrast visibility:

| Colour | Meaning |
|---|---|
| Cyan | Informational |
| Green | Success / OK |
| Yellow | Warning |
| Orange (burnt) | Non-fatal error |
| Red | Fatal error |

---

## Acknowledgements

Built on [Debian Trixie](https://www.debian.org/), [systemd](https://systemd.io/),
and [iPXE](https://ipxe.org/).
Inspired by the [Tinkerbell Hook](https://github.com/tinkerbell/hook) project.
Built at [github.com/knightmare2600/Spejder](https://github.com/knightmare2600/Spejder).
