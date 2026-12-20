#!/usr/bin/env bash
# arch-setup installer: run from the Arch ISO.
#
#   iwctl                          # connect to Wi-Fi (or plug in Ethernet)
#   git clone https://github.com/sagevik/arch-setup.git && cd arch-setup && ./install.sh
#
# Asks everything up front, then runs unattended:
#   A  disk     partition + btrfs (fresh) or replace system subvolumes (reinstall)
#   B  base     pacstrap, fstab, locale, user, carry-over, Wi-Fi import
#   C  setup    setup.sh inside arch-chroot (packages, GRUB, dotfiles, snapshots)
#   D  firstboot  one-shot service on first boot (baseline snapshot, report)
# Base install: official repos only, no encryption, tty login (username + password) -> Mango.
set -Eeuo pipefail

ARCH_SETUP_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
export ARCH_SETUP_ROOT
# shellcheck source=lib/common.sh
source "$ARCH_SETUP_ROOT/lib/common.sh"
# shellcheck source=lib/hw.sh
source "$ARCH_SETUP_ROOT/lib/hw.sh"
# shellcheck source=lib/disk.sh
source "$ARCH_SETUP_ROOT/lib/disk.sh"
# shellcheck source=lib/base.sh
source "$ARCH_SETUP_ROOT/lib/base.sh"
# shellcheck source=lib/nvidia.sh
source "$ARCH_SETUP_ROOT/lib/nvidia.sh"
# shellcheck source=lib/user.sh
source "$ARCH_SETUP_ROOT/lib/user.sh"

RUN_DIR=/run/arch-setup
STATE=$RUN_DIR/state
LOG=$RUN_DIR/install.log
MODE='' SOFTWARE='' ENCRYPT='' LUKS_PASS='' RECOVERY_KEY='' LUKS_PART='' LUKS_UUID='' DISK='' HOSTNAME_SET='' USERNAME='' USER_PASS='' OLD_ROOT='' GIT_TOKEN='' FS_UUID=''

usage() {
    cat <<EOF
Usage: ./install.sh [options]
  --mode fresh|reinstall  fresh wipes the disk; reinstall keeps @home (and @pkg)
  --disk /dev/X           target disk
  --host NAME             hostname (otherwise asked)
  --user NAME             username (otherwise asked)
  --software base|full    base: optional apps chosen after the first login;
                          full: everything incl. all optional groups (otherwise asked)
  --encrypt | --no-encrypt  fresh mode: LUKS2 disk encryption or not (otherwise asked);
                          reinstall mode follows what is on the disk
  --dry-run               print the plan, change nothing
  -h, --help
EOF
}

trap 'die "failed at line $LINENO: $BASH_COMMAND (log: $LOG)"' ERR

load_settings
while (($#)); do
    case $1 in
        --mode) MODE=$2; shift ;;
        --disk) DISK=$2; shift ;;
        --host) HOSTNAME_SET=$2; shift ;;
        --user) USERNAME=$2; shift ;;
        --software) SOFTWARE=$2; shift ;;
        --encrypt) ENCRYPT=1 ;;
        --no-encrypt) ENCRYPT=0 ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "unknown option: $1" ;;
    esac
    shift
done
export DRY_RUN

preflight() {
    [[ $EUID -eq 0 ]] || die "Run as root (the ISO shell is root)."
    [[ -d /sys/firmware/efi/efivars ]] || die "Not booted in UEFI mode."
    [[ -d /run/archiso ]] || warn "This does not look like the Arch ISO."
    curl -fsI --max-time 10 https://archlinux.org >/dev/null || die "No internet connection (use iwctl or Ethernet)."
    local c; for c in sgdisk mkfs.btrfs mkfs.fat pacstrap arch-chroot genfstab git; do
        have "$c" || die "Missing tool on the ISO: $c"
    done
    mkdir -p "$STATE"
}

ask_questions() {
    info "Questions (everything is asked now; the rest runs unattended)"
    [[ -n $MODE ]] || MODE=$(choose "Install mode" fresh reinstall)
    [[ $MODE == fresh || $MODE == reinstall ]] || die "mode must be fresh or reinstall"

    if [[ -z $DISK ]]; then
        local disks=()
        mapfile -t disks < <(list_disks)
        (( ${#disks[@]} )) || die "No target disk found."
        DISK=$(choose "Target disk" "${disks[@]}"); DISK=${DISK%% *}
    fi
    [[ -b $DISK ]] || die "$DISK is not a block device."

    # Hostname: also selects <pkg>_<hostname> dotfile variants when stowing.
    while ! valid_hostname "$HOSTNAME_SET"; do
        [[ -z $HOSTNAME_SET ]] || warn "Invalid hostname '$HOSTNAME_SET' (lowercase letters, digits, '-')"
        HOSTNAME_SET=$(ask "Hostname")
    done

    if [[ $MODE == reinstall ]]; then
        check_reinstall   # read-only checks, refuses if @home is missing
    fi
    ask_username
    if [[ -z $SOFTWARE ]]; then
        SOFTWARE=$(choose "Software" \
            "base: base install, optional apps chosen after the first login" \
            "full: everything, incl. all optional groups")
        SOFTWARE=${SOFTWARE%%:*}
    fi
    [[ $SOFTWARE == base || $SOFTWARE == full ]] || die "--software must be base or full"
    if [[ $MODE == fresh ]]; then ask_encryption; fi
    (( DRY_RUN )) || USER_PASS=$(ask_secret "Password for $USERNAME (also set for root)")

    if repos_need_token && (( ! DRY_RUN )); then
        printf 'Some repos in config/repos.conf are private (e.g. scripts).\n' >&2
        read -r -s -p "Access token to clone them (Enter to skip, clone later over SSH): " GIT_TOKEN </dev/tty
        printf '\n' >&2
    fi
}

# Encryption (fresh mode). Reinstall: decided by the disk (probe_existing).
# GRUB reads the passphrase with a US keyboard layout, so characters that sit on
# other keys on a Norwegian (or other) keyboard are flagged.
ask_encryption() {
    if [[ -z $ENCRYPT ]]; then
        if ask_yn "Encrypt the disk (LUKS2; GRUB asks for the passphrase at every boot)?" n; then ENCRYPT=1; else ENCRYPT=0; fi
    fi
    (( ENCRYPT )) || return 0
    (( DRY_RUN )) && { RECOVERY_KEY=dry-run; return 0; }
    cat >&2 <<'EOF'
  The disk passphrase is typed in GRUB, which uses a US keyboard layout.
  Letters a-z/A-Z, digits and spaces are on the same keys everywhere; other
  characters (incl. æøå - + ' @ " and most symbols) may be on different keys.
EOF
    while :; do
        LUKS_PASS=$(ask_secret "Disk encryption passphrase")
        [[ $LUKS_PASS =~ ^[A-Za-z0-9\ ]+$ ]] && break
        warn "The passphrase has characters that may be on other keys in GRUB's US layout."
        ask_yn "Use it anyway?" n && break
    done
    if ask_yn "Create a recovery key (a second key that also unlocks the disk)?" y; then
        local alphabet=abcdefghjkmnpqrstuvwxyz23456789 k='' i
        for i in $(seq 40); do
            k+=${alphabet:$(( $(od -An -N2 -tu2 /dev/urandom) % ${#alphabet} )):1}
            (( i % 5 == 0 && i < 40 )) && k+=' '
        done
        RECOVERY_KEY=$k
        printf '\n  %sRecovery key%s (type it with the spaces; it is not stored anywhere):\n\n      %s\n\n' \
            "$C_B" "$C_0" "$RECOVERY_KEY" >/dev/tty
        while [[ $(ask "Write it down, then type its last group to confirm") != "${RECOVERY_KEY##* }" ]]; do
            warn "That is not the last group."
        done
        clear >/dev/tty 2>/dev/null || true
    fi
}

# Username. Reinstall: offer the existing home directories in @home, and keep
# the owner's UID so the files in it stay owned by the new account.
ask_username() {
    local homes=() h
    if [[ $MODE == reinstall ]]; then
        mapfile -t homes < <(find "$TOP/@home" -mindepth 1 -maxdepth 1 -type d ! -name lost+found -printf '%f\n' | sort)
    fi
    if [[ -z $USERNAME && ${#homes[@]} -gt 0 ]]; then
        USERNAME=$(choose "Username (existing homes in @home)" "${homes[@]}" other)
        [[ $USERNAME == other ]] && USERNAME=''
    fi
    while ! valid_username "$USERNAME"; do
        [[ -z $USERNAME ]] || warn "Invalid username '$USERNAME' (lowercase, start with a letter or _, max 32, not root)"
        USERNAME=$(ask "Username")
    done
    for h in "${homes[@]}"; do
        if [[ $h == "$USERNAME" ]]; then USER_UID=$(stat -c %u "$TOP/@home/$h"); fi
    done
}

confirm() {
    info "Summary"
    log "mode:       $MODE"
    log "disk:       $DISK ($(lsblk -dno SIZE,MODEL "$DISK" | xargs))"
    log "hostname:   $HOSTNAME_SET (dotfiles: <pkg>_$HOSTNAME_SET used instead of <pkg> where present)"
    log "login:      tty1 prompt (username + password), then Mango"
    log "user:       $USERNAME (uid $USER_UID)"
    if (( ${ENCRYPT:-0} )); then
        if [[ $MODE == fresh ]]; then
            log "encryption: LUKS2 on the root partition (passphrase${RECOVERY_KEY:+ + recovery key}), GRUB unlocks it"
        else
            log "encryption: existing LUKS2 container $LUKS_PART kept (same passphrase and keys)"
        fi
    else
        log "encryption: none"
    fi
    if [[ $SOFTWARE == full ]]; then
        log "software:   full (base + all optional groups; setup steps and failures on the first login)"
    else
        log "software:   base (optional groups offered after the first login: arch-setup-apps)"
    fi
    print_hw
    if [[ $MODE == fresh ]]; then
        log "layout:     ${ESP_SIZE} ESP (/efi) + btrfs (${SUBVOLS[*]})"
        printf '\n%sALL DATA ON %s WILL BE ERASED.%s\n' "$C_R" "$DISK" "$C_0"
        (( DRY_RUN )) && return 0
        [[ $(ask "Type the disk name (${DISK##*/}) to continue") == "${DISK##*/}" ]] || die "Aborted."
    else
        log "keeps:      @home, @pkg   replaces: @, @log, @snapshots   reformats ESP $ESP_PART"
        (( DRY_RUN )) && return 0
        [[ $(ask "Type REINSTALL to continue") == REINSTALL ]] || die "Aborted."
    fi
}

write_install_env() {
    put "$MNT/opt/arch-setup/state/install.env" 600 <<EOF
MODE=$MODE
SOFTWARE=$SOFTWARE
ENCRYPT=${ENCRYPT:-0}
LUKS_UUID=$LUKS_UUID
HOSTNAME_SET=$HOSTNAME_SET
USERNAME=$USERNAME
USER_UID=$USER_UID
DISK=$DISK
ESP_PART=$ESP_PART
ROOT_PART=$ROOT_PART
FS_UUID=$FS_UUID
OLD_ROOT=$OLD_ROOT
INSTALLED_AT=$(date -Is)
EOF
}

main() {
    preflight
    detect_hw
    ask_questions
    confirm

    if (( DRY_RUN )); then
        info "Dry run: disk plan"
        if [[ $MODE == fresh ]]; then disk_fresh; else disk_reinstall; fi
        info "Dry run: package and dotfile plan"
        "$ARCH_SETUP_ROOT/setup.sh" --dry-run --plan --host "$HOSTNAME_SET" --user "$USERNAME" --software "$SOFTWARE"
        teardown
        exit 0
    fi

    exec > >(tee -a "$LOG") 2>&1
    info "Logging to $LOG"

    if [[ $MODE == fresh ]]; then disk_fresh; else disk_reinstall; fi
    mount_target
    install_keyfile
    unset LUKS_PASS RECOVERY_KEY
    base_install
    unset USER_PASS
    carry_over
    if [[ $MODE == fresh ]] || ! compgen -G "$MNT/etc/NetworkManager/system-connections/*" >/dev/null; then
        import_iwd_wifi
    fi

    info "Copying arch-setup to the new system (/opt/arch-setup)"
    mkdir -p "$MNT/opt"
    rm -rf "$MNT/opt/arch-setup"
    cp -a "$ARCH_SETUP_ROOT" "$MNT/opt/arch-setup"
    rm -rf "$MNT/opt/arch-setup/state"
    write_install_env
    save_hw "$MNT/opt/arch-setup/state/hw.env"

    info "Phase C: system setup inside the new system"
    trap - ERR
    if ! arch-chroot "$MNT" env GIT_TOKEN="${GIT_TOKEN-}" /opt/arch-setup/setup.sh --chroot; then
        mkdir -p "$MNT/var/log/arch-setup" && cp "$LOG" "$MNT/var/log/arch-setup/install-failed.log"
        warn "setup.sh failed (log: $LOG, also copied to $MNT/var/log/arch-setup/install-failed.log)."
        warn "The target is still mounted: fix the cause, then resume with"
        warn "  arch-chroot $MNT /opt/arch-setup/setup.sh --chroot"
        warn "(every setup step is idempotent; finished steps are skipped)."
        exit 1
    fi
    trap 'die "failed at line $LINENO: $BASH_COMMAND (log: $LOG)"' ERR

    mkdir -p "$MNT/var/log/arch-setup"
    cp "$LOG" "$MNT/var/log/arch-setup/install-$(date +%Y%m%d-%H%M%S).log"
    print_warnings
    teardown
    info "Done. Remove the USB stick and reboot."
    log "First boot: GRUB menu (with 'Arch Linux snapshots') -> tty1 login -> Mango."
    log "A one-time service takes the baseline snapshot; report: /var/log/arch-setup/firstboot.log"
}

main "$@"
