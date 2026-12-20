# shellcheck shell=bash
# Package installation: official repos, yay, then the AUR packages (config/packages/aur.txt).

# All official-repo packages for this host.
collect_repo_packages() {
    local g files=()
    for g in "${PACKAGE_GROUPS[@]}"; do files+=("$ARCH_SETUP_ROOT/config/packages/$g.txt"); done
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

# yay, built from https://aur.archlinux.org/yay.git.
# Same steps as `git clone ... && cd yay && makepkg -si`, but split so no sudo is
# needed inside the chroot: build deps are installed as root, makepkg runs as the
# user (makepkg refuses root), and the built package is installed as root.
pending_yay() {   # pending_yay [AUR-PKG...]: also install these once yay is there
    local desc="yay (AUR helper): build from aur.archlinux.org/yay.git" extra=''
    if (( $# )); then desc+=", then AUR: $*"; extra="yay -S --needed --noconfirm $*"; fi
    pending_add yay "$desc" <<EOF
sudo pacman -S --needed --noconfirm git base-devel go
d=\$(mktemp -d)
git clone --depth 1 https://aur.archlinux.org/yay.git "\$d/yay"
(cd "\$d/yay" && GOTOOLCHAIN=auto makepkg -si --noconfirm)
rm -rf "\$d"
$extra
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

# AUR packages of the base install, built by yay as the user. There is no sudo
# password in the chroot, so for this step only the user may run pacman without
# one (yay's `sudo pacman ...`); the drop-in is removed again right after.
# One package at a time: a failed build only skips that package.
AUR_SUDOERS=/etc/sudoers.d/99-arch-setup-aur

pending_aur() {   # pending_aur PKG...
    pending_add aur "AUR packages: $*" <<<"yay -S --needed --noconfirm $*"
}

install_aur() {
    local all=() todo=() failed=() p
    mapfile -t all < <(read_list "$ARCH_SETUP_ROOT/config/packages/aur.txt")
    (( ${#all[@]} )) || return 0
    for p in "${all[@]}"; do pacman -Qq "$p" >/dev/null 2>&1 || todo+=("$p"); done
    (( ${#todo[@]} )) || { log "AUR packages already installed"; return 0; }
    if ! pacman -Qq yay >/dev/null 2>&1 && (( ! DRY_RUN )); then
        warn "yay missing, AUR packages not installed: ${todo[*]}"
        pending_yay "${todo[@]}"   # one item: yay first, then the packages
        return 0
    fi
    info "Installing AUR packages with yay: ${todo[*]}"
    printf '%s ALL=(root) NOPASSWD: /usr/bin/pacman\n' "$USERNAME" | put "$AUR_SUDOERS" 440
    for p in "${todo[@]}"; do
        as_user "yay -S --needed --noconfirm --answerclean None --answerdiff None --removemake '$p'" \
            || { warn "AUR package $p failed to build or install"; failed+=("$p"); }
    done
    run rm -f "$AUR_SUDOERS"
    as_user 'rm -rf "$HOME/.cache/yay"'
    (( ${#failed[@]} )) && pending_aur "${failed[@]}"
    return 0
}
