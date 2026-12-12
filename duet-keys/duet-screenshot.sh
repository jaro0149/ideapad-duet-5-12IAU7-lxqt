#!/bin/sh
# Screenshot for the LXQt Wayland session on Miriway (grim + slurp).
#   duet-screenshot          whole screen
#   duet-screenshot region   select an area (touch, stylus or mouse; Esc cancels)
# Saves to ~/Pictures/Screenshots and copies the image to the clipboard.
DIR="$(xdg-user-dir PICTURES 2>/dev/null || echo "$HOME/Pictures")/Screenshots"
mkdir -p "$DIR"
FILE="$DIR/Screenshot_$(date +%Y-%m-%d_%H-%M-%S).png"

if [ "${1:-}" = "region" ]; then
    GEOM="$(slurp)" || exit 0          # cancelled
    grim -g "$GEOM" "$FILE" || exit 1
else
    grim "$FILE" || exit 1
fi

wl-copy --type image/png < "$FILE"
notify-send -a Screenshot -i "$FILE" "Screenshot saved" "$FILE (also copied to clipboard)" 2>/dev/null
exit 0
