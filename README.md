# arch-setup

From an empty machine booted from the Arch ISO to the full Mango setup:
snapshots before every update, bootable from the boot menu, and reinstalls that
keep `/home`.

```sh
iwctl                                   # station wlan0 connect <SSID>  (or plug in Ethernet)
pacman -Sy git                          # only if the ISO lacks git
git clone https://codeberg.org/sagevik/arch-setup.git
cd arch-setup
./install.sh --dry-run                  # optional: show the plan, change nothing
./install.sh
```

All questions come first (mode, disk, hostname, passphrases, optional repo
token). After a summary and a typed confirmation, it runs unattended.

## What it builds

| | |
|---|---|
| Disk | 6 GiB ESP at `/boot` + LUKS2 (`--no-encrypt` for none) + btrfs: `@` `/`, `@home`, `@log`, `@pkg`, `@snapshots` |
| Boot | Limine with a snapshots submenu (limine-entry-tool + limine-snapper-sync), 3 s timeout |
| Snapshots | snapper + snap-pac: a pre/post pair around every pacman run, max 10, all bootable |
| Kernels | linux + linux-zen, systemd initramfs, Norwegian keymap and a large console font at the LUKS prompt |
| Login | Encrypted: autologin on tty1 after unlock → Mango. Unencrypted: tty1 login prompt → Mango |
| GPU | Mango runs on the iGPU; the NVIDIA dGPU sleeps until `gpu-run <app>` (or `prime-run`) |
| User | packages, AUR (yay), own repos from `config/repos.conf`, dotfiles via stow (`<pkg>_<host>` variants) |

## Modes

- **fresh**: wipes the selected disk.
- **reinstall**: needs an existing install with this layout. It keeps `@home`
  and `@pkg`, renames the old root to `@old_<timestamp>`, recreates
  `@`, `@log` and `@snapshots`, and reformats the ESP. It copies Wi-Fi
  profiles, Bluetooth pairings, printer queues, SSH host keys and libvirt pool
  definitions from the old root. An existing `~/dots` is moved to
  `~/dots-backup-<timestamp>` and cloned fresh. Delete the old root once
  you're happy: `sudo arch-setup-cleanup-old-root`.

## Phases

1. **install.sh (ISO)**: disk, `pacstrap`, fstab (without `subvolid=`), locale, user.
2. **setup.sh (chroot)**: steps `config packages aur groups files services repos boot snapshots finish`.
   If a step fails, the target stays mounted. Fix the cause and resume:
   `arch-chroot /mnt /opt/arch-setup/setup.sh --chroot` (finished steps are skipped).
3. **firstboot.sh (one-shot service)**: firewall, libvirt pool `~/temp/vm-images`,
   baseline snapshot, report in `/var/log/arch-setup/firstboot.log`.

`setup.sh` also works on an installed system to re-apply the config:
`sudo /opt/arch-setup/setup.sh` or `sudo /opt/arch-setup/setup.sh --only repos,files`.

## After the first boot

- `arch-setup-verify` inside Mango: boot/snapshot/GPU/realtime/TLP checks, plus
  leftover references in `~/dots` and `~/scripts`.
- `ssh-keygen -t ed25519` and add the key to Codeberg/GitHub. Private repos
  skipped during install (no token) can then be cloned over SSH.
- `jotta-cli login`.
- `arch-setup-printer` at home adds the Brother printer (driverless IPP).

## Restoring a snapshot

Reboot, open **Snapshots** in the Limine menu, and boot the one you want. Check
that it works, then run `sudo limine-snapper-restore` and reboot. `extras/snapshots`
is a fuzzel menu for list, create and restore.

## Configuration

| File | |
|---|---|
| `config/settings.conf` | user, locale, ESP size, snapshot limit, charge thresholds, package groups |
| `config/hosts/<host>.conf` | per-host console font and extra package lists (`default.conf` for unknown hosts) |
| `config/packages/*.txt` | package groups; names missing from the repos are tried in the AUR |
| `config/packages/aur-*.txt` | AUR packages: `critical` must build, `optional` warns |
| `config/repos.conf` | own repos: URL, target, action (`stow`, `make`, `cargo`, `link:`, `clone`), `private` flag |
| `config/stow-skip.txt` | dotfile packages never stowed |

## Testing

`tools/test-vm.sh archlinux-x86_64.iso` boots the ISO in a UEFI QEMU VM with
the repo shared over 9p (see the script header). It needs `edk2-ovmf` on the host.

## Extras (copy into `~/scripts` if wanted)

- `extras/archupdate`: update for this setup (snap-pac snapshots, no timeshift/grub).
- `extras/snapshots`: fuzzel menu for snapshots.
