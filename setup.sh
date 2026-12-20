#!/usr/bin/env bash
# arch-setup system setup (phase C), base install.
#   - Run by install.sh inside arch-chroot (--chroot).
#   - Can be re-run on the installed system to re-apply the configuration:
#       sudo /opt/arch-setup/setup.sh            # all steps
#       sudo /opt/arch-setup/setup.sh --only dotfiles   # repos, builds, stow, XDG dirs
# Every step is idempotent. In --chroot mode finished steps are recorded and
# skipped when resuming after a failure.
set -Eeuo pipefail

ARCH_SETUP_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
export ARCH_SETUP_ROOT
for m in common hw disk base packages nvidia system boot user; do
    # shellcheck source=/dev/null
    source "$ARCH_SETUP_ROOT/lib/$m.sh"
done

CHROOT=0 PLAN=0 ONLY='' HOST_ARG='' USER_ARG='' SOFTWARE_ARG=''
STEPS=(config packages nvidia groups files services boot dotfiles yay optional snapshots finish)

usage() {
    cat <<EOF
Usage: setup.sh [--chroot] [--only step1,step2] [--host NAME] [--user NAME]
                [--software base|full] [--dry-run] [--plan]
Steps: ${STEPS[*]}
EOF
}

while (($#)); do
    case $1 in
        --chroot) CHROOT=1 ;;
        --only) ONLY=$2; shift ;;
        --host) HOST_ARG=$2; shift ;;
        --user) USER_ARG=$2; shift ;;
        --software) SOFTWARE_ARG=$2; shift ;;
        --dry-run) DRY_RUN=1 ;;
        --plan) PLAN=1 DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage; die "unknown option: $1" ;;
    esac
    shift
done
export DRY_RUN
trap 'die "setup.sh failed at line $LINENO: $BASH_COMMAND"' ERR

[[ $EUID -eq 0 ]] || die "Run as root (sudo)."
load_settings

STATE_DIR=$ARCH_SETUP_ROOT/state
MARKERS=/var/lib/arch-setup/steps
if [[ -f $STATE_DIR/install.env ]]; then
    # shellcheck source=/dev/null
    source "$STATE_DIR/install.env"
fi
HOSTNAME_SET=${HOST_ARG:-${HOSTNAME_SET:-$(cat /etc/hostname 2>/dev/null || echo archlinux)}}
USERNAME=${USER_ARG:-${USERNAME:-$(id -nu 1000 2>/dev/null || echo user)}}
valid_username "$USERNAME" || die "Invalid username: $USERNAME"
SOFTWARE=${SOFTWARE_ARG:-${SOFTWARE:-base}}
[[ $SOFTWARE == base || $SOFTWARE == full ]] || die "--software must be base or full"
if [[ -f $STATE_DIR/hw.env ]]; then
    # shellcheck source=/dev/null
    source "$STATE_DIR/hw.env"
else
    detect_hw
fi

# ---------------------------------------------------------------- steps

step_config()    { configure_pacman; configure_system; }
step_packages()  { install_repo_packages; }
step_nvidia()    { setup_nvidia; }
step_groups()    { configure_user_account; }
step_files()     { install_static_files; }
step_services()  { enable_services; }
step_boot()      { setup_boot; }
step_dotfiles()  { user_base_dirs; user_rust; setup_repos; user_sysfiles; user_zsh_plugins; user_xdg_dirs; user_wallpaper; }
step_yay()       { install_yay; install_aur; }
step_optional()  { install_optional_all; }
step_snapshots() { setup_snapshots; }
# Base install: optional groups are chosen after the first login (arch-setup-post
# item). Full install: they were installed in step optional.
offer_optional() {
    [[ $SOFTWARE == full ]] && return 0
    compgen -G "$ARCH_SETUP_ROOT/config/packages/optional/*.txt" >/dev/null || return 0
    pending_add optional-software "Optional software: choose groups to install (later: arch-setup-apps)" <<<"arch-setup-apps"
}

step_finish() {
    offer_optional
    if (( CHROOT )); then
        run systemctl enable arch-setup-firstboot.service
    else
        run "$ARCH_SETUP_ROOT/firstboot.sh" --no-disable   # booted system: do it now
    fi
}

plan() {
    info "Host: $HOSTNAME_SET, user: $USERNAME, software: $SOFTWARE"
    if (( ${ENCRYPT:-0} )); then
        info "Encryption: LUKS2 root, GRUB unlocks it (cryptodisk), key file $KEYFILE in the initramfs"
    fi
    print_hw
    local pkgs=()
    mapfile -t pkgs < <(collect_repo_packages)
    info "Official packages (${#pkgs[@]}) + grub-btrfs inotify-tools snap-pac"
    printf '%s\n' "${pkgs[*]}" | fold -s -w 100
    if nvidia_wanted; then
        info "NVIDIA driver${NVIDIA_GEN:+ ($NVIDIA_GEN)}"; nvidia_packages | tr '\n' ' '; echo
    fi
    info "AUR packages (yay): $(read_list "$ARCH_SETUP_ROOT/config/packages/aur.txt" | tr '\n' ' ')"
    if [[ $SOFTWARE == full ]]; then
        info "Optional groups (full install: all installed now, setup steps on the first login)"
    else
        info "Optional groups (offered after the first login)"
    fi
    local f; for f in "$ARCH_SETUP_ROOT"/config/packages/optional/*.txt; do
        printf '  %-18s %-40s %s\n' "$(basename "$f" .txt)" "$(sed -n 's/^# title: //p' "$f")" \
            "$( [[ $SOFTWARE == full ]] && read_list "$f" | tr '\n' ' ')"
    done
    info "Repositories"
    local line; while IFS= read -r line; do log "$line"; done < <(repo_lines)
    if [[ -d /home/$USERNAME/dots ]]; then
        info "Stow plan for $HOSTNAME_SET"; stow_plan "/home/$USERNAME/dots" | tr '\n' ' '; echo
    fi
    info "Boot: GRUB (ESP /efi), kernel options: $KERNEL_CMDLINE"
}

main() {
    if (( PLAN )); then plan; exit 0; fi
    local selected=("${STEPS[@]}") s
    if [[ -n $ONLY ]]; then IFS=, read -r -a selected <<<"$ONLY"; fi
    (( DRY_RUN )) || mkdir -p "$MARKERS"
    for s in "${selected[@]}"; do
        declare -F "step_$s" >/dev/null || die "unknown step: $s"
        if (( CHROOT )) && [[ -e $MARKERS/$s.done ]]; then log "step $s already done, skipping"; continue; fi
        info "Step: $s"
        "step_$s"
        if (( CHROOT && ! DRY_RUN )); then touch "$MARKERS/$s.done"; fi
    done
    print_warnings
    print_pending
    info "setup.sh finished"
}

main
