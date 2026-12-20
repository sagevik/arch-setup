#!/usr/bin/env bash
# Phase D: work that needs a booted system. Run once by
# arch-setup-firstboot.service (or by setup.sh on an installed system):
#   firewall rules, libvirt storage pool, baseline snapshot (appears in the GRUB
#   snapshots menu) and the verification report.
set -Euo pipefail

ARCH_SETUP_ROOT=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
export ARCH_SETUP_ROOT
for m in common boot; do
    # shellcheck source=/dev/null
    source "$ARCH_SETUP_ROOT/lib/$m.sh"
done
load_settings
DISABLE=1; [[ ${1-} == --no-disable ]] && DISABLE=0

echo "=== arch-setup firstboot $(date -Is) ==="
mkdir -p /var/log/arch-setup /var/lib/arch-setup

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

# Left behind only if setup.sh died during the AUR step (passwordless pacman).
rm -f /etc/sudoers.d/99-arch-setup-aur
if have ufw; then firewall || warn "firewall setup failed"; fi
if have virsh; then "$ARCH_SETUP_ROOT/bin/arch-setup-vmpool" "$USERNAME" || warn "libvirt pool setup failed"; fi
baseline_snapshot || warn "baseline snapshot failed"
"$ARCH_SETUP_ROOT/bin/arch-setup-verify" --system || true
touch /var/lib/arch-setup/firstboot.done
if (( DISABLE )); then systemctl disable arch-setup-firstboot.service || true; fi
print_warnings
