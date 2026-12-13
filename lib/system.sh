# shellcheck shell=bash
# System configuration (/etc, /usr/local) and services. Idempotent.

install_static_files() {
    local f rel mode
    info "Installing arch-setup system files"
    while IFS= read -r -d '' f; do
        rel=${f#"$ARCH_SETUP_ROOT/files"}
        mode=644; [[ -x $f ]] && mode=755
        run install -Dm "$mode" "$f" "$rel"
    done < <(find "$ARCH_SETUP_ROOT/files" -type f -print0)
    local b
    for b in arch-setup-verify arch-setup-rollback arch-setup-cleanup-old-root; do
        run ln -sf "$ARCH_SETUP_ROOT/bin/$b" "/usr/local/bin/$b"
    done
}

configure_pacman() {
    info "pacman"
    run sed -i -E 's/^#?Color$/Color/; s/^#?ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf
}

configure_system() {
    info "System configuration"
    write_vconsole ""
    put /etc/systemd/zram-generator.conf 644 <<'EOF'
[zram0]
compression-algorithm = zstd
EOF
    # Login: plain getty prompt on tty1 (username + password); Mango starts after
    # login via /etc/zsh/zlogin. Remove any autologin left by older versions.
    run rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
}

configure_user_account() {
    run usermod -aG "$USER_GROUPS" -s "$USER_SHELL" "$USERNAME"
}

enable_services() {
    info "Enabling services"
    local u
    for u in NetworkManager.service systemd-timesyncd.service; do
        if systemctl cat "$u" >/dev/null 2>&1; then run systemctl enable "$u"; else warn "unit not found: $u"; fi
    done
}
