#!/usr/bin/env bash
# Phase D: work that needs a booted system. Run once by
# arch-setup-firstboot.service (or by setup.sh on an installed system):
#   baseline snapshot (appears in the GRUB snapshots menu) and the verification report.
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
baseline_snapshot || warn "baseline snapshot failed"
"$ARCH_SETUP_ROOT/bin/arch-setup-verify" --system || true
touch /var/lib/arch-setup/firstboot.done
if (( DISABLE )); then systemctl disable arch-setup-firstboot.service || true; fi
print_warnings
