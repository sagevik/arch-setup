# shellcheck shell=bash
# Disk handling: fresh install (wipe) and reinstall (keep @home). No encryption.
#
# Layout:
#   p1  ESP, vfat, ${ESP_SIZE}   -> /efi   (GRUB EFI binary only)
#   p2  btrfs "archroot", flat subvolumes:
#       @ /  (incl. /boot, so snapshots contain the kernels)
#       @home /home   @log /var/log   @pkg /var/cache/pacman/pkg   @snapshots /.snapshots

MNT=/mnt
TOP=/run/arch-setup/top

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

# Find ESP and btrfs root on an existing install (sets ESP_PART ROOT_PART).
probe_existing() {
    local NAME TYPE PARTTYPE FSTYPE line
    ESP_PART='' ROOT_PART=''
    while read -r line; do
        eval "$line"
        [[ $TYPE == part ]] || continue
        if [[ ${PARTTYPE,,} == c12a7328-f81f-11d2-ba4b-00a0c93ec93b ]]; then ESP_PART=$NAME
        elif [[ -z $ROOT_PART && $FSTYPE == btrfs ]]; then ROOT_PART=$NAME
        elif [[ $FSTYPE == crypto_LUKS ]]; then
            die "$NAME is LUKS-encrypted. This version installs without encryption: use fresh mode."
        fi
    done < <(lsblk -Pnpo NAME,TYPE,PARTTYPE,FSTYPE "$DISK")
    [[ -n $ESP_PART ]] || die "No EFI system partition found on $DISK."
    [[ -n $ROOT_PART ]] || die "No btrfs partition found on $DISK."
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
    run sgdisk -n "1:0:+${ESP_SIZE}" -t 1:ef00 -c 1:EFI \
               -n 2:0:0 -t 2:8304 -c 2:archroot "$DISK"
    run partprobe "$DISK"; run udevadm settle
    if (( DRY_RUN )); then
        ESP_PART="${DISK}<1>" ROOT_PART="${DISK}<2>"
        log "mkfs.fat $ESP_PART, mkfs.btrfs $ROOT_PART, subvolumes: ${SUBVOLS[*]}"
        return 0
    fi
    ESP_PART=$(part_dev "$DISK" 1) ROOT_PART=$(part_dev "$DISK" 2)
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
    return 0
}
