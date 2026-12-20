# shellcheck shell=bash
# Boot loader and snapshots, official repos only:
#   GRUB (ESP at /efi, kernels in /boot inside @) + grub-btrfs (snapshots submenu)
#   + snapper + snap-pac (pre/post snapshot around every pacman run).
# Because /boot is part of @, every snapshot contains its matching kernel.

overlay_hook_available() { [[ -e /usr/lib/initcpio/install/grub-btrfs-overlayfs ]]; }

grub_set() {   # grub_set KEY VALUE  (in /etc/default/grub)
    set_kv /etc/default/grub "$1" "$2"
}

grub_mkconfig() {
    # grub-mkconfig only replaces grub.cfg when it succeeds.
    run grub-mkconfig -o /boot/grub/grub.cfg || warn "grub-mkconfig failed, keeping the previous grub.cfg"
}

setup_boot() {
    info "Boot loader: GRUB (EFI at /efi)"
    findmnt -n /efi >/dev/null || die "/efi is not mounted"
    write_mkinitcpio_conf "" 0
    run mkinitcpio -P
    grub_set GRUB_TIMEOUT "$GRUB_TIMEOUT"
    grub_set GRUB_TIMEOUT_STYLE menu
    grub_set GRUB_CMDLINE_LINUX_DEFAULT "$KERNEL_CMDLINE"
    setup_grub_crypt
    # No GRUB_SAVEDEFAULT: it could make a snapshot entry the default boot.
    run grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=GRUB
    # Also install to the fallback path, in case the firmware drops the NVRAM entry.
    run grub-install --target=x86_64-efi --efi-directory=/efi --removable
    grub_mkconfig
}

# Encrypted root: GRUB unlocks the LUKS partition itself (cryptodisk; grub-install
# then builds the LUKS2 modules into its EFI image), the kernel line tells the
# encrypt hook which device to open and where the key file is. allow-discards:
# TRIM through dm-crypt (SSD health; reveals which blocks are unused).
luks_root_uuid() {
    local dev
    dev=$(cryptsetup status "$CRYPT_NAME" 2>/dev/null | awk '$1 == "device:" {print $2}')
    [[ -n $dev ]] && cryptsetup luksUUID "$dev"
}

setup_grub_crypt() {
    [[ -f $KEYFILE ]] || { grub_set GRUB_CMDLINE_LINUX ""; return 0; }
    local uuid=${LUKS_UUID:-}
    [[ -n $uuid ]] || uuid=$(luks_root_uuid || true)
    [[ -n $uuid ]] || die "Encrypted root, but the LUKS UUID is unknown (is /dev/mapper/$CRYPT_NAME open?)"
    info "Encrypted root: GRUB unlocks LUKS $uuid"
    grub_set GRUB_ENABLE_CRYPTODISK y
    grub_set GRUB_CMDLINE_LINUX "cryptdevice=UUID=$uuid:$CRYPT_NAME:allow-discards cryptkey=rootfs:$KEYFILE"
}

setup_snapshots() {
    info "Snapshots: snapper + snap-pac + grub-btrfs (max $SNAPSHOT_LIMIT)"
    if ! findmnt -no FSTYPE /.snapshots 2>/dev/null | grep -q btrfs; then
        warn "/.snapshots is not the mounted @snapshots subvolume; snapper may fail."
    fi
    if [[ ! -f /etc/snapper/configs/root ]]; then
        run install -Dm640 /usr/share/snapper/config-templates/default /etc/snapper/configs/root
    fi
    local kv
    for kv in SUBVOLUME=/ FSTYPE=btrfs ALLOW_GROUPS=wheel SYNC_ACL=yes \
              NUMBER_CLEANUP=yes NUMBER_MIN_AGE=0 "NUMBER_LIMIT=$SNAPSHOT_LIMIT" \
              "NUMBER_LIMIT_IMPORTANT=$SNAPSHOT_LIMIT" TIMELINE_CREATE=no TIMELINE_CLEANUP=yes \
              EMPTY_PRE_POST_CLEANUP=yes; do
        set_kv /etc/snapper/configs/root "${kv%%=*}" "${kv#*=}"
    done
    printf 'SNAPPER_CONFIGS="root"\n' | put /etc/conf.d/snapper 644
    run chmod 750 /.snapshots
    run chown :wheel /.snapshots

    # Installed last: from here on every pacman transaction is snapshotted.
    run pacman -S --needed --noconfirm grub-btrfs inotify-tools snap-pac

    if overlay_hook_available; then
        write_mkinitcpio_conf "" 1
        run mkinitcpio -P
    else
        warn "grub-btrfs-overlayfs hook not found: snapshot boots will be read-only."
    fi
    grub_mkconfig
    run systemctl enable snapper-cleanup.timer grub-btrfsd.service
}

# Runs on a booted system (firstboot or standalone setup.sh).
baseline_snapshot() {
    if snapper -c root list --columns description 2>/dev/null | grep -q 'arch-setup baseline'; then return 0; fi
    run snapper -c root create -d "arch-setup baseline"
    grub_mkconfig   # grub-btrfsd also does this when it sees the new snapshot
    return 0
}
