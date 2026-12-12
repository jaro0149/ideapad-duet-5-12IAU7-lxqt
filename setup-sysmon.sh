#!/usr/bin/env bash
# CPU (per core), RAM and swap graphs plus Intel iGPU load in the LXQt panel,
# using lxqt-panel's built-in "System Statistics" plugin (libsysstat.so) and
# its "Custom Command" plugin (libcustomcommand.so).
#
# One plugin instance shows one data source, so this adds:
#   sysmon-cpu0 .. sysmon-cpuN-1   one CPU graph per core (cpu0..cpuN-1)
#   sysmon-mem                     RAM (apps / buffers / cache)
#   sysmon-swap                    swap (zram + swap file together)
#   sysmon-gpu                     text "GPU  9%": iGPU busy, from the driver's
#                                  sleep (RC6) counter, by sysmon/sysmon-gpu
#                                  installed to ~/.local/bin (no root needed)
# placed first on the right side of the panel (right after the taskbar).
# Hover a graph for exact values; right-click it -> Configure "System
# Statistics" to change colours, width or interval.
#
# lxqt-panel writes its whole config back when it exits, so the panel is
# stopped through lxqt-session first, panel.conf is edited, then the panel is
# started again. A copy of the original is kept as panel.conf.bak-sysmon.
#
# Usage (as your normal user):
#   ./setup-sysmon.sh              add or update the widgets (safe to rerun)
#   ./setup-sysmon.sh status       list the widgets present in panel.conf
#   ./setup-sysmon.sh uninstall    remove the widgets and sysmon-gpu again
set -euo pipefail

if [[ $EUID -eq 0 ]]; then
    echo "Do not run this with sudo: run it as your normal user: $0" >&2
    exit 1
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/lxqt/panel.conf"
GPU_BIN="$HOME/.local/bin/sysmon-gpu"
MODULE=lxqt-panel.desktop
CMD="${1:-install}"

session_running() {
    busctl --user status org.lxqt.session >/dev/null 2>&1
}

stop_panel() {
    if session_running; then
        busctl --user call org.lxqt.session /LXQtSession org.lxqt.session stopModule s "$MODULE"
    else
        pkill -x -u "$USER" lxqt-panel || true
    fi
    for _ in $(seq 50); do
        pgrep -x -u "$USER" lxqt-panel >/dev/null || return 0
        sleep 0.1
    done
    echo "lxqt-panel did not stop; not editing $CONF" >&2
    exit 1
}

start_panel() {
    if session_running; then
        busctl --user call org.lxqt.session /LXQtSession org.lxqt.session startModule s "$MODULE"
    else
        echo "No LXQt session found: the widgets appear at the next login."
    fi
}

# edit_conf install|uninstall|status
edit_conf() {
    python3 -I - "$CONF" "$1" "$(nproc --all)" "$GPU_BIN" <<'PY'
import configparser, os, sys
path, action, ncpu, gpu_bin = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
PREFIX = "sysmon-"

cp = configparser.RawConfigParser(strict=False, delimiters=("=",))
cp.optionxform = str
cp.read(path)

panel = cp.get("General", "panels", fallback="panel1").split(",")[0].strip()
if not cp.has_section(panel):
    sys.exit(f"{path}: no [{panel}] section")
plugins = [p.strip() for p in cp.get(panel, "plugins", fallback="").split(",") if p.strip()]
ours = [p for p in plugins if p.startswith(PREFIX)]

if action == "status":
    if not ours:
        print("Not installed: no sysmon-* widgets in", path)
    for name in ours:
        s = cp[name] if cp.has_section(name) else {}
        if s.get("type") == "customcommand":
            dtype, source = "command", s.get("command", "?")
        else:
            dtype, source = s.get("data\\type", "?"), s.get("data\\source", "?")
        print(f"  {name:14} {dtype:7} {source}")
    sys.exit(0)

# drop our widgets (also on install, so a rerun replaces them)
plugins = [p for p in plugins if not p.startswith(PREFIX)]
for sec in cp.sections():
    if sec.startswith(PREFIX):
        cp.remove_section(sec)

if action == "install":
    common = {
        "type": "sysstat",
        "alignment": "Right",
        "graph\\updateInterval": "1",
        "graph\\useThemeColours": "true",
        "grid\\lines": "1",
        "title\\label": "",
    }
    new = []
    for i in range(ncpu):
        name = f"{PREFIX}cpu{i}"
        cp[name] = dict(common, **{
            "data\\type": "CPU",
            "data\\source": f"cpu{i}",
            # pure load; with frequency on, the graph mixes in clock speed
            "cpu\\useFrequency": "false",
            "graph\\minimalSize": "16",
        })
        new.append(name)
    for name, source in (("mem", "memory"), ("swap", "swap")):
        cp[PREFIX + name] = dict(common, **{
            "data\\type": "Memory",
            "data\\source": source,
            "graph\\minimalSize": "24",
        })
        new.append(PREFIX + name)
    # the helper prints one line a second; the widget shows the latest line
    cp[PREFIX + "gpu"] = {
        "type": "customcommand",
        "alignment": "Right",
        "command": gpu_bin,
        "runWithBash": "false",
        "continuousOutput": "true",
        "repeat": "false",
    }
    new.append(PREFIX + "gpu")
    # first on the right side: the taskbar stretches and splits the panel,
    # so right after it; without a taskbar, after the last left-aligned plugin
    if "taskbar" in plugins:
        at = plugins.index("taskbar") + 1
    else:
        left = [i for i, p in enumerate(plugins)
                if cp.get(p, "alignment", fallback="") == "Left"]
        at = left[-1] + 1 if left else len(plugins)
    plugins[at:at] = new

cp.set(panel, "plugins", ", ".join(plugins))
tmp = path + ".tmp"
with open(tmp, "w") as f:
    cp.write(f, space_around_delimiters=False)
os.replace(tmp, path)
print(("Added: " + ", ".join(new)) if action == "install" else f"Removed {len(ours)} widget(s)")
PY
}

case "$CMD" in
    install|uninstall)
        if [[ ! -f "$CONF" ]]; then
            echo "$CONF not found: log in to LXQt once first." >&2
            exit 1
        fi
        [[ -f "$CONF.bak-sysmon" ]] || cp -p "$CONF" "$CONF.bak-sysmon"
        if [[ $CMD == install ]]; then
            echo "==> Installing $GPU_BIN"
            install -D -m 755 "$HERE/sysmon/sysmon-gpu" "$GPU_BIN"
        fi
        echo "==> Stopping lxqt-panel"
        stop_panel
        echo "==> Editing $CONF"
        edit_conf "$CMD" || { start_panel; exit 1; }
        echo "==> Starting lxqt-panel"
        start_panel
        if [[ $CMD == uninstall ]]; then
            rm -f "$GPU_BIN"
        fi
        ;;
    status)
        edit_conf status
        ;;
    *)
        echo "Usage: $0 [install|status|uninstall]" >&2
        exit 2
        ;;
esac
