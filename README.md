# arch-setup

Version 0.1 (2026-12-16). See CHANGELOG.md.

From an empty machine booted from the Arch ISO to the Mango setup: all packages
from the official repos (no AUR yet), btrfs snapshots before every update
(bootable from the GRUB menu), dotfiles stowed, `~/scripts` on PATH, and the own
Go tools (marks, mango-ctl) built from `~/Develop`; drift (Rust, optional media group) from `~/Develop/github/drift`.

```sh
iwctl                                   # station wlan0 connect <SSID>  (or plug in Ethernet)
git clone https://github.com/sagevik/arch-setup.git
cd arch-setup
./install.sh --dry-run                  # optional: show the plan, change nothing
./install.sh
```

Mode, disk, hostname, username, software, encryption (fresh mode) and passwords asked for at the start of install.
Software: **base** = the base install, optional groups chosen after the first login
(`arch-setup-apps`); **full** = everything, all optional groups installed during setup (their setup
steps, e.g. libvirt or the Jottacloud daemon, and anything that failed are offered by
`arch-setup-post` on the first login). Non-interactive: `--software base|full`.
Root gets the same password as the user.

## What it builds

| | |
|---|---|
| Disk | 1 GiB ESP at `/efi` + btrfs: `@` `/` (incl. `/boot`), `@home`, `@log`, `@pkg`, `@snapshots`. Optional encryption (asked in fresh mode, `--encrypt`): the btrfs sits in a LUKS2 container (PBKDF2 keyslots, `LUKS_ITER_TIME`); GRUB unlocks it (one passphrase at boot, **US keyboard layout**), a key file in the initramfs opens it for the kernel, so snapshot boots work as without encryption. Optional recovery key (shown once at install, not stored). Reinstall of an encrypted disk asks the passphrase, keeps the container and its keys |
| Boot | GRUB, 3 s menu, with an **Arch Linux snapshots** submenu (grub-btrfs) |
| Snapshots | snapper + snap-pac: pre/post pair around every pacman run, max 10. Kernels are inside `@`, so every snapshot boots its own kernel |
| Kernels | linux + linux-zen, default (busybox) initramfs + overlayfs hook for snapshot boots |
| Login | tty1 prompt (username + password) → Mango starts via `/etc/zsh/zlogin` |
| Packages | base install = `PACKAGE_GROUPS` (`config/packages/*.txt`): system, the Mango session and everything its autostart/keybinds/scripts use (browser, screenshots, clipboard history, notes with zk, fuzzel, ...), dev tools, printing, Syncthing + hardware packages. Optional groups (`config/packages/optional/`: audio production, media (incl. Spotify and drift), virtualization, dev extras (incl. Code - OSS), CLI/desktop extras, VPN (openconnect), backup (Jottacloud, paid subscription), compat libraries) are offered after the first login (full install: installed during setup): `arch-setup-apps`, whole groups or single packages (`p NUMBER` in the menu, `NAME:PKG,PKG` on the command line) |
| Services | NetworkManager, bluetooth, ufw (+ Syncthing LAN and libvirt bridge rules), avahi, CUPS, TLP (60/80 charge thresholds), paccache, reflector; libvirt sockets come with the virtualization group |
| User | XDG dirs (Desktop, Documents, Downloads, ...), `~/dots` stowed, Rust stable toolchain (`rustup default stable`), zsh plugins via `~/.config/zsh/install_zsh_plugins`, `~/scripts` (its `bin/` on PATH via `/etc/profile.d/arch-setup-path.sh`), marks + mango-ctl cloned to `~/Develop` and installed to `~/.local/bin`, zk-graph-view built in `~/Develop/zk-graph-view` (`cargo build --release`) and installed as `~/.local/bin/zk-graph`, nvim config in `~/Develop/nvim` (linked to `~/.config/nvim`), wallpapers in `~/Pictures/wallpapers` (a random one copied to `.current` for the first boot) |
| NVIDIA | Turing+ only: `nvidia-open-dkms nvidia-utils opencl-nvidia libva-nvidia-driver` + headers for each kernel + `pahole` (BTF, needed for the DKMS build); DKMS build checked per kernel (logs to `/var/log/arch-setup/nvidia-dkms-*` on failure); kms hook dropped, iGPU driver in `MODULES`; runtime D3 udev rule (+ `NVreg_DynamicPowerManagement=0x02` on Turing). Mango runs on the iGPU; both GPUs only when a display is on an NVIDIA output at login. `gpu-run`/`prime-run <app>` for offload. No lib32 (no multilib) |
| AUR | yay built from `aur.archlinux.org/yay.git`, then `config/packages/aur.txt` (dragon-drop) built with yay; a failed build is retried by `arch-setup-post`. During that step only, the user may run pacman without a password (`/etc/sudoers.d/99-arch-setup-aur`, removed right after). Optional groups can hold AUR packages too (backup: jotta-cli, compat libraries) |


## Phases

1. **install.sh (ISO)**: disk, `pacstrap`, fstab (without `subvolid=`), locale, user.
2. **setup.sh (chroot)**: steps `config packages nvidia groups files services boot dotfiles yay snapshots finish`.
   On failure the target stays mounted and the log is copied to
   `/mnt/var/log/arch-setup/install-failed.log`. Resume with
   `arch-chroot /mnt /opt/arch-setup/setup.sh --chroot` (finished steps are skipped).
3. **firstboot.sh (one-shot service)**: firewall, libvirt pool (only if libvirt is installed), baseline snapshot, report in `/var/log/arch-setup/firstboot.log`.

`setup.sh` also re-applies the config on an installed system:
`sudo /opt/arch-setup/setup.sh` or `sudo /opt/arch-setup/setup.sh --only dotfiles`.

## Restoring a snapshot

1. Reboot, open **Arch Linux snapshots** in GRUB, boot the snapshot (it runs writable in RAM via overlayfs).
2. If it works: `sudo arch-setup-rollback` (makes it the new `@`; the old root is kept as `@old_<timestamp>`).
3. Reboot. Later: `sudo arch-setup-cleanup-old-root`.

## Modes

- **fresh**: wipes the selected disk.
- **reinstall**: keeps `@home` and `@pkg`, renames the old root to `@old_<timestamp>`,
  recreates `@`, `@log`, `@snapshots`, reformats the ESP, and copies Wi-Fi/Bluetooth/
  CUPS/SSH host keys from the old root. An existing `~/dots` is moved to
  `~/dots-backup-<timestamp>` and cloned fresh.

## Configuration

| File | |
|---|---|
| `config/settings.conf` | shell, groups, locale, console font (empty = auto from the panel), ESP size, snapshot limit, GRUB timeout, package groups |
| `config/packages/*.txt` | installed groups; `aur.txt` = AUR packages (yay); `optional/` = arch-setup-apps groups |
| `config/repos.conf` | repos to clone/build (dots, scripts, marks, mango-ctl, nvim, wallpapers, zk-graph-view; drift is `optional`) |
| `config/stow-skip.txt` | dotfile packages never stowed |

Dotfiles: every top-level directory in `~/dots` is a stow package. If
`<pkg>_<hostname>` exists for this machine's hostname, it is stowed instead of
`<pkg>`; `<pkg>_<otherhost>` is skipped. Directories with no base `<pkg>` are
stowed as they are.

## System files from the dotfiles

Files that belong under `/etc` but are part of your personal setup (e.g. LibreWolf
policies) live in the dots repo under `system/`, mirroring their path:
`~/dots/system/etc/librewolf/policies/policies.json` -> `/etc/librewolf/policies/policies.json`.
`system_<hostname>/` adds host-specific ones. They are never stowed; the installer
copies them (root:root, 0644) after cloning the dots. After editing:
`sudo arch-setup-sysfiles` (`--diff` shows pending changes). Only `/etc` paths.

## When something fails during installation

Steps that can fail without breaking the system (NVIDIA DKMS build, yay, repo
clones/builds, Rust toolchain, zsh plugins, packages missing from the repos) only
warn. Each failure is recorded as a small retry script in
`/var/lib/arch-setup/pending/<id>.sh` and listed at the end of the install. On
login, Mango opens a terminal with `arch-setup-post`, which shows the items and
runs them (as you, sudo where needed): run all, one by one, later, or never ask
again (`arch-setup-post` still works by hand). Done items are removed; output goes
to `~/.local/state/arch-setup/post-install.log`. Install-time logs (DKMS
`make.log` per kernel etc.) are in `/var/log/arch-setup/`.

## Helpers

`arch-setup-verify` (report), `arch-setup-post` (retry failed install items), `arch-setup-snapshots` (list pacman pairs, `keep N`, `delete`, `create`, `limit`, `space`), `arch-setup-apps` (optional software groups), `arch-setup-update` (system update with snapshots, DKMS check), `arch-setup-vmpool` (libvirt pool), `arch-setup-rollback`, `arch-setup-cleanup-old-root`,
`arch-setup-printer` (adds the network printer);
`extras/archupdate`, `extras/snapshots` (fuzzel menu); `tools/test-vm.sh <iso>` (QEMU test VM).
