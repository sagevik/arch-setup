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
    run ln -sf gpu-run /usr/local/bin/prime-run
    run ln -sf "$ARCH_SETUP_ROOT/bin/arch-setup-verify" /usr/local/bin/arch-setup-verify
    run ln -sf "$ARCH_SETUP_ROOT/bin/arch-setup-printer" /usr/local/bin/arch-setup-printer
    run ln -sf "$ARCH_SETUP_ROOT/bin/arch-setup-cleanup-old-root" /usr/local/bin/arch-setup-cleanup-old-root
    # Scripts and the quickshell bar call powerprofilesctl; tlp-pd provides tlpctl.
    if have tlpctl && ! pacman -Qqo /usr/bin/powerprofilesctl >/dev/null 2>&1; then
        run ln -sf /usr/bin/tlpctl /usr/local/bin/powerprofilesctl
    fi
}

configure_pacman() {
    info "pacman / makepkg"
    run sed -i -E 's/^#?Color$/Color/; s/^#?ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf
    put /etc/makepkg.conf.d/arch-setup.conf 644 <<'EOF'
# Managed by arch-setup: fastest local (AUR) builds.
MAKEFLAGS="-j$(nproc)"
OPTIONS=(strip docs !libtool !staticlibs emptydirs zipman purge !debug !lto)
PKGEXT='.pkg.tar'
EOF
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
    # nss-mdns: resolve .local names (printer discovery)
    if ! grep -q mdns_minimal /etc/nsswitch.conf; then
        run sed -i -E 's/^(hosts:.*)\bresolve\b/\1mdns_minimal [NOTFOUND=return] resolve/' /etc/nsswitch.conf
    fi
    put /etc/systemd/logind.conf.d/lid.conf 644 <<'EOF'
# Lid handling is done by ~/.config/mango/scripts/lid.sh + kanshi profiles.
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
EOF
    put /etc/systemd/zram-generator.conf 644 <<'EOF'
[zram0]
compression-algorithm = zstd
EOF
    if (( IS_LAPTOP && HAS_BATTERY )); then
        put /etc/tlp.d/10-arch-setup.conf 644 <<EOF
# Managed by arch-setup. The battery script can change these until next boot.
START_CHARGE_THRESH_BAT0=$CHARGE_START
STOP_CHARGE_THRESH_BAT0=$CHARGE_STOP
EOF
    fi
    # Autologin on tty1 only with an encrypted disk (the LUKS passphrase authenticates).
    if (( ENCRYPT )); then
        put /etc/systemd/system/getty@tty1.service.d/autologin.conf 644 <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -f -- \\\\u' --noclear --autologin $USERNAME %I \$TERM
EOF
    else
        run rm -f /etc/systemd/system/getty@tty1.service.d/autologin.conf
    fi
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
    local units=(NetworkManager.service bluetooth.service systemd-timesyncd.service ufw.service
                 avahi-daemon.service cups.socket paccache.timer reflector.timer
                 virtqemud.socket virtnetworkd.socket virtstoraged.socket virtnodedevd.socket)
    (( IS_LAPTOP )) && units+=(tlp.service)
    local u
    for u in "${units[@]}"; do
        if systemctl cat "$u" >/dev/null 2>&1; then run systemctl enable "$u"; else warn "unit not found: $u"; fi
    done
    if (( IS_LAPTOP )); then run systemctl mask systemd-rfkill.service systemd-rfkill.socket; fi
    # Per-user units, enabled for all users (single-user machine).
    for u in gcr-ssh-agent.socket jottad.service; do
        if [[ -e /usr/lib/systemd/user/$u ]]; then
            run systemctl --global enable "$u"
        fi
    done
}
