#!/usr/bin/env bash
# Change screen brightness by a percentage step without root, via systemd-logind.
# Usage: duet-brightness up|down [step-percent]
set -euo pipefail

DIR="$(ls -d /sys/class/backlight/* | head -n1)"
NAME="$(basename "$DIR")"
MAX="$(<"$DIR/max_brightness")"
CUR="$(<"$DIR/brightness")"
STEP=$(( MAX * ${2:-10} / 100 ))
MIN=$(( MAX * 3 / 100 ))   # never go fully dark

case "${1:-}" in
    up)   NEW=$(( CUR + STEP )) ;;
    down) NEW=$(( CUR - STEP )) ;;
    *)    echo "Usage: $0 up|down [step-percent]" >&2; exit 1 ;;
esac
(( NEW > MAX )) && NEW=$MAX
(( NEW < MIN )) && NEW=$MIN

busctl call org.freedesktop.login1 /org/freedesktop/login1/session/auto \
    org.freedesktop.login1.Session SetBrightness ssu backlight "$NAME" "$NEW"
