# shellcheck shell=bash
# Disk handling: fresh install (wipe) and reinstall (keep @home).
#
# Layout:
#   p1  ESP, vfat, ${ESP_SIZE}            -> /boot
#   p2  LUKS2 "cryptroot" (or plain)      -> btrfs, flat subvolumes:
#       @ /   @home /home   @log /var/log   @pkg /var/cache/pacman/pkg   @snapshots /.snapshots

MNT=/mnt
TOP=/run/arch-setup/top
MAPPER=cryptroot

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

# Find ESP and root partitions on an existing install (sets ESP_PART ROOT_PART ENCRYPT).
probe_existing() {
    local NAME TYPE PARTTYPE FSTYPE line
    ESP_PART='' ROOT_PART=''
    while read -r line; do
        eval "$line"
        [[ $TYPE == part ]] || continue
        if [[ ${PARTTYPE,,} == c12a7328-f81f-11d2-ba4b-00a0c93ec93b ]]; then ESP_PART=$NAME
        elif [[ -z $ROOT_PART && ( $FSTYPE == crypto_LUKS || $FSTYPE == btrfs ) ]]; then
            ROOT_PART=$NAME
            ENCRYPT=0; [[ $FSTYPE == crypto_LUKS ]] && ENCRYPT=1
        fi
    done < <(lsblk -Pnpo NAME,TYPE,PARTTYPE,FSTYPE "$DISK")
    [[ -n $ESP_PART ]] || die "No EFI system partition found on $DISK."
    [[ -n $ROOT_PART ]] || die "No LUKS or btrfs partition found on $DISK."
}

open_root() {   # sets ROOT_DEV
    if (( ENCRYPT )); then
        if [[ ! -e /dev/mapper/$MAPPER ]]; then
            printf '%s' "$LUKS_PASS" | cryptsetup open --key-file=- --allow-discards --persistent \
                "$ROOT_PART" "$MAPPER" || die "Could not unlock $ROOT_PART (wrong passphrase?)."
        fi
        ROOT_DEV=/dev/mapper/$MAPPER
    else
        ROOT_DEV=$ROOT_PART
    fi
}

mount_top() { mkdir -p "$TOP"; mountpoint -q "$TOP" || mount -o subvolid=5 "$ROOT_DEV" "$TOP"; }
umount_top() { mountpoint -q "$TOP" && umount "$TOP"; return 0; }

# Read-only checks for reinstall mode. Leaves LUKS open and the top level mounted.
check_reinstall() {
    probe_existing
    open_root
    mount_top
    [[ -d $TOP/@home ]] || die "No @home subvolume on $ROOT_PART: refusing reinstall (use fresh mode)."
    local esp_bytes
    esp_bytes=$(lsblk -bno SIZE "$ESP_PART")
    (( esp_bytes >= 4 * 1024 ** 3 )) || warn "ESP is only $((esp_bytes / 1024 ** 2)) MiB: Limine snapshot entries will be limited. A fresh install creates a ${ESP_SIZE} ESP."
    OTHER_TOP=$(find "$TOP" -mindepth 1 -maxdepth 1 -printf '%f\n' | grep -vxE '@|@home|@log|@pkg|@snapshots|@old_.*' || true)
}

# Delete a subvolume and everything nested below it (deepest first).
delete_subvol_tree() {
    local path=$1 child
    [[ -d $path ]] || return 0
    while read -r child; do
        [[ -n $child ]] && delete_subvol_tree "$TOP/$child"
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
    (( DRY_RUN )) || teardown   # a previous failed run may have left /mnt mounted / LUKS open
    run wipefs -af "$DISK"
    run sgdisk --zap-all "$DISK"
    local root_type=8304; (( ENCRYPT )) && root_type=8309
    run sgdisk -n "1:0:+${ESP_SIZE}" -t 1:ef00 -c 1:EFI \
               -n 2:0:0 -t "2:$root_type" -c 2:archroot "$DISK"
    run partprobe "$DISK"; run udevadm settle
    if (( DRY_RUN )); then ESP_PART="${DISK}<1>" ROOT_PART="${DISK}<2>"; else
        ESP_PART=$(part_dev "$DISK" 1) ROOT_PART=$(part_dev "$DISK" 2)
    fi

    run mkfs.fat -F 32 -n EFI "$ESP_PART"
    if (( ENCRYPT )); then
        info "Creating LUKS2 container on $ROOT_PART"
        if (( DRY_RUN )); then run cryptsetup luksFormat --type luks2 "$ROOT_PART"; else
            printf '%s' "$LUKS_PASS" | cryptsetup luksFormat --type luks2 --batch-mode \
                --label cryptroot --key-file=- "$ROOT_PART"
        fi
    fi
    (( DRY_RUN )) && { ROOT_DEV="/dev/mapper/$MAPPER"; log "btrfs + subvolumes: ${SUBVOLS[*]}"; return 0; }
    open_root
    mkfs.btrfs -f -L archroot "$ROOT_DEV"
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
    delete_subvol_tree "$TOP/@log"
    delete_subvol_tree "$TOP/@snapshots"
    create_subvols
    [[ -n ${OTHER_TOP:-} ]] && warn "Other top-level btrfs entries left untouched: $(echo "$OTHER_TOP" | tr '\n' ' ')"
    info "Reformatting ESP $ESP_PART"
    run mkfs.fat -F 32 -n EFI "$ESP_PART"
}

mount_target() {
    info "Mounting target at $MNT"
    local entry name path
    (( DRY_RUN )) && { log "mount subvolumes ${SUBVOLS[*]} and ESP at $MNT"; return 0; }
    umount_top
    mount -o "$BTRFS_OPTS,subvol=/@" "$ROOT_DEV" "$MNT"
    for entry in "${SUBVOLS[@]}"; do
        name=${entry%%:*} path=${entry#*:}
        [[ $name == @ ]] && continue
        mkdir -p "$MNT$path"
        mount -o "$BTRFS_OPTS,subvol=/$name" "$ROOT_DEV" "$MNT$path"
    done
    mkdir -p "$MNT/boot"
    mount -o fmask=0077,dmask=0077 "$ESP_PART" "$MNT/boot"
    ESP_PARTNUM=$(<"/sys/class/block/${ESP_PART##*/}/partition")
    if (( ENCRYPT )); then LUKS_UUID=$(cryptsetup luksUUID "$ROOT_PART"); else LUKS_UUID=''; fi
    FS_UUID=$(blkid -s UUID -o value "$ROOT_DEV")
}

teardown() {   # also used after dry-run (reinstall checks open LUKS read-only)
    sync
    umount_top
    mountpoint -q "$MNT" && umount -R "$MNT"
    [[ -e /dev/mapper/$MAPPER ]] && cryptsetup close "$MAPPER"
    return 0
}
