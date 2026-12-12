#!/usr/bin/env bash
# Power profiles (battery saving / balanced / performance) for the Duet 5,
# switchable from LXQt's battery tray icon.
#
# The ideapad_laptop driver exposes Lenovo's firmware modes as the ACPI
# platform profile (/sys/firmware/acpi/platform_profile):
#   low-power   = Lenovo Vantage "Battery Saving"
#   balanced    = "Intelligent Cooling" (balanced)
#   performance = "Extreme Performance"
# power-profiles-daemon switches that profile together with the CPU's energy/
# performance preference (intel_pstate EPP) and offers the standard D-Bus API
# (org.freedesktop.UPower.PowerProfiles). lxqt-powermanagement (>= 2.x) uses
# it to show a "Power profile" menu in its tray icon; it only needs the daemon.
#
# Usage (as your normal user; asks for sudo): ./setup-power-profiles.sh
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

CONF="${XDG_CONFIG_HOME:-$HOME/.config}/lxqt/lxqt-powermanagement.conf"

echo "==> power-profiles-daemon (needs sudo)"
if rpm -q tuned-ppd >/dev/null 2>&1; then
    # tuned-ppd provides the same D-Bus service and conflicts with it
    echo "Replacing tuned-ppd with power-profiles-daemon"
    sudo dnf swap -y tuned-ppd power-profiles-daemon
elif ! rpm -q power-profiles-daemon >/dev/null 2>&1; then
    sudo dnf install -y power-profiles-daemon
fi
sudo systemctl enable --now power-profiles-daemon.service

echo "==> LXQt: show the battery tray icon (holds the Power profile menu)"
python3 -I - "$CONF" <<'PY'
import configparser, os, sys
path = sys.argv[1]
cp = configparser.RawConfigParser(); cp.optionxform = str
if os.path.exists(path): cp.read(path)
if not cp.has_section("General"): cp.add_section("General")
cp.set("General", "showIcon", "true")
with open(path, "w") as f: cp.write(f, space_around_delimiters=False)
PY

echo
powerprofilesctl
echo "Platform profile: $(cat /sys/firmware/acpi/platform_profile)"
echo
echo "Done. Log out and back in; then right-click the battery icon in the panel"
echo "and use 'Power profile'. From a terminal: powerprofilesctl set power-saver|balanced|performance"
