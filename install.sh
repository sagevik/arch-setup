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
MODE='' DISK='' HOSTNAME_SET='' USER_PASS='' OLD_ROOT='' GIT_TOKEN='' FS_UUID=''

usage() {
    cat <<EOF
Usage: ./install.sh [options]
  --mode fresh|reinstall  fresh wipes the disk; reinstall keeps @home (and @pkg)
  --disk /dev/X           target disk
  --host NAME             hostname (known: ${KNOWN_HOSTS[*]})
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

    if [[ -z $HOSTNAME_SET ]]; then
        HOSTNAME_SET=$(choose "Hostname" "${KNOWN_HOSTS[@]}" other)
        if [[ $HOSTNAME_SET == other ]]; then HOSTNAME_SET=$(ask "Hostname"); fi
    fi
    [[ $HOSTNAME_SET =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || die "Invalid hostname: $HOSTNAME_SET"
    load_host "$HOSTNAME_SET"

    if [[ $MODE == reinstall ]]; then
        check_reinstall   # read-only checks, refuses if @home is missing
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
    log "login:      tty1 prompt (username + password), then Mango"
    log "user:       $USERNAME (uid $USER_UID)"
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
HOSTNAME_SET=$HOSTNAME_SET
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
