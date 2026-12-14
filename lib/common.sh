# shellcheck shell=bash
# Common helpers: logging, dry-run aware execution, prompts, config loading.
# Sourced by install.sh, setup.sh, firstboot.sh and the bin/ helpers.

: "${DRY_RUN:=0}"
WARNINGS=()

if [[ -t 1 ]]; then
    C_B=$'\e[1m' C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_C=$'\e[36m' C_0=$'\e[0m'
else
    C_B='' C_R='' C_G='' C_Y='' C_C='' C_0=''
fi

info() { printf '%s==>%s %s%s%s\n' "$C_G" "$C_0" "$C_B" "$*" "$C_0"; }
log()  { printf '%s  ->%s %s\n' "$C_C" "$C_0" "$*"; }
warn() { printf '%s==> WARNING:%s %s\n' "$C_Y" "$C_0" "$*" >&2; WARNINGS+=("$*"); }
die()  { printf '%s==> ERROR:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Run a command, or only print it in dry-run mode.
run() {
    if (( DRY_RUN )); then
        printf '[dry-run]'; printf ' %q' "$@"; printf '\n'
    else
        "$@"
    fi
}

# put PATH [MODE] < content : atomically write stdin to PATH (dry-run aware).
put() {
    local path=$1 mode=${2:-644} tmp
    if (( DRY_RUN )); then
        printf '[dry-run] write %s (mode %s)\n' "$path" "$mode"
        cat >/dev/null
        return 0
    fi
    install -d -m 755 "$(dirname "$path")"
    tmp=$(mktemp "${path}.XXXXXX")
    cat >"$tmp"
    chmod "$mode" "$tmp"
    mv -f "$tmp" "$path"
}

# set_kv FILE KEY VALUE : set KEY="VALUE" (shell-style) in FILE, append if missing.
set_kv() {
    local file=$1 key=$2 value=$3
    if (( DRY_RUN )); then printf '[dry-run] %s: %s="%s"\n' "$file" "$key" "$value"; return 0; fi
    if grep -qE "^[#[:space:]]*${key}=" "$file" 2>/dev/null; then
        sed -i -E "s|^[#[:space:]]*${key}=.*|${key}=\"${value}\"|" "$file"
    else
        printf '%s="%s"\n' "$key" "$value" >>"$file"
    fi
}

# ---------------------------------------------------------------- prompts
# All prompts write to stderr so they work inside $(...).

ask() {   # ask PROMPT [DEFAULT]
    local reply
    read -r -p "$1${2:+ [$2]}: " reply </dev/tty
    printf '%s' "${reply:-${2-}}"
}

ask_yn() {   # ask_yn PROMPT [y|n] -> exit status
    local def=${2:-y} reply
    read -r -p "$1 [$( [[ $def == y ]] && echo Y/n || echo y/N )]: " reply </dev/tty
    reply=${reply:-$def}
    [[ ${reply,,} == y* ]]
}

ask_secret() {   # ask_secret PROMPT [confirm=1] -> secret on stdout
    local a b confirm=${2:-1}
    while :; do
        read -r -s -p "$1: " a </dev/tty; printf '\n' >&2
        [[ -n $a ]] || { printf 'Empty value, try again.\n' >&2; continue; }
        (( confirm )) || break
        read -r -s -p "Repeat: " b </dev/tty; printf '\n' >&2
        [[ $a == "$b" ]] && break
        printf 'Values do not match, try again.\n' >&2
    done
    printf '%s' "$a"
}

choose() {   # choose PROMPT ITEM... -> chosen item on stdout
    local prompt=$1; shift
    local i=1 item reply
    for item in "$@"; do printf '  %d) %s\n' "$i" "$item" >&2; i=$((i + 1)); done
    while :; do
        read -r -p "$prompt [1-$#]: " reply </dev/tty
        [[ $reply =~ ^[0-9]+$ ]] && (( reply >= 1 && reply <= $# )) && break
    done
    printf '%s' "${!reply}"
}

# ---------------------------------------------------------------- config

# Print package/word list from a file: strips comments and blank lines.
read_list() {
    local f
    for f in "$@"; do
        [[ -f $f ]] || continue
        sed -e 's/#.*//' "$f" | tr -s '[:space:]' '\n' | sed '/^$/d'
    done
}

load_settings() {
    # shellcheck source=../config/settings.conf
    source "$ARCH_SETUP_ROOT/config/settings.conf"
    # Installed system: username/hostname chosen during install.
    if [[ -r $ARCH_SETUP_ROOT/state/install.env ]]; then
        # shellcheck source=/dev/null
        source "$ARCH_SETUP_ROOT/state/install.env"
    fi
}

valid_hostname() { [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; }
valid_username() { [[ $1 =~ ^[a-z_][a-z0-9_-]{0,31}$ && $1 != root ]]; }

in_chroot() { systemd-detect-virt --chroot >/dev/null 2>&1; }

# Run a shell snippet as the target user with a sane environment.
as_user() {
    local home="/home/$USERNAME"
    if (( DRY_RUN )); then printf '[dry-run] (as %s) %s\n' "$USERNAME" "$1"; return 0; fi
    runuser -u "$USERNAME" -- env -i \
        HOME="$home" USER="$USERNAME" LOGNAME="$USERNAME" SHELL=/bin/bash \
        LANG="${LANG_DEFAULT:-C.UTF-8}" TERM="${TERM:-linux}" \
        GOPATH="$home/Develop/go" GIT_TERMINAL_PROMPT=0 \
        PATH="$home/.local/bin:$home/.cargo/bin:$home/Develop/go/bin:/usr/local/bin:/usr/bin" \
        bash -c "$1"
}

# Failed items that can be retried after first boot. Each is a small bash
# script run by arch-setup-post in a terminal, as the user (use sudo for root
# parts), with set -e. First line: description. Commands come on stdin.
PENDING_DIR=${ARCH_SETUP_PENDING_DIR:-/var/lib/arch-setup/pending}
pending_add() {   # pending_add ID DESCRIPTION <<'EOF' ... EOF
    local id=$1 desc=$2 body
    body=$(cat)
    printf '# %s\nset -e\n%s\n' "$desc" "$body" | put "$PENDING_DIR/$id.sh" 644
    log "will be offered again by the post-install script on first login: $id"
}

print_pending() {
    local f
    compgen -G "$PENDING_DIR/*.sh" >/dev/null || return 0
    printf '\n%sNot completed, offered again on first login (arch-setup-post):%s\n' "$C_Y" "$C_0"
    for f in "$PENDING_DIR"/*.sh; do printf '  - %s: %s\n' "$(basename "$f" .sh)" "$(sed -n '1s/^# *//p' "$f")"; done
}

print_warnings() {
    (( ${#WARNINGS[@]} )) || return 0
    printf '\n%sWarnings during this run:%s\n' "$C_Y" "$C_0"
    printf '  - %s\n' "${WARNINGS[@]}"
}
