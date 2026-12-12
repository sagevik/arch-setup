# shellcheck shell=bash
# Package installation: official repos (filtered against the sync DB) and AUR via yay.

BUILD_SUDOERS=/etc/sudoers.d/99-arch-setup-build
EXTRA_AUR=()

# All official-repo packages for this host.
collect_repo_packages() {
    local g files=()
    for g in "${PACKAGE_GROUPS[@]}"; do files+=("$ARCH_SETUP_ROOT/config/packages/$g.txt"); done
    for g in "${HOST_PACKAGE_FILES[@]}"; do files+=("$ARCH_SETUP_ROOT/config/packages/$g"); done
    { read_list "${files[@]}"; hw_packages | tr ' ' '\n'; } | sed '/^$/d' | sort -u
}

collect_aur_packages() {   # collect_aur_packages critical|optional
    local f="$ARCH_SETUP_ROOT/config/packages/aur-$1.txt"
    {
        read_list "$f"
        if [[ $1 == optional ]]; then hw_aur_packages | tr ' ' '\n'; fi
    } | sed '/^$/d' | sort -u
}

install_repo_packages() {
    local all=() avail=() missing=() p
    mapfile -t all < <(collect_repo_packages)
    run pacman -Sy --noconfirm
    if (( DRY_RUN )) && ! pacman -Slq >/dev/null 2>&1; then
        log "packages (${#all[@]}): ${all[*]}"; return 0
    fi
    declare -A in_repo=()
    while read -r p; do in_repo[$p]=1; done < <(pacman -Slq)
    for p in "${all[@]}"; do
        if [[ -n ${in_repo[$p]-} ]]; then avail+=("$p"); else missing+=("$p"); fi
    done
    if (( ${#missing[@]} )); then
        warn "Not in the official repos (will try the AUR): ${missing[*]}"
        EXTRA_AUR=("${missing[@]}")
    fi
    info "Installing ${#avail[@]} packages from the official repos"
    (( DRY_RUN )) && log "${avail[*]}"
    run pacman -Su --needed --noconfirm "${avail[@]}"
}

build_sudo_on()  { printf '%s ALL=(ALL:ALL) NOPASSWD: ALL\n' "$USERNAME" | put "$BUILD_SUDOERS" 440; }
build_sudo_off() { (( DRY_RUN )) || rm -f "$BUILD_SUDOERS"; }

ensure_yay() {
    have yay && return 0
    info "Bootstrapping yay (AUR helper)"
    as_user 'set -e; t=$(mktemp -d); trap "rm -rf $t" EXIT
             git clone --depth 1 https://aur.archlinux.org/yay-bin.git "$t/yay-bin"
             cd "$t/yay-bin" && makepkg -si --noconfirm --needed'
}

# aur_install critical|optional PKG...
aur_install() {
    local kind=$1 pkg; shift
    for pkg in "$@"; do
        if pacman -Qq "$pkg" >/dev/null 2>&1; then continue; fi
        if pacman -Siq "$pkg" >/dev/null 2>&1; then          # moved to the official repos
            run pacman -S --needed --noconfirm "$pkg" && continue
        fi
        log "AUR: $pkg"
        if ! as_user "yay -S --needed --noconfirm --answerclean None --answerdiff None \
                      --answeredit None --removemake --cleanafter $pkg"; then
            if [[ $kind == critical ]]; then die "Required AUR package failed to build: $pkg"
            else warn "Optional AUR package failed to build: $pkg"; fi
        fi
    done
}

install_aur_packages() {
    local crit=() opt=()
    mapfile -t crit < <(collect_aur_packages critical)
    mapfile -t opt  < <(collect_aur_packages optional)
    opt+=("${EXTRA_AUR[@]}")
    ensure_yay
    info "AUR packages (required): ${crit[*]}"
    aur_install critical "${crit[@]}"
    info "AUR packages (optional): ${opt[*]}"
    aur_install optional "${opt[@]}"
}
