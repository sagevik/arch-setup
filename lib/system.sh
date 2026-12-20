# shellcheck shell=bash
# System configuration (/etc, /usr/local) and services. Idempotent.

install_static_files() {
    local f rel mode b
    info "Installing arch-setup system files"
    while IFS= read -r -d '' f; do
        rel=${f#"$ARCH_SETUP_ROOT/files"}
        mode=644; [[ -x $f ]] && mode=755
        run install -Dm "$mode" "$f" "$rel"
    done < <(find "$ARCH_SETUP_ROOT/files" -type f -print0)
    for b in arch-setup-verify arch-setup-post arch-setup-sysfiles arch-setup-snapshots arch-setup-apps arch-setup-vmpool arch-setup-update arch-setup-rollback arch-setup-cleanup-old-root arch-setup-printer; do
        run ln -sf "$ARCH_SETUP_ROOT/bin/$b" "/usr/local/bin/$b"
    done
    # gpu-run is also available as prime-run (unless nvidia-prime provides it).
    [[ -e /usr/bin/prime-run ]] || run ln -sf /usr/local/bin/gpu-run /usr/local/bin/prime-run
    # Scripts and the quickshell bar call powerprofilesctl; tlp-pd provides tlpctl.
    if have tlpctl && ! pacman -Qqo /usr/bin/powerprofilesctl >/dev/null 2>&1; then
        run ln -sf /usr/bin/tlpctl /usr/local/bin/powerprofilesctl
    fi
}

configure_pacman() {
    info "pacman / reflector"
    run sed -i -E 's/^#?Color$/Color/; s/^#?ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf
    put /etc/xdg/reflector/reflector.conf 644 <<EOF
--save /etc/pacman.d/mirrorlist
--protocol https
--country $REFLECTOR_COUNTRIES
--latest 20
--sort rate
EOF
}

configure_system() {
    info "System configuration"
    write_vconsole ""
    put /etc/systemd/zram-generator.conf 644 <<'EOF'
[zram0]
compression-algorithm = zstd
EOF
    # Lid: handled by ~/.config/mango/scripts/lid.sh + kanshi clamshell profiles.
    put /etc/systemd/logind.conf.d/lid.conf 644 <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
EOF
    # nss-mdns: resolve .local names (printer discovery)
    if [[ -f /etc/nsswitch.conf ]] && ! grep -q mdns_minimal /etc/nsswitch.conf; then
        run sed -i -E 's/^(hosts:.*)\bresolve\b/\1mdns_minimal [NOTFOUND=return] resolve/' /etc/nsswitch.conf
    fi
    if (( IS_LAPTOP && HAS_BATTERY )); then
        put /etc/tlp.d/10-arch-setup.conf 644 <<EOF
# Managed by arch-setup. The battery script can change these until next boot.
START_CHARGE_THRESH_BAT0=$CHARGE_START
STOP_CHARGE_THRESH_BAT0=$CHARGE_STOP
EOF
    fi
    # Login: plain getty prompt on tty1 (username + password); Mango starts after
    # login via /etc/zsh/zlogin. Remove any autologin left by older versions.
    run rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
}

configure_user_account() {
    local g
    for g in ${USER_GROUPS//,/ }; do
        getent group "$g" >/dev/null || run groupadd -r "$g"
    done
    run usermod -aG "$USER_GROUPS" -s "$USER_SHELL" "$USERNAME"
}

enable_services() {
    info "Enabling services"
    # libvirt sockets are enabled by the optional virtualization group.
    local units=(NetworkManager.service systemd-timesyncd.service bluetooth.service ufw.service
                 avahi-daemon.service cups.socket paccache.timer reflector.timer)
    (( IS_LAPTOP )) && units+=(tlp.service)
    local u
    for u in "${units[@]}"; do
        if systemctl cat "$u" >/dev/null 2>&1; then run systemctl enable "$u"; else warn "unit not found: $u"; fi
    done
    if (( IS_LAPTOP )) && systemctl cat tlp.service >/dev/null 2>&1; then
        run systemctl mask systemd-rfkill.service systemd-rfkill.socket   # required by TLP
    fi
    # Per-user: GNOME keyring's SSH agent (SSH_AUTH_SOCK is set by mango-session).
    if [[ -e /usr/lib/systemd/user/gcr-ssh-agent.socket ]]; then
        run systemctl --global enable gcr-ssh-agent.socket
    fi
}
