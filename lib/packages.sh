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

# AUR packages, built by yay as the user. There is no sudo password in the
# chroot, so while yay runs the user may run pacman without one (yay's
# `sudo pacman ...`); the drop-in is removed again right after.
# One package at a time: a failed build only skips that package.
AUR_SUDOERS=/etc/sudoers.d/99-arch-setup-aur

pending_aur() {   # pending_aur PKG...
    pending_add aur "AUR packages: $*" <<<"yay -S --needed --noconfirm $*"
}

aur_install() {   # aur_install PKG... -> AUR_FAILED=(...), status 1 if any failed
    local p
    AUR_FAILED=()
    if ! pacman -Qq yay >/dev/null 2>&1 && (( ! DRY_RUN )); then AUR_FAILED=("$@"); return 1; fi
    printf '%s ALL=(root) NOPASSWD: /usr/bin/pacman\n' "$USERNAME" | put "$AUR_SUDOERS" 440
    for p in "$@"; do
        as_user "yay -S --needed --noconfirm --answerclean None --answerdiff None --removemake '$p'" \
            || { warn "AUR package $p failed to build or install"; AUR_FAILED+=("$p"); }
    done
    run rm -f "$AUR_SUDOERS"
    as_user 'rm -rf "$HOME/.cache/yay"'
    (( ${#AUR_FAILED[@]} == 0 ))
}

# Base install AUR packages (config/packages/aur.txt).
install_aur() {
    local all=() todo=() p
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
    aur_install "${todo[@]}" || pending_aur "${AUR_FAILED[@]}"
    return 0
}

# ---------------------------------------------------------------- optional groups
# SOFTWARE=base (default): optional groups are chosen after the first login.
# SOFTWARE=full: every group in config/packages/optional/ is installed now
# (official packages, AUR packages, repo:<name> git repos). Their .post/.user
# setup hooks need the running system and a login session, so they run from an
# arch-setup-post item on the first login. A group with failures gets its own
# item (arch-setup-apps <group> installs what is still missing).
OPT_DIR=$ARCH_SETUP_ROOT/config/packages/optional

optional_groups() { local f; for f in "$OPT_DIR"/*.txt; do [[ -e $f ]] && basename "$f" .txt; done; }
optional_title()  { sed -n 's/^# title: //p' "$OPT_DIR/$1.txt" | head -n1; }

optional_repo() {   # optional_repo NAME: clone + build a repos.conf entry
    local line n url dest action flags
    while IFS= read -r line; do
        IFS='|' read -r n url dest action flags <<<"$line"
        [[ $(trim "$n") == "$1" ]] || continue
        url=$(trim "$url") dest=$(trim "$dest") action=$(trim "$action") flags=$(trim "${flags-}")
        log "$1 -> ~/$dest ($action)"
        (( DRY_RUN )) && return 0
        sync_repo "$1" "$url" "$dest" "" "$flags" || { warn "$1: clone failed"; return 1; }
        build_repo "$1" "$dest" "$action"
        return 0
    done < <(repo_lines)
    warn "repo:$1 is not in config/repos.conf"; return 1
}

install_optional_all() {
    if [[ ${SOFTWARE:-base} != full ]]; then
        log "base install: optional groups are offered after the first login (arch-setup-apps)"
        return 0
    fi
    local grp p ok hooks=() repo=() aur=() git=()
    info "Full install: all optional groups"
    declare -A in_repo=()
    while read -r p; do in_repo[$p]=1; done < <(pacman -Slq 2>/dev/null || true)
    while read -r grp; do
        repo=() aur=() git=() ok=1
        for p in $(read_list "$OPT_DIR/$grp.txt"); do
            if [[ $p == repo:* ]]; then git+=("${p#repo:}")
            elif pacman -Qq "$p" >/dev/null 2>&1; then continue
            elif [[ -n ${in_repo[$p]-} ]] || (( DRY_RUN && ${#in_repo[@]} == 0 )); then repo+=("$p")
            else aur+=("$p"); fi
        done
        info "Optional: $grp ($(optional_title "$grp"))"
        if (( ${#repo[@]} )) && ! run pacman -S --needed --noconfirm "${repo[@]}"; then
            warn "$grp: pacman failed"; ok=0
        fi
        if (( ${#aur[@]} )); then
            log "AUR: ${aur[*]}"
            aur_install "${aur[@]}" || ok=0
        fi
        for p in "${git[@]}"; do optional_repo "$p" || ok=0; done
        [[ -f $OPT_DIR/$grp.post || -f $OPT_DIR/$grp.user ]] && hooks+=("$grp")
        if (( ! ok )); then
            pending_add "optional-$grp" "Optional group $grp: install what failed" <<<"arch-setup-apps $grp"
        fi
    done < <(optional_groups)
    if (( ${#hooks[@]} )); then
        pending_add optional-setup "Set up optional software (services, groups): ${hooks[*]}" \
            <<<"arch-setup-apps --setup ${hooks[*]}"
    fi
    return 0
}
