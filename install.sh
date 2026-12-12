#!/usr/bin/env bash
# arch-setup installer: run from the Arch ISO.
#
#   iwctl                          # connect to Wi-Fi (or plug in Ethernet)
#   git clone <this repo> && cd arch-setup && ./install.sh
#
# Asks everything up front, then runs unattended:
#   A  disk     partition/LUKS/btrfs (fresh) or replace system subvolumes (reinstall)
#   B  base     pacstrap, fstab, locale, user, carry-over, Wi-Fi import
#   C  setup    setup.sh inside arch-chroot (packages, config, AUR, dotfiles, boot, snapshots)
#   D  firstboot  one-shot service on first boot (firewall, VM pool, baseline snapshot, report)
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
# shellcheck source=lib/user.sh
source "$ARCH_SETUP_ROOT/lib/user.sh"

RUN_DIR=/run/arch-setup
STATE=$RUN_DIR/state
LOG=$RUN_DIR/install.log
MODE='' DISK='' ENCRYPT=1 HOSTNAME_SET='' LUKS_PASS='' USER_PASS='' OLD_ROOT='' GIT_TOKEN=''
FORCE_NO_ENCRYPT=0

usage() {
    cat <<EOF
Usage: ./install.sh [options]
  --mode fresh|reinstall  fresh wipes the disk; reinstall keeps @home (and @pkg)
  --disk /dev/X           target disk
  --host NAME             hostname (known: ${KNOWN_HOSTS[*]})
  --no-encrypt            fresh install without LUKS (normal login prompt, no autologin)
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
        --no-encrypt) FORCE_NO_ENCRYPT=1 ;;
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
    local c; for c in sgdisk cryptsetup mkfs.btrfs mkfs.fat pacstrap arch-chroot genfstab git; do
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

    if [[ -z $HOSTNAME_SET ]]; then
        HOSTNAME_SET=$(choose "Hostname" "${KNOWN_HOSTS[@]}" other)
        if [[ $HOSTNAME_SET == other ]]; then HOSTNAME_SET=$(ask "Hostname"); fi
    fi
    [[ $HOSTNAME_SET =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "Invalid hostname: $HOSTNAME_SET"
    load_host "$HOSTNAME_SET"

    if [[ $MODE == fresh ]]; then
        ENCRYPT=1; (( FORCE_NO_ENCRYPT )) && ENCRYPT=0
        if (( ENCRYPT )) && (( ! DRY_RUN )); then LUKS_PASS=$(ask_secret "New disk encryption passphrase"); fi
    else
        probe_existing
        if (( ENCRYPT )); then LUKS_PASS=$(ask_secret "Existing disk encryption passphrase" 0); fi
        check_reinstall   # opens LUKS read-only checks, refuses if @home is missing
    fi
    (( DRY_RUN )) || USER_PASS=$(ask_secret "Password for $USERNAME")

    if repos_need_token && (( ! DRY_RUN )); then
        printf 'Some repos in config/repos.conf are private (e.g. scripts).\n' >&2
        read -r -s -p "Access token to clone them (Enter to skip, clone later over SSH): " GIT_TOKEN </dev/tty
        printf '\n' >&2
    fi
}

confirm() {
    info "Summary"
    log "mode:       $MODE"
    log "disk:       $DISK ($(lsblk -dno SIZE,MODEL "$DISK" | xargs))"
    log "hostname:   $HOSTNAME_SET (host config: ${HOST_CONF##*/})"
    log "encryption: $( (( ENCRYPT )) && echo 'LUKS2 (autologin to Mango after unlock)' || echo 'none (login prompt on tty1)')"
    log "user:       $USERNAME (uid $USER_UID)"
    print_hw
    if [[ $MODE == fresh ]]; then
        log "layout:     ${ESP_SIZE} ESP + $( (( ENCRYPT )) && echo LUKS2/)btrfs (${SUBVOLS[*]})"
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
HOSTNAME_SET=$HOSTNAME_SET
ENCRYPT=$ENCRYPT
DISK=$DISK
ESP_PART=$ESP_PART
ESP_PARTNUM=$ESP_PARTNUM
ROOT_PART=$ROOT_PART
LUKS_UUID=$LUKS_UUID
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
        "$ARCH_SETUP_ROOT/setup.sh" --dry-run --plan --host "$HOSTNAME_SET"
        teardown
        exit 0
    fi

    exec > >(tee -a "$LOG") 2>&1
    info "Logging to $LOG"

    if [[ $MODE == fresh ]]; then disk_fresh; else disk_reinstall; fi
    mount_target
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
        warn "setup.sh failed. The target is still mounted: fix the cause, then resume with"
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
    log "First boot: Limine menu (snapshots submenu) -> LUKS passphrase -> Mango."
    log "A one-time service finishes setup on first boot; report: /var/log/arch-setup/firstboot.log"
}

main "$@"
