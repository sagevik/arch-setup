# shellcheck shell=bash
# Package installation from the official repos only (no AUR in the base install).

# All official-repo packages for this host.
collect_repo_packages() {
    local g files=()
    for g in "${PACKAGE_GROUPS[@]}"; do files+=("$ARCH_SETUP_ROOT/config/packages/$g.txt"); done
    for g in "${HOST_PACKAGE_FILES[@]}"; do files+=("$ARCH_SETUP_ROOT/config/packages/$g"); done
    { read_list "${files[@]}"; hw_packages | tr ' ' '\n'; } | sed '/^$/d' | sort -u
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
        warn "Not in the official repos, skipped: ${missing[*]}"
        pending_add packages-missing "Packages not found in the repos at install time: ${missing[*]}" <<EOF
sudo pacman -Syu --needed --noconfirm ${missing[*]}
EOF
    fi
    info "Installing ${#avail[@]} packages from the official repos"
    (( DRY_RUN )) && log "${avail[*]}"
    run pacman -Su --needed --noconfirm "${avail[@]}"
}

# yay, built from https://aur.archlinux.org/yay.git (no AUR packages yet).
# Same steps as `git clone ... && cd yay && makepkg -si`, but split so no sudo is
# needed inside the chroot: build deps are installed as root, makepkg runs as the
# user (makepkg refuses root), and the built package is installed as root.
pending_yay() {
    pending_add yay "yay (AUR helper): build from aur.archlinux.org/yay.git" <<'EOF'
sudo pacman -S --needed --noconfirm git base-devel go
d=$(mktemp -d)
git clone --depth 1 https://aur.archlinux.org/yay.git "$d/yay"
cd "$d/yay" && GOTOOLCHAIN=auto makepkg -si --noconfirm
rm -rf "$d"
EOF
}

install_yay() {
    if pacman -Qq yay >/dev/null 2>&1; then log "yay already installed"; return 0; fi
    info "Installing yay (AUR helper) from the AUR git repo"
    run pacman -S --needed --noconfirm git base-devel go
    local build="/home/$USERNAME/.cache/arch-setup/yay" pkgs=()
    if ! as_user "rm -rf '$build' && mkdir -p '${build%/*}' &&
                  git clone --depth 1 https://aur.archlinux.org/yay.git '$build' &&
                  cd '$build' && GOTOOLCHAIN=auto makepkg --noconfirm --cleanbuild"; then
        warn "yay build failed (log above)"
        pending_yay
        return 0
    fi
    (( DRY_RUN )) && return 0
    mapfile -t pkgs < <(find "$build" -maxdepth 1 -name 'yay-*.pkg.tar*' ! -name 'yay-debug-*' ! -name '*.sig')
    if (( ${#pkgs[@]} != 1 )); then
        warn "yay: expected one built package in $build, found ${#pkgs[@]}"
        pending_yay
        return 0
    fi
    run pacman -U --noconfirm "${pkgs[0]}"
    as_user "rm -rf '$build'"
}
