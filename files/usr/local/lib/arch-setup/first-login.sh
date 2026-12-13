#!/usr/bin/env bash
# One-time user setup on the first graphical login (started by mango-session).
# On a keep-home reinstall the marker already exists, so existing settings stay.
set -u
state="${XDG_STATE_HOME:-$HOME/.local/state}/arch-setup"
mkdir -p "$state"

s() { gsettings set org.gnome.desktop.interface "$1" "$2"; }
s gtk-theme 'Adwaita'
s icon-theme 'Adwaita'
s cursor-theme 'Adwaita'
s cursor-size 24
s color-scheme 'prefer-dark'
s font-name 'Adwaita Sans 11'
s monospace-font-name 'Adwaita Mono 11'

# (XDG user dirs are created by setup.sh)

touch "$state/first-login-done"
sleep 10   # let the bar (notification daemon) start
notify-send -a arch-setup "Welcome" \
    "First-login setup done. Run 'arch-setup-verify' for the post-install report." || true
