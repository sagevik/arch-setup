#!/usr/bin/env bash
# Phase D: work that needs a booted system. Run once by
# arch-setup-firstboot.service (or by setup.sh on an installed system).
#   firewall rules, libvirt storage pool, baseline snapshot, verification report.
set -Euo pipefail

ARCH_SETUP_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
export ARCH_SETUP_ROOT
for m in common hw boot; do
    # shellcheck source=/dev/null
    source "$ARCH_SETUP_ROOT/lib/$m.sh"
done
load_settings
DISABLE=1; [[ ${1-} == --no-disable ]] && DISABLE=0

echo "=== arch-setup firstboot $(date -Is) ==="

# The build sudoers drop-in must never survive the install.
rm -f /etc/sudoers.d/99-arch-setup-build

firewall() {
    info "Firewall (ufw)"
    ufw default deny incoming
    ufw default allow outgoing
    # libvirt NAT network: DNS + DHCP for guests, forwarding
    ufw allow in on virbr0 to any port 53 proto udp
    ufw allow in on virbr0 to any port 53 proto tcp
    ufw allow in on virbr0 to any port 67 proto udp
    ufw route allow in on virbr0
    # Syncthing, private networks only
    local net
    for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
        ufw allow from "$net" to any port 22000 proto tcp
        ufw allow from "$net" to any port 22000 proto udp
        ufw allow from "$net" to any port 21027 proto udp
    done
    ufw --force enable
}

qemu_user() {
    local u
    u=$(sed -nE 's/^\s*user\s*=\s*"([^"]+)".*/\1/p' /etc/libvirt/qemu.conf 2>/dev/null | tail -n1)
    [[ -n $u ]] && { echo "$u"; return; }
    id libvirt-qemu >/dev/null 2>&1 && { echo libvirt-qemu; return; }
    echo nobody
}

vm_pool() {
    info "libvirt storage pool 'default' -> ~/$VM_IMAGES_DIR"
    local dir="/home/$USERNAME/$VM_IMAGES_DIR" qu p
    install -d -o "$USERNAME" -g "$USERNAME" "$dir"
    qu=$(qemu_user)
    # Traverse-only access for the qemu user on the way to the pool directory.
    p=$dir
    while p=$(dirname "$p"); [[ $p != /home && $p != / ]]; do
        setfacl -m "u:$qu:x" "$p"
    done
    setfacl -m "u:$qu:rwx" "$dir"
    local v="virsh -c qemu:///system"
    if $v pool-info default >/dev/null 2>&1; then
        local target vols
        target=$($v pool-dumpxml default | sed -nE 's|.*<path>(.*)</path>.*|\1|p' | head -n1)
        if [[ $target != "$dir" ]]; then
            vols=$($v vol-list default 2>/dev/null | tail -n +3 | sed '/^$/d' | wc -l || echo 0)
            if [[ ! -d $target || $vols -eq 0 ]]; then
                $v pool-destroy default >/dev/null 2>&1 || true
                $v pool-undefine default
            else
                warn "pool 'default' points to $target and has volumes: left unchanged"
                return 0
            fi
        else
            return 0
        fi
    fi
    $v pool-define-as default dir --target "$dir"
    $v pool-autostart default
    $v pool-start default
}

main() {
    mkdir -p /var/log/arch-setup /var/lib/arch-setup
    firewall || warn "firewall setup failed"
    vm_pool || warn "libvirt pool setup failed"
    baseline_snapshot || warn "baseline snapshot failed"
    "$ARCH_SETUP_ROOT/bin/arch-setup-verify" --system || true
    touch /var/lib/arch-setup/firstboot.done
    if (( DISABLE )); then systemctl disable arch-setup-firstboot.service || true; fi
    print_warnings
}

main
