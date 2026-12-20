# shellcheck shell=bash
# Hardware detection. Results are plain variables, saved to state/hw.env by
# install.sh so the chroot phase uses the same values.

detect_hw() {
    CPU_VENDOR=other UCODE_PKG=''
    if grep -q GenuineIntel /proc/cpuinfo; then CPU_VENDOR=intel UCODE_PKG=intel-ucode
    elif grep -q AuthenticAMD /proc/cpuinfo; then CPU_VENDOR=amd UCODE_PKG=amd-ucode
    fi

    IGPU_VENDOR=none IGPU_DRIVER='' AMD_GPU=0 NVIDIA=0 NVIDIA_PCI='' NVIDIA_FAMILY='' NVIDIA_GEN='' VIRT_GPU=0
    local dev class vendor boot drv
    for dev in /sys/bus/pci/devices/*; do
        class=$(<"$dev/class")
        [[ $class == 0x03* ]] || continue
        vendor=$(<"$dev/vendor")
        boot=0; [[ -r $dev/boot_vga ]] && boot=$(<"$dev/boot_vga")
        drv=''; [[ -L $dev/driver ]] && drv=$(basename "$(readlink -f "$dev/driver")")
        case $vendor in
            0x8086)
                IGPU_VENDOR=intel
                IGPU_DRIVER=i915; [[ $drv == xe ]] && IGPU_DRIVER=xe ;;
            0x1002)
                AMD_GPU=1
                if (( boot )); then IGPU_VENDOR=amd IGPU_DRIVER=amdgpu; fi ;;
            0x10de)
                NVIDIA=1 NVIDIA_PCI=${dev##*/} ;;
            0x1af4|0x1234|0x15ad|0x80ee|0x1b36)
                VIRT_GPU=1 ;;
        esac
    done

    if (( NVIDIA )); then
        local name
        name=$(lspci -s "$NVIDIA_PCI" 2>/dev/null || true)
        if [[ $name =~ (TU|GA|GH|AD|GB)[0-9]{2,3} ]]; then
            NVIDIA_FAMILY=open
            [[ ${BASH_REMATCH[1]} == TU ]] && NVIDIA_GEN=turing
        elif [[ $name =~ (GP|GM|GV)[0-9]{2,3} ]]; then
            NVIDIA_FAMILY=legacy580
        elif [[ $name =~ (GK|GF)[0-9]{2,3} ]]; then
            NVIDIA_FAMILY=unsupported
        else
            NVIDIA_FAMILY=open
            warn "Could not identify NVIDIA generation from '${name:-?}', assuming Turing or newer."
        fi
    fi

    # Built-in panel resolution -> console font (unless set in settings.conf).
    PANEL_RES='' ; local m
    for m in /sys/class/drm/card*-eDP-*/modes /sys/class/drm/card*-LVDS-*/modes; do
        [[ -s $m ]] && { PANEL_RES=$(head -n1 "$m"); break; }
    done
    if [[ -z ${CONSOLE_FONT-} ]]; then
        CONSOLE_FONT=ter-v24b
        [[ $PANEL_RES =~ x([0-9]+) ]] && (( BASH_REMATCH[1] >= 2160 )) && CONSOLE_FONT=ter-v32b
    fi

    IS_LAPTOP=0
    case $(cat /sys/class/dmi/id/chassis_type 2>/dev/null || echo 0) in
        8|9|10|11|14|30|31|32) IS_LAPTOP=1 ;;
    esac
    HAS_BATTERY=0; [[ -d /sys/class/power_supply/BAT0 ]] && HAS_BATTERY=1
    PRODUCT=$(cat /sys/class/dmi/id/product_version 2>/dev/null || true)
}

save_hw() {   # save_hw FILE
    local prod=${PRODUCT//[^A-Za-z0-9 ._-]/}
    put "$1" 644 <<EOF
CPU_VENDOR=$CPU_VENDOR
UCODE_PKG=$UCODE_PKG
IGPU_VENDOR=$IGPU_VENDOR
IGPU_DRIVER=$IGPU_DRIVER
AMD_GPU=$AMD_GPU
NVIDIA=$NVIDIA
NVIDIA_PCI=$NVIDIA_PCI
NVIDIA_FAMILY=$NVIDIA_FAMILY
NVIDIA_GEN=$NVIDIA_GEN
VIRT_GPU=$VIRT_GPU
IS_LAPTOP=$IS_LAPTOP
PANEL_RES=$PANEL_RES
CONSOLE_FONT=$CONSOLE_FONT
HAS_BATTERY=$HAS_BATTERY
PRODUCT="$prod"
EOF
}

print_hw() {
    log "CPU: $CPU_VENDOR (${UCODE_PKG:-no microcode})"
    log "iGPU: $IGPU_VENDOR (${IGPU_DRIVER:-none})  AMD GPU: $AMD_GPU  virtual GPU: $VIRT_GPU"
    log "NVIDIA: $NVIDIA ${NVIDIA_FAMILY:+($NVIDIA_FAMILY${NVIDIA_GEN:+/$NVIDIA_GEN}, $NVIDIA_PCI)}"
    log "Laptop: $IS_LAPTOP  Battery: $HAS_BATTERY  Model: ${PRODUCT:-?}"
}

# Official-repo packages implied by the hardware. The NVIDIA driver is installed
# separately by the nvidia step (lib/nvidia.sh).
hw_packages() {
    [[ -n $UCODE_PKG ]] && echo "$UCODE_PKG"
    echo mesa vulkan-icd-loader vulkan-tools mesa-utils sof-firmware fwupd
    [[ $IGPU_VENDOR == intel ]] && echo vulkan-intel intel-media-driver
    (( AMD_GPU )) && echo vulkan-radeon
    (( IS_LAPTOP )) && echo tlp tlp-pd upower brightnessctl bolt
    return 0
}
