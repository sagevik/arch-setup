# NVIDIA driver (open kernel modules, DKMS) for hybrid Intel/AMD + NVIDIA laptops.
# Turing (TU) and newer only. Mango keeps running on the iGPU; the dGPU is used
# for render offload (gpu-run / prime-run), CUDA/OpenCL and, when something is
# plugged into an output wired to it, for those displays (see mango-session).

# Driver packages. lib32-* are left out: they need [multilib] and only serve
# 32-bit apps (Steam, Wine). egl-*, libvdpau, linux-firmware-nvidia come as deps.
nvidia_packages() {
    local k
    for k in "${KERNELS[@]}"; do echo "$k-headers"; done   # DKMS builds against these
    # pahole: Arch kernels have BTF for modules; without it the final module
    # link step fails ("FAILED: load BTF from nvidia.ko.BTF.1"), and dkms
    # does not pull it in.
    echo pahole
    printf '%s\n' dkms nvidia-open-dkms nvidia-utils opencl-nvidia libva-nvidia-driver
}

nvidia_wanted() { (( ${NVIDIA:-0} )) && [[ ${NVIDIA_FAMILY-} == open ]]; }

# Driver userspace present in ROOT (used for the mkinitcpio layout).
nvidia_installed() { [[ -e ${1-}/usr/bin/nvidia-smi ]]; }

# Kernel versions installed (dirs in /usr/lib/modules that belong to a kernel package).
installed_kvers() {
    local d
    for d in /usr/lib/modules/*/; do
        [[ -f $d/pkgbase ]] && basename "$d"
    done
    return 0
}

nvidia_dkms_ok() {   # nvidia_dkms_ok KVER
    grep -F ", $1," <<<"$(dkms status nvidia 2>/dev/null)" | grep -q ': installed'
}

# Check the DKMS module for every kernel. A kernel that is missing gets one
# explicit retry (dkms autoinstall -k, what fixed it by hand). Logs go to
# /var/log/arch-setup/nvidia-dkms-*; anything still missing is handed to the
# post-install script.
nvidia_check_dkms() {
    local kver failed=() logdir=/var/log/arch-setup f
    mkdir -p "$logdir"
    for kver in $(installed_kvers); do
        if nvidia_dkms_ok "$kver"; then log "nvidia DKMS module: $kver OK"; continue; fi
        warn "nvidia DKMS module not built for $kver, retrying: dkms autoinstall -k $kver"
        dkms autoinstall -k "$kver" >"$logdir/nvidia-dkms-autoinstall-$kver.log" 2>&1 || true
        for f in /var/lib/dkms/nvidia/*/build/make.log /var/lib/dkms/nvidia/*/"$kver"/*/log/make.log; do
            [[ -f $f ]] && cp "$f" "$logdir/nvidia-dkms-make-$kver.log"
        done
        if nvidia_dkms_ok "$kver"; then
            log "nvidia DKMS module: $kver OK after retry"
        else
            failed+=("$kver")
            warn "nvidia DKMS module still missing for $kver (logs: $logdir/nvidia-dkms-*-$kver.log)"
        fi
    done
    dkms status >"$logdir/nvidia-dkms-status.txt" 2>&1 || true
    (( ${#failed[@]} )) || return 0
    local hdrs=() k
    for k in "${KERNELS[@]}"; do hdrs+=("$k-headers"); done
    {
    echo "sudo pacman -S --needed --noconfirm pahole dkms ${hdrs[*]}"
    cat <<'EOF'
rc=0
for d in /usr/lib/modules/*/; do
    [ -f "$d/pkgbase" ] || continue
    k=$(basename "$d")
    if dkms status nvidia | grep -F ", $k," | grep -q ': installed'; then echo "$k: already built"; continue; fi
    sudo dkms autoinstall -k "$k" || true
    if dkms status nvidia | grep -F ", $k," | grep -q ': installed'; then echo "$k: OK"; else echo "$k: FAILED (see /var/lib/dkms/nvidia/*/build/make.log)"; rc=1; fi
done
[ "$rc" -eq 0 ] && echo "Reboot to load the NVIDIA driver."
exit "$rc"
EOF
    } | pending_add nvidia-dkms "NVIDIA driver: build the DKMS module for: ${failed[*]}"
    return 1
}

setup_nvidia() {
    if ! nvidia_wanted; then
        case ${NVIDIA_FAMILY-} in
            legacy580)   warn "NVIDIA Pascal/Maxwell/Volta: needs nvidia-580xx-dkms (AUR), not installed; nouveau in use" ;;
            unsupported) warn "NVIDIA Kepler or older: no current driver; nouveau in use" ;;
        esac
        log "No NVIDIA driver to install"
        return 0
    fi
    info "NVIDIA driver (nvidia-open-dkms, kernels: ${KERNELS[*]})"
    local pkgs
    mapfile -t pkgs < <(nvidia_packages)
    # Separate transaction so a failed DKMS build is visible and checked here.
    run pacman -S --needed --noconfirm "${pkgs[@]}" || warn "pacman reported errors installing the NVIDIA driver"
    if (( ! DRY_RUN )); then nvidia_check_dkms || true; fi

    # Runtime D3 (dGPU powers off when idle). Ampere+ notebooks do this by
    # default; Turing needs fine-grained mode set explicitly. The udev rule lets
    # the PCI function runtime-suspend.
    if (( IS_LAPTOP )); then
        if [[ ${NVIDIA_GEN-} == turing ]]; then
            put /etc/modprobe.d/arch-setup-nvidia-pm.conf 644 <<'EOF'
# Managed by arch-setup: runtime D3 (fine-grained) for Turing notebook GPUs.
options nvidia NVreg_DynamicPowerManagement=0x02
EOF
        fi
        put /etc/udev/rules.d/80-arch-setup-nvidia-pm.rules 644 <<'EOF'
# Managed by arch-setup: allow the NVIDIA dGPU (VGA / 3D controller) to runtime-suspend.
ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030000", TEST=="power/control", ATTR{power/control}="auto"
ACTION=="add|bind", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x030200", TEST=="power/control", ATTR{power/control}="auto"
EOF
    fi
    # The initramfs is rebuilt by the boot step: without the kms hook (keeps
    # nouveau out of early boot), iGPU driver in MODULES instead.
}
