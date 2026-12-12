#!/usr/bin/env bash
# Bluetooth for the LXQt desktop: LXQt has no Bluetooth UI of its own.
# Installs Blueman (tray applet to scan, pair and connect, plus "Bluetooth
# Manager" in the menu) and makes sure the Bluetooth service is running.
#
# Usage (as your normal user; asks for sudo): ./setup-bluetooth.sh
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

PKGS=(blueman)

echo "==> Packages: ${PKGS[*]}"
MISSING=()
for p in "${PKGS[@]}"; do rpm -q "$p" >/dev/null 2>&1 || MISSING+=("$p"); done
if ((${#MISSING[@]})); then sudo dnf install -y "${MISSING[@]}"; else echo "already installed"; fi

echo "==> Bluetooth service"
sudo systemctl enable --now bluetooth.service
systemctl is-active bluetooth.service

echo "==> Blueman tray applet"
if pgrep -u "$(id -u)" -x blueman-applet >/dev/null; then
    echo "running"
else
    # Starts automatically at login (/etc/xdg/autostart/blueman.desktop); start it now too
    setsid -f blueman-applet </dev/null >/dev/null 2>&1 || true
    echo "started"
fi

echo
echo "Done. Pair devices from the Bluetooth icon in the panel tray."
