# shellcheck shell=bash
# Boot loader (Limine + limine-entry-tool) and snapshots (snapper + snap-pac +
# limine-snapper-sync). Bootable snapshots live on the ESP, so it is sized for it.

# Fill in install.env values when running on an installed system.
derive_boot_env() {
    [[ -n ${ESP_PART-} && -n ${FS_UUID-} ]] && return 0
    local src
    ESP_PART=$(findmnt -no SOURCE /boot)
    DISK=/dev/$(lsblk -no PKNAME "$ESP_PART" | head -n1)
    ESP_PARTNUM=$(<"/sys/class/block/${ESP_PART##*/}/partition")
    src=$(findmnt -no SOURCE / | sed 's/\[.*//')
    FS_UUID=$(blkid -s UUID -o value "$src")
    if [[ $src == /dev/mapper/* ]]; then
        ENCRYPT=1
        ROOT_PART=$(cryptsetup status "${src##*/}" | awk '/device:/ {print $2}')
        LUKS_UUID=$(cryptsetup luksUUID "$ROOT_PART")
        MAPPER=${src##*/}
    else
        ENCRYPT=0 ROOT_PART=$src LUKS_UUID=''
    fi
}

overlay_hook_available() { [[ -e /usr/lib/initcpio/install/sd-btrfs-overlayfs ]]; }

write_limine_defaults() {
    local cmdline; cmdline=$(kernel_cmdline)
    printf '%s\n' "$cmdline" | put /etc/kernel/cmdline 644
    put /etc/default/limine 644 <<EOF
# Managed by arch-setup (limine-entry-tool + limine-snapper-sync settings).
ESP_PATH="/boot"
KERNEL_CMDLINE[default]="$cmdline"
ENABLE_UKI=no
FIND_BOOTLOADERS=no

# limine-snapper-sync
MAX_SNAPSHOT_ENTRIES=$SNAPSHOT_LIMIT
LIMIT_USAGE_PERCENT=85
SNAPPER_CONFIG_NAME="root"
ROOT_SUBVOLUME_PATH="/@"
ROOT_SNAPSHOTS_PATH="/@snapshots"
TERMINAL="foot"
TERMINAL_ARG="-e"
EOF
}

# Only the 'default' preset: fallback images would double ESP usage per snapshot.
drop_fallback_presets() {
    local p
    for p in /etc/mkinitcpio.d/*.preset; do
        [[ -e $p ]] || continue
        run sed -i -E "s/^PRESETS=.*/PRESETS=('default')/; /^fallback_/d" "$p"
    done
    run rm -f /boot/initramfs-*-fallback.img
}

ensure_limine_timeout() {
    local conf=/boot/limine.conf
    [[ -f $conf ]] || return 0
    if grep -q '^timeout:' "$conf"; then
        run sed -i -E "s/^timeout:.*/timeout: $LIMINE_TIMEOUT/" "$conf"
    else
        run sed -i "1i timeout: $LIMINE_TIMEOUT" "$conf"
    fi
}

# Fallback if limine-entry-tool is missing: static entries, no snapshot menu.
manual_limine() {
    local k cmdline; cmdline=$(kernel_cmdline)
    run install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI
    run install -Dm644 /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
    {
        echo "timeout: $LIMINE_TIMEOUT"
        for k in "${KERNELS[@]}"; do
            [[ -e /boot/vmlinuz-$k ]] || continue
            printf '\n/Arch Linux (%s)\n    protocol: linux\n    path: boot():/vmlinuz-%s\n' "$k" "$k"
            printf '    cmdline: %s\n    module_path: boot():/initramfs-%s.img\n' "$cmdline" "$k"
        done
    } | put /boot/limine.conf 644
    if ! efibootmgr | grep -q 'Limine'; then
        run efibootmgr --create --disk "$DISK" --part "$ESP_PARTNUM" --label Limine \
            --loader '\EFI\limine\BOOTX64.EFI'
    fi
}

setup_boot() {
    info "Boot loader: Limine"
    derive_boot_env
    local overlay=0; overlay_hook_available && overlay=1
    (( overlay )) || warn "sd-btrfs-overlayfs hook not found: snapshot boots will be read-only."
    write_mkinitcpio_conf "" "$overlay"
    drop_fallback_presets
    write_limine_defaults
    if have limine-install && have limine-update; then
        run limine-install
        run limine-update
    else
        warn "limine-entry-tool not available: installing static Limine entries without a snapshot menu."
        run mkinitcpio -P
        manual_limine
    fi
    ensure_limine_timeout
}

setup_snapshots() {
    info "Snapshots: snapper + snap-pac (max $SNAPSHOT_LIMIT, listed in the Limine menu)"
    if ! findmnt -no FSTYPE /.snapshots 2>/dev/null | grep -q btrfs; then
        warn "/.snapshots is not the mounted @snapshots subvolume; snapper may fail."
    fi
    local tpl=/usr/share/snapper/config-templates/default
    if [[ ! -f /etc/snapper/configs/root ]]; then
        run install -Dm640 "$tpl" /etc/snapper/configs/root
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
    # snap-pac last: from now on every pacman transaction is snapshotted.
    run pacman -S --needed --noconfirm snap-pac
    run systemctl enable snapper-cleanup.timer
    run systemctl disable snapper-timeline.timer 2>/dev/null || true
    if systemctl cat limine-snapper-sync.service >/dev/null 2>&1; then
        run systemctl enable limine-snapper-sync.service
    else
        warn "limine-snapper-sync.service not found: snapshots will not appear in the boot menu."
    fi
}

# Runs on a booted system (firstboot or standalone setup.sh).
baseline_snapshot() {
    if snapper -c root list --columns description 2>/dev/null | grep -q 'arch-setup baseline'; then return 0; fi
    run snapper -c root create -d "arch-setup baseline"
    have limine-snapper-sync && run limine-snapper-sync
    return 0
}
