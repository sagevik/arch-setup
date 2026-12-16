# Changelog

## 0.1 (2026-12-16)

version 0.1 tested on a ThinkPad P1 Gen 3.

- Installer from the Arch ISO: `./install.sh`, fresh or reinstall mode (keeps `@home`).
  Username, hostname and password are asked; nothing personal about the machine is stored in the repo.
- Disk: 1 GiB ESP at `/efi` + btrfs (`@`, `@home`, `@log`, `@pkg`, `@snapshots`), no encryption.
- Boot: GRUB with grub-btrfs snapshot menu; tty login starts Mango (`mango-session`, output in the journal).
- Snapshots: snapper + snap-pac pre/post on every pacman run (limit 10), baseline snapshot on first boot,
  `arch-setup-snapshots` (list, keep N, delete, create, limit), `arch-setup-rollback`.
- Base install: system, Mango session and everything its autostart/keybinds/scripts use, dev tools,
  printing, Syncthing, hardware packages (Intel/AMD, TLP 60/80 on laptops).
- NVIDIA (Turing+): nvidia-open-dkms for all kernels (pahole for the BTF step), iGPU-first session,
  hotplug on NVIDIA-wired ports, runtime D3, `gpu-run`.
- Optional software per machine after the first login: `arch-setup-apps` (audio production, media tools,
  Spotify, virtualization, dev/CLI/desktop extras, work VPN); re-runnable, skips what is installed.
- Failed install items are retried after the first login: `arch-setup-post`.
- Dotfiles: `~/dots` stowed with `<pkg>_<hostname>` variants; `/etc` files from `~/dots/system`
  (`arch-setup-sysfiles`); own repos cloned and built (scripts, marks, mango-ctl, nvim, wallpapers, drift).
- yay built from source, but no aur packages installed.

