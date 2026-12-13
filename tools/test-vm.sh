#!/usr/bin/env bash
# test-vm.sh: run the installer in a throw-away UEFI QEMU VM before using it on hardware.
#   tools/test-vm.sh archlinux-x86_64.iso     # boot the ISO with an empty 40G disk
#   tools/test-vm.sh                          # boot the installed VM disk again
#
# Inside the ISO the repo is shared read-only via 9p:
#   mkdir /root/arch-setup && mount -t 9p -o trans=virtio,ro archsetup /root/arch-setup
#   cp -a /root/arch-setup /root/src && cd /root/src && ./install.sh --host vmtest
# (or git clone https://github.com/sagevik/arch-setup.git).
# Needs: qemu-full (or qemu-desktop) and edk2-ovmf on the host.
set -euo pipefail

repo=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
dir=${XDG_CACHE_HOME:-$HOME/.cache}/arch-setup-vm
mkdir -p "$dir"
disk=$dir/disk.qcow2
vars=$dir/OVMF_VARS.4m.fd
code=/usr/share/edk2/x64/OVMF_CODE.4m.fd
[[ -f $code ]] || { echo "edk2-ovmf not installed ($code missing)" >&2; exit 1; }
[[ -f $vars ]] || cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$vars"
[[ -f $disk ]] || qemu-img create -f qcow2 "$disk" 40G

cdrom=()
if [[ -n ${1-} ]]; then cdrom=(-drive "file=$1,media=cdrom,readonly=on" -boot order=d); fi

exec qemu-system-x86_64 \
    -enable-kvm -machine q35 -cpu host -smp 4 -m 8G \
    -drive "if=pflash,format=raw,readonly=on,file=$code" \
    -drive "if=pflash,format=raw,file=$vars" \
    -drive "file=$disk,if=virtio,format=qcow2" \
    "${cdrom[@]}" \
    -nic user,model=virtio-net-pci \
    -device virtio-vga-gl -display gtk,gl=on \
    -virtfs "local,path=$repo,mount_tag=archsetup,security_model=none,readonly=on" \
    -audiodev pipewire,id=snd -device intel-hda -device hda-duplex,audiodev=snd
