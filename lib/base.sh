# shellcheck shell=bash
# Base system (runs on the ISO against $MNT): pacstrap, fstab, locale, user,
# reinstall carry-over and Wi-Fi import.

mkinitcpio_hooks() {   # mkinitcpio_hooks [overlay=0|1] [nvidia=0|1] [encrypt=0|1]
    # Arch default hooks (busybox initramfs). keyboard before autodetect so
    # external/docked keyboards work in the early shell. With the NVIDIA driver
    # the kms hook is dropped (it would put nouveau in the initramfs).
    local kms=" kms"; if (( ${2:-0} )); then kms=''; fi
    # encrypt: opens the LUKS root with the key file from the initramfs
    # (keymap before it, so a fallback passphrase prompt has the right layout).
    local crypt=''; if (( ${3:-0} )); then crypt=" encrypt"; fi
    local hooks="base udev keyboard autodetect microcode modconf$kms keymap consolefont block$crypt filesystems fsck"
    if (( ${1:-0} )); then hooks+=" grub-btrfs-overlayfs"; fi   # writable boots of read-only snapshots
    echo "$hooks"
}

write_mkinitcpio_conf() {   # write_mkinitcpio_conf ROOTPREFIX [overlay]
    # NVIDIA driver installed: no kms hook, so early KMS for the iGPU (which
    # drives the panel) comes from MODULES instead. nvidia stays out of the
    # initramfs; it loads from the root filesystem.
    local nv=0 modules='' enc=0 files=''
    if nvidia_installed "$1"; then nv=1; modules=${IGPU_DRIVER-}; fi
    # Encrypted root: the key file goes into the initramfs (mkinitcpio writes
    # the images with mode 600; /boot is inside the encrypted disk).
    if [[ -f $1$KEYFILE ]] || { (( DRY_RUN )) && (( ${ENCRYPT:-0} )); }; then enc=1 files=$KEYFILE; fi
    put "$1/etc/mkinitcpio.conf" 644 <<EOF
# Managed by arch-setup.
MODULES=($modules)
BINARIES=()
FILES=($files)
HOOKS=($(mkinitcpio_hooks "${2:-0}" "$nv" "$enc"))
EOF
}

write_vconsole() {   # write_vconsole ROOTPREFIX
    put "$1/etc/vconsole.conf" 644 <<EOF
KEYMAP=$KEYMAP
FONT=$CONSOLE_FONT
EOF
}

base_install() {
    info "Installing the base system"
    # Files read by mkinitcpio during pacstrap must exist first; pacman keeps
    # them and installs the package defaults as .pacnew.
    write_mkinitcpio_conf "$MNT" 0
    write_vconsole "$MNT"

    local pkgs
    mapfile -t pkgs < <(read_list "$ARCH_SETUP_ROOT/config/packages/pacstrap.txt")
    [[ -n $UCODE_PKG ]] && pkgs+=("$UCODE_PKG")
    run sed -i -E 's/^#?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
    run pacstrap -K "$MNT" "${pkgs[@]}"

    info "Writing fstab (without subvolid, so snapshot rollbacks keep booting)"
    if (( DRY_RUN )); then log "genfstab -U $MNT > $MNT/etc/fstab"; else
        genfstab -U "$MNT" | sed -E 's/,?subvolid=[0-9]+//' >"$MNT/etc/fstab"
    fi

    info "Basic system configuration"
    put "$MNT/etc/hostname" 644 <<<"$HOSTNAME_SET"
    put "$MNT/etc/hosts" 644 <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOSTNAME_SET.localdomain $HOSTNAME_SET
EOF
    run ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$MNT/etc/localtime"
    local loc
    for loc in "${LOCALES[@]}"; do
        run sed -i "s/^#\s*${loc//./\\.}/${loc}/" "$MNT/etc/locale.gen"
    done
    {
        echo "LANG=$LANG_DEFAULT"
        printf '%s\n' "${LC_OVERRIDES[@]}"
    } | put "$MNT/etc/locale.conf" 644
    run arch-chroot "$MNT" locale-gen
    run arch-chroot "$MNT" hwclock --systohc
    run arch-chroot "$MNT" systemd-machine-id-setup

    info "Creating user $USERNAME"
    if (( DRY_RUN )); then log "useradd $USERNAME (uid $USER_UID, shell $USER_SHELL, wheel)"; else
        if ! arch-chroot "$MNT" id "$USERNAME" >/dev/null 2>&1; then
            local mkhome=-m
            [[ -d $MNT/home/$USERNAME ]] && mkhome=-M   # reinstall: home already exists
            arch-chroot "$MNT" useradd "$mkhome" -u "$USER_UID" -U -G wheel -s "$USER_SHELL" "$USERNAME"
        fi
        # Root gets the same password for now, so emergency/rescue shells work while
        # the base install is being debugged.
        printf '%s:%s\nroot:%s\n' "$USERNAME" "$USER_PASS" "$USER_PASS" | arch-chroot "$MNT" chpasswd
    fi
    printf '%%wheel ALL=(ALL:ALL) ALL\n' | put "$MNT/etc/sudoers.d/10-wheel" 440
}

# Reinstall: bring machine state from the old root into the new one.
carry_over() {
    [[ -n ${OLD_ROOT:-} ]] || return 0
    info "Copying machine state from $OLD_ROOT"
    (( DRY_RUN )) && { log "copy Wi-Fi, Bluetooth, CUPS, SSH host keys, libvirt pools"; return 0; }
    mount_top
    local src=$TOP/$OLD_ROOT p
    for p in etc/NetworkManager/system-connections var/lib/bluetooth etc/cups/ppd etc/libvirt/storage; do
        if [[ -d $src/$p ]]; then
            mkdir -p "$MNT/$p"
            cp -a "$src/$p/." "$MNT/$p/"
            log "copied /$p"
        fi
    done
    [[ -f $src/etc/cups/printers.conf ]] && cp -a "$src/etc/cups/printers.conf" "$MNT/etc/cups/" && log "copied /etc/cups/printers.conf"
    if compgen -G "$src/etc/ssh/ssh_host_*" >/dev/null; then
        mkdir -p "$MNT/etc/ssh"; cp -a "$src"/etc/ssh/ssh_host_* "$MNT/etc/ssh/"; log "copied SSH host keys"
    fi
    chmod 600 "$MNT"/etc/NetworkManager/system-connections/* 2>/dev/null || true
    umount_top
}

# Convert the ISO's iwd networks into NetworkManager profiles.
import_iwd_wifi() {
    local f name ssid pass n=0
    for f in /var/lib/iwd/*.psk; do
        [[ -e $f ]] || continue
        name=$(basename "$f" .psk)
        if [[ $name == =* ]]; then   # iwd hex-encodes SSIDs with special characters
            ssid=$(printf '%b' "$(sed 's/../\\x&/g' <<<"${name#=}")")
        else
            ssid=$name
        fi
        pass=$(sed -n 's/^Passphrase=//p' "$f")
        [[ -n $pass ]] || pass=$(sed -n 's/^PreSharedKey=//p' "$f")
        [[ -n $pass ]] || continue
        put "$MNT/etc/NetworkManager/system-connections/${ssid//\//_}.nmconnection" 600 <<EOF
[connection]
id=$ssid
uuid=$(cat /proc/sys/kernel/random/uuid)
type=wifi

[wifi]
mode=infrastructure
ssid=$ssid

[wifi-security]
key-mgmt=wpa-psk
psk=$pass

[ipv4]
method=auto

[ipv6]
method=auto
EOF
        n=$((n + 1))
    done
    (( n )) && log "imported $n Wi-Fi network(s) from iwd"
    return 0
}
