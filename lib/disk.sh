# shellcheck shell=bash
# Disk handling: fresh install (wipe) and reinstall (keep @home), with or
# without encryption.
#
# Layout:
#   p1  ESP, vfat, ${ESP_SIZE}   -> /efi   (GRUB EFI binary only)
#   p2  btrfs "archroot", flat subvolumes:
#       @ /  (incl. /boot, so snapshots contain the kernels)
#       @home /home   @log /var/log   @pkg /var/cache/pacman/pkg   @snapshots /.snapshots
#   Encrypted: p2 is LUKS2 "cryptroot" with the same btrfs inside
#   (/dev/mapper/cryptroot). /boot stays inside @, so GRUB unlocks the disk
#   (one passphrase prompt, US keyboard layout) and snapshot boots keep working.
#   A key file in the initramfs (itself inside the encrypted disk) unlocks it
#   again for the kernel without a second prompt. Keyslots use PBKDF2, the KDF
#   GRUB has supported longest (Argon2 only since GRUB 2.14).

MNT=/mnt
TOP=/run/arch-setup/top
CRYPT_NAME=cryptroot
KEYFILE=/etc/cryptsetup-keys.d/cryptroot.key   # in the installed system (and initramfs)
KEYFILE_TMP=/run/arch-setup/cryptroot.key      # on the ISO until copied to the target

# Disks that can be installed to (excludes the ISO medium, loop, zram, rom).
list_disks() {
    local iso_src iso_disk='' name size model type
    iso_src=$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)
    [[ -n $iso_src ]] && iso_disk=/dev/$(lsblk -no PKNAME "$iso_src" 2>/dev/null | head -n1)
    while read -r name size type model; do
        [[ $type == disk ]] || continue
        [[ $name == /dev/zram* || $name == /dev/loop* || $name == "$iso_disk" ]] && continue
        printf '%s  %s  %s\n' "$name" "$size" "${model:-}"
    done < <(lsblk -dpno NAME,SIZE,TYPE,MODEL)
}

# part_dev DISK N -> /dev/<partition N of DISK>
part_dev() {
    local disk=${1##*/} n=$2 d
    for d in /sys/block/"$disk"/"$disk"*; do
        [[ -f $d/partition && $(<"$d/partition") == "$n" ]] && { echo "/dev/${d##*/}"; return 0; }
    done
    return 1
}

# Find ESP and root on an existing install (sets ESP_PART ROOT_PART LUKS_PART ENCRYPT).
# An encrypted root is unlocked here (passphrase asked), so the checks can read @home.
probe_existing() {
    local NAME TYPE PARTTYPE FSTYPE line
    ESP_PART='' ROOT_PART='' LUKS_PART=''
    while read -r line; do
        eval "$line"
        [[ $TYPE == part ]] || continue
        if [[ ${PARTTYPE,,} == c12a7328-f81f-11d2-ba4b-00a0c93ec93b ]]; then ESP_PART=$NAME
        elif [[ -z $ROOT_PART && $FSTYPE == btrfs ]]; then ROOT_PART=$NAME
        elif [[ -z $LUKS_PART && $FSTYPE == crypto_LUKS ]]; then LUKS_PART=$NAME
        fi
    done < <(lsblk -Pnpo NAME,TYPE,PARTTYPE,FSTYPE "$DISK")
    [[ -n $ESP_PART ]] || die "No EFI system partition found on $DISK."
    if [[ -z $ROOT_PART && -n $LUKS_PART ]]; then
        ENCRYPT=1
        luks_unlock_existing
    fi
    [[ -n $ROOT_PART ]] || die "No btrfs (or LUKS) partition found on $DISK."
    [[ -n $LUKS_PART ]] || ENCRYPT=0
}

# ---------------------------------------------------------------- encryption
# Secrets are passed on stdin (--key-file=-), never as arguments, and the
# temporary key files live in /run (RAM on the ISO).

luks_unlock_existing() {   # opens $LUKS_PART as /dev/mapper/$CRYPT_NAME (asks the passphrase)
    local i ro=''
    (( DRY_RUN )) && ro=--readonly
    if [[ ! -e /dev/mapper/$CRYPT_NAME ]]; then
        info "$LUKS_PART is encrypted: unlocking it to reach @home"
        for i in 1 2 3; do
            LUKS_PASS=$(ask_secret "Disk passphrase for $LUKS_PART" 0)
            if printf '%s' "$LUKS_PASS" | cryptsetup open $ro --key-file=- "$LUKS_PART" "$CRYPT_NAME"; then break; fi
            warn "Wrong passphrase ($i/3)"
            (( i == 3 )) && die "Could not unlock $LUKS_PART."
        done
    fi
    ROOT_PART=/dev/mapper/$CRYPT_NAME
}

luks_add_key() {   # luks_add_key NEWKEYFILE [fast]: new keyslot, unlocked with $LUKS_PASS
    local kdf=(--pbkdf pbkdf2 --hash sha512 --iter-time "$LUKS_ITER_TIME")
    # A random 512-bit key file needs no key stretching (fast unlock in GRUB and initramfs).
    [[ ${2-} == fast ]] && kdf=(--pbkdf pbkdf2 --hash sha512 --pbkdf-force-iterations 1000)
    printf '%s' "$LUKS_PASS" | cryptsetup luksAddKey "${kdf[@]}" --key-file=- "$LUKS_PART" "$1"
}

make_keyfile() {   # random key file in $KEYFILE_TMP + its keyslot
    ( umask 077; mkdir -p "${KEYFILE_TMP%/*}"; head -c 64 /dev/urandom >"$KEYFILE_TMP" )
    luks_add_key "$KEYFILE_TMP" fast
    log "key file keyslot added (for the initramfs)"
}

luks_fresh() {   # luks_fresh PART: format, keyslots, open
    LUKS_PART=$1
    info "Encrypting $LUKS_PART (LUKS2, PBKDF2 ${LUKS_ITER_TIME} ms)"
    printf '%s' "$LUKS_PASS" | cryptsetup luksFormat --type luks2 --pbkdf pbkdf2 --hash sha512 \
        --iter-time "$LUKS_ITER_TIME" --label "$CRYPT_NAME" --batch-mode --key-file=- "$LUKS_PART"
    if [[ -n ${RECOVERY_KEY-} ]]; then
        local rk=${KEYFILE_TMP%/*}/recovery.tmp
        ( umask 077; mkdir -p "${rk%/*}"; printf '%s' "$RECOVERY_KEY" >"$rk" )
        luks_add_key "$rk"
        shred -u "$rk" 2>/dev/null || rm -f "$rk"
        log "recovery key keyslot added"
    fi
    make_keyfile
    printf '%s' "$LUKS_PASS" | cryptsetup open --key-file=- "$LUKS_PART" "$CRYPT_NAME"
    ROOT_PART=/dev/mapper/$CRYPT_NAME
}

# Reinstall: reuse the old system's key file when it still opens the disk
# (no new keyslot each time), else add a new one.
luks_reinstall_keyfile() {
    local old=$TOP/${OLD_ROOT:-none}$KEYFILE
    (( DRY_RUN )) && { log "reuse the key file of the old root or add a new keyslot"; return 0; }
    [[ -n ${LUKS_PASS-} ]] || LUKS_PASS=$(ask_secret "Disk passphrase for $LUKS_PART" 0)   # mapping was already open
    if [[ -f $old ]] && cryptsetup open --test-passphrase --key-file "$old" "$LUKS_PART" 2>/dev/null; then
        ( umask 077; mkdir -p "${KEYFILE_TMP%/*}"; cp "$old" "$KEYFILE_TMP" )
        log "reusing the key file of $OLD_ROOT"
    else
        make_keyfile
    fi
}

# Copy the key file into the target (before pacstrap: mkinitcpio puts it in the initramfs).
install_keyfile() {
    (( ${ENCRYPT:-0} )) || return 0
    (( DRY_RUN )) && { log "install key file $MNT$KEYFILE (mode 400)"; return 0; }
    install -d -m 700 "$MNT${KEYFILE%/*}"
    install -m 400 "$KEYFILE_TMP" "$MNT$KEYFILE"
    shred -u "$KEYFILE_TMP" 2>/dev/null || rm -f "$KEYFILE_TMP"
    LUKS_UUID=$(cryptsetup luksUUID "$LUKS_PART")
}

mount_top() { mkdir -p "$TOP"; mountpoint -q "$TOP" || mount -o subvolid=5 "$ROOT_PART" "$TOP"; }
umount_top() { mountpoint -q "$TOP" && umount "$TOP"; return 0; }

# Read-only checks for reinstall mode. Leaves the top level mounted.
check_reinstall() {
    probe_existing
    mount_top
    [[ -d $TOP/@home ]] || die "No @home subvolume on $ROOT_PART: refusing reinstall (use fresh mode)."
    OTHER_TOP=$(find "$TOP" -mindepth 1 -maxdepth 1 -printf '%f\n' | grep -vxE '@|@home|@log|@pkg|@snapshots|@old_.*' || true)
}

# Delete a subvolume and everything nested below it (deepest first).
delete_subvol_tree() {
    local path=$1 child
    [[ -d $path ]] || return 0
    while read -r child; do
        if [[ -n $child ]]; then delete_subvol_tree "$TOP/$child"; fi
    done < <(btrfs subvolume list -o "$path" 2>/dev/null | awk '{print $NF}' | sed 's|^<FS_TREE>/||')
    run btrfs subvolume delete "$path"
}

create_subvols() {
    local entry name
    for entry in "${SUBVOLS[@]}"; do
        name=${entry%%:*}
        [[ -d $TOP/$name ]] || run btrfs subvolume create "$TOP/$name"
    done
}

disk_fresh() {
    info "Partitioning $DISK (all data on it will be destroyed)"
    (( DRY_RUN )) || teardown   # a previous failed run may have left /mnt mounted
    run wipefs -af "$DISK"
    run sgdisk --zap-all "$DISK"
    local ptype=8304 pname=archroot
    if (( ${ENCRYPT:-0} )); then ptype=8309 pname=$CRYPT_NAME; fi
    run sgdisk -n "1:0:+${ESP_SIZE}" -t 1:ef00 -c 1:EFI \
               -n 2:0:0 -t "2:$ptype" -c "2:$pname" "$DISK"
    run partprobe "$DISK"; run udevadm settle
    if (( DRY_RUN )); then
        ESP_PART="${DISK}<1>" ROOT_PART="${DISK}<2>"
        if (( ${ENCRYPT:-0} )); then
            log "cryptsetup luksFormat (LUKS2, PBKDF2 ${LUKS_ITER_TIME} ms) $ROOT_PART, keyslots: passphrase${RECOVERY_KEY:+, recovery key}, key file"
            ROOT_PART=/dev/mapper/$CRYPT_NAME
        fi
        log "mkfs.fat $ESP_PART, mkfs.btrfs $ROOT_PART, subvolumes: ${SUBVOLS[*]}"
        return 0
    fi
    ESP_PART=$(part_dev "$DISK" 1) ROOT_PART=$(part_dev "$DISK" 2)
    if (( ${ENCRYPT:-0} )); then luks_fresh "$ROOT_PART"; fi
    mkfs.fat -F 32 -n EFI "$ESP_PART"
    mkfs.btrfs -f -L archroot "$ROOT_PART"
    mount_top
    create_subvols
}

disk_reinstall() {
    local ts; ts=$(date +%Y%m%d-%H%M%S)
    info "Reinstall: keeping @home and @pkg, replacing the system subvolumes"
    if [[ -d $TOP/@ ]]; then
        OLD_ROOT="@old_$ts"
        run mv "$TOP/@" "$TOP/$OLD_ROOT"
        log "old root kept as $OLD_ROOT (delete later with arch-setup-cleanup-old-root)"
    fi
    if (( ${ENCRYPT:-0} )); then luks_reinstall_keyfile; fi
    delete_subvol_tree "$TOP/@log"
    delete_subvol_tree "$TOP/@snapshots"
    create_subvols
    if [[ -n ${OTHER_TOP:-} ]]; then
        warn "Other top-level btrfs entries left untouched: $(echo "$OTHER_TOP" | tr '\n' ' ')"
    fi
    info "Reformatting ESP $ESP_PART"
    run mkfs.fat -F 32 -n EFI "$ESP_PART"
}

mount_target() {
    info "Mounting target at $MNT"
    local entry name path
    (( DRY_RUN )) && { log "mount subvolumes ${SUBVOLS[*]} and ESP at $MNT/efi"; return 0; }
    umount_top
    mount -o "$BTRFS_OPTS,subvol=/@" "$ROOT_PART" "$MNT"
    for entry in "${SUBVOLS[@]}"; do
        name=${entry%%:*} path=${entry#*:}
        [[ $name == @ ]] && continue
        mkdir -p "$MNT$path"
        mount -o "$BTRFS_OPTS,subvol=/$name" "$ROOT_PART" "$MNT$path"
    done
    mkdir -p "$MNT/efi"
    mount -o fmask=0077,dmask=0077 "$ESP_PART" "$MNT/efi"
    FS_UUID=$(blkid -s UUID -o value "$ROOT_PART")
}

teardown() {
    sync
    umount_top
    if mountpoint -q "$MNT"; then umount -R "$MNT"; fi
    if [[ -e /dev/mapper/$CRYPT_NAME ]]; then cryptsetup close "$CRYPT_NAME" || true; fi
    return 0
}
