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

# Check that the DKMS module was built and installed for every kernel. On
# failure, keep the build logs where they survive the install.
nvidia_check_dkms() {
    local kver ok=1 status logdir=/var/log/arch-setup
    status=$(dkms status nvidia 2>&1 || true)
    for kver in $(installed_kvers); do
        if grep -F ", $kver," <<<"$status" | grep -q ': installed'; then
            log "nvidia DKMS module: $kver OK"
        else
            ok=0
            warn "nvidia DKMS module NOT built for $kver"
        fi
    done
    if (( ! ok )); then
        mkdir -p "$logdir"
        printf '%s\n' "$status" > "$logdir/nvidia-dkms-status.txt"
        local f
        for f in /var/lib/dkms/nvidia/*/build/make.log /var/lib/dkms/nvidia/*/*/*/log/make.log; do
            [[ -f $f ]] && cp "$f" "$logdir/nvidia-dkms-$(echo "${f#/var/lib/dkms/nvidia/}" | tr / _)"
        done
        warn "DKMS logs saved to $logdir/nvidia-dkms-*. The iGPU still drives the panel; the dGPU stays unused until fixed (dkms autoinstall)."
    fi
    (( ok ))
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
