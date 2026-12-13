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
    fi
    info "Installing ${#avail[@]} packages from the official repos"
    (( DRY_RUN )) && log "${avail[*]}"
    run pacman -Su --needed --noconfirm "${avail[@]}"
}
