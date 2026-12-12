#!/usr/bin/env bash
# arch-setup system setup (phase C).
#   - Run by install.sh inside arch-chroot (--chroot).
#   - Can be re-run on the installed system to re-apply the configuration:
#       sudo /opt/arch-setup/setup.sh            # all steps
#       sudo /opt/arch-setup/setup.sh --only dotfiles,repos
# Every step is idempotent. In --chroot mode finished steps are recorded and
# skipped when resuming after a failure.
set -Eeuo pipefail

ARCH_SETUP_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
export ARCH_SETUP_ROOT
for m in common hw disk base packages system boot user; do
    # shellcheck source=/dev/null
    source "$ARCH_SETUP_ROOT/lib/$m.sh"
done

CHROOT=0 PLAN=0 ONLY='' HOST_ARG=''
STEPS=(config packages aur groups files services repos boot snapshots finish)

usage() {
    cat <<EOF
Usage: setup.sh [--chroot] [--only step1,step2] [--host NAME] [--dry-run] [--plan]
Steps: ${STEPS[*]}
EOF
}

while (($#)); do
    case $1 in
        --chroot) CHROOT=1 ;;
        --only) ONLY=$2; shift ;;
        --host) HOST_ARG=$2; shift ;;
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
# shellcheck source=/dev/null
[[ -f $STATE_DIR/install.env ]] && source "$STATE_DIR/install.env"
HOSTNAME_SET=${HOST_ARG:-${HOSTNAME_SET:-$(cat /etc/hostname 2>/dev/null || echo archlinux)}}
load_host "$HOSTNAME_SET"
if [[ -f $STATE_DIR/hw.env ]]; then
    # shellcheck source=/dev/null
    source "$STATE_DIR/hw.env"
else
    detect_hw
fi
: "${ENCRYPT:=1}"

# ---------------------------------------------------------------- steps

step_config() {
    configure_pacman
    configure_system
    (( PLAN )) || { derive_boot_env; write_limine_defaults; }   # read by limine hooks during installs
}
step_packages() { install_repo_packages; }
step_aur() {
    build_sudo_on
    trap build_sudo_off EXIT
    install_aur_packages
}
step_groups()   { configure_user_account; }
step_files()    { install_static_files; }
step_services() { enable_services; }
step_repos() {
    build_sudo_on
    trap build_sudo_off EXIT
    user_dirs
    setup_toolchains
    setup_repos
}
step_boot()      { setup_boot; }
step_snapshots() { setup_snapshots; }
step_finish() {
    build_sudo_off
    if (( CHROOT )); then
        run systemctl enable arch-setup-firstboot.service
    else
        # Booted system: do the first-boot work directly.
        run "$ARCH_SETUP_ROOT/firstboot.sh" --no-disable
    fi
}

plan() {
    info "Host: $HOSTNAME_SET (${HOST_CONF##*/})"
    print_hw
    local pkgs=()
    mapfile -t pkgs < <(collect_repo_packages)
    info "Official packages (${#pkgs[@]})"; printf '%s\n' "${pkgs[*]}" | fold -s -w 100
    info "AUR (required): $(collect_aur_packages critical | tr '\n' ' ')"
    info "AUR (optional): $(collect_aur_packages optional | tr '\n' ' ')"
    info "Repositories"
    local line; while IFS= read -r line; do log "$line"; done < <(repo_lines)
    if [[ -d /home/$USERNAME/dots ]]; then
        info "Stow plan for $HOSTNAME_SET"; stow_plan "/home/$USERNAME/dots" | tr '\n' ' '; echo
    fi
    info "Kernel command line: $( (( ENCRYPT )) && echo 'rd.luks.name=<uuid>=cryptroot root=/dev/mapper/cryptroot' || echo 'root=UUID=<uuid>') rootflags=subvol=/@ rw $KERNEL_EXTRA_CMDLINE"
}

main() {
    if (( PLAN )); then plan; exit 0; fi
    local selected=("${STEPS[@]}") s
    [[ -n $ONLY ]] && IFS=, read -r -a selected <<<"$ONLY"
    (( DRY_RUN )) || mkdir -p "$MARKERS"
    for s in "${selected[@]}"; do
        declare -F "step_$s" >/dev/null || die "unknown step: $s"
        if (( CHROOT )) && [[ -e $MARKERS/$s.done ]]; then log "step $s already done, skipping"; continue; fi
        info "Step: $s"
        "step_$s"
        if (( CHROOT && ! DRY_RUN )); then touch "$MARKERS/$s.done"; fi
    done
    print_warnings
    info "setup.sh finished"
}

main
