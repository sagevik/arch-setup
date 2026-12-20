# shellcheck shell=bash
# User-level setup: own repos (clone/build) and dotfiles (stow).
# Everything runs as $USERNAME via as_user.

# Base directories, before cloning (~/Develop holds the Go sources).
user_base_dirs() {
    # ~/.local/share/applications exists before stow, so a dotfiles package with
    # .desktop files links the files, not the whole directory (apps write there).
    as_user 'mkdir -p "$HOME/Develop" "$HOME/.local/bin" "$HOME/.local/share/applications" "$HOME/temp"'
    # The VM image dir (NOCOW) is created by arch-setup-vmpool (virtualization group).
}

# XDG user directories (Desktop, Documents, Downloads, ...). Runs after stow, so
# paths from a stowed ~/.config/user-dirs.dirs are honoured.
user_xdg_dirs() {
    info "XDG user directories"
    as_user '
        if [ -f "$HOME/.config/user-dirs.dirs" ]; then
            . "$HOME/.config/user-dirs.dirs"
            for d in "$XDG_DESKTOP_DIR" "$XDG_DOCUMENTS_DIR" "$XDG_DOWNLOAD_DIR" "$XDG_MUSIC_DIR" \
                     "$XDG_PICTURES_DIR" "$XDG_VIDEOS_DIR" "$XDG_TEMPLATES_DIR" "$XDG_PUBLICSHARE_DIR"; do
                [ -n "$d" ] && [ "$d" != "$HOME" ] && mkdir -p "$d"
            done
        fi
        if command -v xdg-user-dirs-update >/dev/null; then xdg-user-dirs-update; fi
        ls -d "$HOME"/*/ 2>/dev/null | xargs -n1 basename | tr "\n" " "; echo' \
        || warn "creating XDG user directories failed"
}

# Rust: rustup ships without a toolchain; pick stable so cargo/rustc work
# (also needed by repos with the cargo action). Toolchain lands in ~/.rustup.
user_rust() {
    command -v rustup >/dev/null 2>&1 || { warn "rustup not installed, skipping Rust toolchain"; return 0; }
    info "rust: rustup default stable"
    as_user "rustup default stable" || {
        warn "rustup default stable failed"
        pending_add rust "Rust: install the stable toolchain (rustup default stable)" <<<"rustup default stable"
    }
}

# System files kept in the dotfiles (~/dots/system[_<host>]/etc/...), copied
# to / as root:root 0644. Same tool as `sudo arch-setup-sysfiles` after edits.
user_sysfiles() {
    [[ -d /home/$USERNAME/dots/system || -d /home/$USERNAME/dots/system_$HOSTNAME_SET ]] || return 0
    info "system files from dotfiles"
    local args=(--user "$USERNAME"); (( DRY_RUN )) && args+=(--diff)
    "$ARCH_SETUP_ROOT/bin/arch-setup-sysfiles" "${args[@]}" || warn "some system files from ~/dots/system were not installed"
}

# zsh plugins: run the dotfiles' own installer (~/.config/zsh/install_zsh_plugins*),
# which clones the plugins into ~/.config/zsh/plugins. Runs after stow.
user_zsh_plugins() {
    local zdir="/home/$USERNAME/.config/zsh" script
    script=$(find -L "$zdir" -maxdepth 1 -type f -name 'install_zsh_plugins*' 2>/dev/null | head -n1 || true)
    if [[ -z $script ]]; then warn "no install_zsh_plugins script in ~/.config/zsh, skipping zsh plugins"; return 0; fi
    info "zsh plugins (${script##*/})"
    # Executable: run directly. Otherwise use its shebang interpreter, else zsh.
    local runner=''
    if [[ ! -x $script ]]; then
        runner=$(sed -n '1s/^#![[:space:]]*//p' "$script"); runner=${runner:-zsh}
    fi
    local cmd="cd '$zdir' && ZDOTDIR='$zdir' XDG_CONFIG_HOME=\$HOME/.config ${runner:+$runner }'$script'"
    as_user "$cmd" || {
        warn "install_zsh_plugins failed"
        pending_add zsh-plugins "zsh plugins: run ${script##*/}" <<<"$cmd"
    }
}

# First-boot wallpaper: copy a random image to ~/Pictures/wallpapers/.current
# (what the wallpaper script does after a fuzzel pick; swaybg autostart loads it).
user_wallpaper() {
    local dir="/home/$USERNAME/Pictures/wallpapers"
    [[ -d $dir ]] || { warn "no $dir, skipping wallpaper"; return 0; }
    [[ -e $dir/.current ]] && return 0
    as_user "
        pick=\$(find '$dir' -path '$dir/.git' -prune -o -type f \\( -iname '*.jpg' -o -iname '*.jpeg' \
                 -o -iname '*.png' -o -iname '*.webp' \\) -print | shuf -n 1)
        [ -n \"\$pick\" ] || exit 1
        cp \"\$pick\" '$dir/.current'
        [ -d '$dir/.git' ] && { grep -qx '.current' '$dir/.git/info/exclude' 2>/dev/null || echo .current >> '$dir/.git/info/exclude'; }
        echo \"wallpaper: \${pick#$dir/}\"" || warn "no image found in $dir for .current"
}

# repos.conf line: name | url | dest (relative to ~) | action
#   action: stow | link:<path relative to ~> | make | cargo | clone
repo_lines() { sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$ARCH_SETUP_ROOT/config/repos.conf"; }

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; printf '%s' "${s%"${s##*[![:space:]]}"}"; }

push_url() {   # https://host/user/repo(.git) -> ssh://git@host/user/repo.git
    local u=${1%.git}
    [[ $u == https://* ]] || { printf '%s' "$1"; return; }
    u=${u#https://}
    printf 'ssh://git@%s.git' "$u"
}

auth_url() {   # auth_url URL TOKEN -> https://<owner>:<token>@host/owner/repo.git
    local rest=${1#https://} owner
    owner=${rest#*/}; owner=${owner%%/*}
    printf 'https://%s:%s@%s' "$owner" "$2" "$rest"
}

sync_repo() {   # sync_repo NAME URL DEST [private] [flags]
    local name=$1 url=$2 dest=$3 private=${4:-} flags=${5:-} home="/home/$USERNAME" ts clone_url=$2
    ts=$(date +%Y%m%d-%H%M%S)
    if [[ -n $private ]]; then
        if [[ -d $home/$dest/.git ]]; then
            log "$name: private repo already present, not updated"; return 0
        fi
        if [[ -z ${GIT_TOKEN-} ]]; then
            warn "$name: private repo skipped (no token). Later: git clone $(push_url "$url") ~/$dest"
            return 1
        fi
        clone_url=$(auth_url "$url" "$GIT_TOKEN")
    fi
    if [[ $name == dots && -e $home/$dest ]]; then
        # User rule: an existing ~/dots is kept as ~/dots-backup-<timestamp>, then cloned fresh.
        as_user "mv '$home/$dest' '$home/$dest-backup-$ts'"
        DOTS_BACKUP="$home/$dest-backup-$ts"
        log "existing ~/$dest moved to ~/$dest-backup-$ts"
    fi
    if [[ -d $home/$dest/.git ]]; then
        if [[ -n $(as_user "git -C '$home/$dest' status --porcelain --untracked-files=no" 2>/dev/null) ]]; then
            warn "$name: local changes in ~/$dest, not updating"
        else
            # Pull over the HTTPS clone URL: origin may be SSH (remote= flag), and
            # the install has no SSH key yet.
            as_user "git -C '$home/$dest' pull --ff-only '$url' HEAD" || warn "$name: pull failed"
        fi
    else
        if [[ -e $home/$dest ]]; then
            as_user "mv '$home/$dest' '$home/$dest-backup-$ts'"
            warn "$name: ~/$dest existed without git, moved to ~/$dest-backup-$ts"
        fi
        as_user "mkdir -p '$(dirname "$home/$dest")' && git clone --quiet '$clone_url' '$home/$dest'" \
            || return 1
        # Never keep a token in .git/config. remote=<url> flag: origin becomes
        # exactly that URL (fetch + push, e.g. SSH). Otherwise fetch over HTTPS,
        # push over SSH (not for third-party "upstream" repos: HTTPS for both).
        local remote=''
        [[ $flags =~ remote=([^[:space:]]+) ]] && remote=${BASH_REMATCH[1]}
        if [[ -n $remote ]]; then
            as_user "git -C '$home/$dest' remote set-url origin '$remote'" || true
            log "$name: origin -> $remote"
        elif [[ $flags != *upstream* ]]; then
            as_user "git -C '$home/$dest' remote set-url origin '$url' &&
                     git -C '$home/$dest' remote set-url --push origin '$(push_url "$url")'" || true
        fi
    fi
}

# Build command for make/cargo repos, run as the user (also used for retries).
repo_build_cmd() {   # repo_build_cmd DEST(relative to ~) ACTION
    local rel=$1 dest="/home/$USERNAME/$1"
    case $2 in
        make) printf '%s' "cd \"\$HOME/$rel\" && GOTOOLCHAIN=auto make install INSTALL_DIR=\$HOME/.local/bin BINDIR=\$HOME/.local/bin DESTDIR=" ;;
        cargo)
            if [[ -f $dest/pyproject.toml ]]; then
                printf '%s' "cd \"\$HOME/$rel\" && uv tool install --force ."
            else
                # cargo's default root: binaries land in ~/.cargo/bin.
                local locked=''; [[ -f $dest/Cargo.lock ]] && locked='--locked '
                printf '%s' "cd \"\$HOME/$rel\" && cargo install ${locked}--path ."
            fi ;;
    esac
}

build_repo() {   # build_repo NAME DEST ACTION
    local name=$1 dest="/home/$USERNAME/$2" action=$3 cmd
    case $action in
        make|cargo)
            cmd=$(repo_build_cmd "$2" "$action")
            as_user "$cmd" || {
                warn "$name: build ($action) failed"
                pending_add "repo-$name" "$name: build ($action) in ~/$2" <<<"$cmd"
            } ;;
        link:*)
            local link="/home/$USERNAME/${action#link:}"
            if [[ -e $link && ! -L $link ]]; then
                as_user "mv '$link' '$link-backup-$(date +%Y%m%d-%H%M%S)'"
            fi
            as_user "mkdir -p '$(dirname "$link")' && ln -sfn '$dest' '$link'" ;;
        stow) deploy_dotfiles "$dest" ;;
        run:*)
            # Command run in the repo as the user after cloning (e.g. desktop entries).
            cmd="cd \"\$HOME/$2\" && ${action#run:}"
            as_user "$cmd" || {
                warn "$name: '${action#run:}' failed"
                pending_add "repo-$name" "$name: run ${action#run:} in ~/$2" <<<"$cmd"
            } ;;
        clone) : ;;
        *) warn "$name: unknown action '$action'" ;;
    esac
}

pending_repo_clone() {   # NAME URL DEST ACTION [FLAGS]
    local name=$1 url=$2 dest=$3 action=$4 flags=${5-} remote=''
    [[ $flags =~ remote=([^[:space:]]+) ]] && remote=${BASH_REMATCH[1]}
    if [[ $action == stow ]]; then
        # Clone + stow with host variants, skip list and conflict backups.
        pending_add "repo-$name" "$name: clone $url and deploy the dotfiles" <<<"sudo /opt/arch-setup/setup.sh --only dotfiles"
        return 0
    fi
    {
        printf 'mkdir -p "$(dirname "$HOME/%s")"\n' "$dest"
        printf '[ -d "$HOME/%s/.git" ] || git clone %q "$HOME/%s"\n' "$dest" "$url" "$dest"
        [[ -n $remote ]] && printf 'git -C "$HOME/%s" remote set-url origin %q\n' "$dest" "$remote"
        case $action in
            make|cargo) repo_build_cmd "$dest" "$action"; echo ;;
            link:*) printf 'ln -sfn "$HOME/%s" "$HOME/%s"\n' "$dest" "${action#link:}" ;;
            run:*) printf 'cd "$HOME/%s" && %s\n' "$dest" "${action#run:}" ;;
        esac
    } | pending_add "repo-$name" "$name: clone $url to ~/$dest${action:+ ($action)}"
}

setup_repos() {
    info "Own repositories"
    local line name url dest action flags
    while IFS= read -r line; do
        IFS='|' read -r name url dest action flags <<<"$line"
        name=$(trim "$name") url=$(trim "$url") dest=$(trim "$dest")
        action=$(trim "$action") flags=$(trim "${flags-}")
        [[ -n $url ]] || { warn "$name: no URL in config/repos.conf, skipped"; continue; }
        if [[ " $flags " == *" optional "* ]]; then
            log "$name: optional, offered by arch-setup-apps"; continue
        fi
        log "$name -> ~/$dest ($action${flags:+, $flags})"
        if (( DRY_RUN )); then continue; fi
        local priv=''; [[ $flags == *private* ]] && priv=1
        if ! sync_repo "$name" "$url" "$dest" "$priv" "$flags"; then
            if [[ $flags != *private* || -n ${GIT_TOKEN-} ]]; then
                warn "$name: clone failed"
                pending_repo_clone "$name" "$url" "$dest" "$action" "$flags"
            fi
            continue
        fi
        build_repo "$name" "$dest" "$action"
    done < <(repo_lines)
}

repos_need_token() { repo_lines | awk -F'|' '$5 ~ /private/ {found=1} END {exit !found}'; }

# Stow packages for this host: <pkg>_<host> replaces <pkg>; other hosts' variants
# and the skip list are left out.
stow_plan() {   # stow_plan DOTSDIR -> package names
    local dots=$1 d pkg skip
    skip=" $(read_list "$ARCH_SETUP_ROOT/config/stow-skip.txt" | tr '\n' ' ') "
    for d in "$dots"/*/; do
        pkg=$(basename "$d")
        [[ $skip == *" $pkg "* || $skip == *" ${pkg%_*} "* ]] && continue   # incl. host variants
        if [[ $pkg == *_* && -d $dots/${pkg%_*} ]]; then
            [[ ${pkg##*_} == "$HOSTNAME_SET" ]] && echo "$pkg"
            continue
        fi
        [[ -d $dots/${pkg}_$HOSTNAME_SET ]] && continue
        echo "$pkg"
    done
}

# Move plain files that would block stow into ~/dots-backup-<ts>/ (same relative path).
backup_conflicts() {   # backup_conflicts DOTSDIR PKG BACKUPDIR
    local dots=$1 pkg=$2 bak=$3 rel target real
    while IFS= read -r -d '' rel; do
        rel=${rel#./}
        target="/home/$USERNAME/$rel"
        [[ -e $target || -L $target ]] || continue
        real=$(readlink -f "$target" 2>/dev/null || true)
        [[ $real == "$dots/$pkg/$rel" ]] && continue
        [[ -L $target && ! -e $target ]] && { as_user "rm -f '$target'"; continue; }   # dangling link
        as_user "mkdir -p '$bak/$(dirname "$rel")' && mv '$target' '$bak/$rel'"
        log "backed up ~/$rel"
    done < <(cd "$dots/$pkg" && find . -mindepth 1 \( -type f -o -type l \) -print0)
}

deploy_dotfiles() {   # deploy_dotfiles DOTSDIR
    local dots=$1 pkgs=() pkg bak
    bak=${DOTS_BACKUP:-/home/$USERNAME/dots-backup-$(date +%Y%m%d-%H%M%S)}
    mapfile -t pkgs < <(stow_plan "$dots")
    info "Stowing ${#pkgs[@]} dotfile packages for $HOSTNAME_SET"
    log "${pkgs[*]}"
    for pkg in "${pkgs[@]}"; do
        backup_conflicts "$dots" "$pkg" "$bak"
        as_user "cd '$dots' && stow --restow --target=\$HOME '$pkg'" || warn "stow failed: $pkg"
    done
}
