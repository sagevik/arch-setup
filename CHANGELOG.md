# Changelog

## Unreleased

- `arch-setup-update`: system update for this layout (repo + AUR updates, Arch news since the
  last update, snap-pac snapshot numbers shown, DKMS check per kernel with rebuild, reboot notice,
  .pacnew/.pacsave, failed units, bar refresh). `--check` gives the quickshell bar its counts.
  `extras/archupdate` now just calls it.
- Logout from Mango (clean quit) ends the tty1 login shell too; a crash still leaves the shell.
- `qt6-svg` in the base install (quickshell bar icons).
- `drift` is stowed again (its directory is now the drift player config).
- `~/.local/share/applications` is created before stowing.
- repos.conf action `run:<command>`; the scripts repo runs `apps/install.sh apps` after cloning, so the
  web app launchers (discord, chatgpt, ...) get their desktop entries.
- zk-graph-view (base install, next to zk): cloned from `https://github.com/sagevik/zk-graph-view.git` to
  `~/Develop/zk-graph-view`, `cargo build --release`, then `install -Dm755 target/release/zk-graph
  ~/.local/bin/zk-graph`.
- dots and scripts are cloned from GitHub (`github.com/sagevik/{dots,scripts}.git`); origin is then set to
  SSH (`git@github.com:sagevik/...`) via the new repos.conf flag `remote=<url>`. Re-runs pull over HTTPS.
- `zathura-pdf-mupdf` instead of `zathura-pdf-poppler` (EPUB for the ebook script); `python` in the base
  install (lwapp's link handoff host).
- `conky` in the base install: the dots' `conky` package holds a keybinding cheat sheet
  (`~/.config/conky/conky.conf`), started from Mango's autostart.
- AUR in the base install: only `dragon-drop` (`config/packages/aur.txt`), built with yay in the `yay`
  step right after yay itself. yay runs as the user; for that step only a sudoers drop-in lets the user run
  pacman without a password (removed right after, and by firstboot if setup.sh died). Failed builds become
  an `arch-setup-post` item. `config/packages/later/` removed; pavucontrol stays the official package
  (no pavucontrol-gtk3).
- `arch-setup-apps`: packages not in the official repos are built from the AUR with yay; new
  `<group>.user` hook runs as the user after the root `.post` hook.
- New optional groups: `backup` (jotta-cli, AUR; Jottacloud is a paid subscription service):
  `loginctl enable-linger <user>` so jottad starts at boot, then `run_jottad` as the user; log in with
  `jotta-cli login`. `compat-libs` (libpng12, AUR).
- Optional group `work-vpn` renamed `vpn` (title "VPN"): `openconnect` itself (several VPN protocols)
  plus `globalprotect-openconnect` (GlobalProtect GUI with SAML login).
- Optional groups: `spotify` merged into `media-tools`, renamed `media` (title "Media"); `code`
  (Code - OSS) added to `dev-extras`.
- `arch-setup-apps` installs single packages of a group: `p NUMBER` in the menu opens the group's
  package list (with descriptions), `NAME:PKG,PKG` on the command line, `--list NAME` shows a group.
  The `.post` hooks of audio-production and virtualization only act when their packages are installed.
- `config/stow-skip.txt`: rofi, swaync and x removed (packages deleted from the dots).
- Optional disk encryption (fresh mode: question or `--encrypt`/`--no-encrypt`): LUKS2 root partition
  (PBKDF2, `LUKS_ITER_TIME` in settings.conf), GRUB unlocks it (`GRUB_ENABLE_CRYPTODISK`, one
  passphrase, US layout: passphrases with other characters are flagged), key file
  `/etc/cryptsetup-keys.d/cryptroot.key` in the initramfs (`encrypt` hook, `cryptdevice=...:allow-discards`),
  optional recovery key shown once. Snapshot boots unchanged (/boot stays inside @). Reinstall detects
  the LUKS partition, asks the passphrase, keeps the container and reuses the old key file.
  `arch-setup-verify` checks GRUB, hook, key file and initramfs permissions.
- Install choice "software": `base` (as before: optional groups after the first login) or `full`
  (everything: all optional groups installed in the new setup step `optional`, official, AUR and git
  repos). In a full install the groups' setup hooks run from the `optional-setup` item on the first
  login (`arch-setup-apps --setup ...`), and each group with failures gets an `optional-<group>` item.
  Stored as `SOFTWARE` in `state/install.env`; `install.sh --software`, `setup.sh --software`.
- drift moved from the base install to the optional `media` group. Optional groups can list git repos
  (`repo:<name>`, a repos.conf entry with the new `optional` flag): arch-setup-apps clones and builds
  them like the installer does (drift: `cargo install` into `~/.cargo/bin`).
- Fix: without `~/.config/zsh` (e.g. dots clone failed) the zsh plugin step stopped the installer
  (`find | head` under pipefail) instead of warning and skipping.
- `arch-setup-verify` checks the AUR packages and that the installer's sudoers drop-in is gone.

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

