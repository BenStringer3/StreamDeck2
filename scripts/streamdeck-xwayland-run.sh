#!/bin/sh
# Run a Sunshine app on streamdeck-sway's Xwayland. Sunshine expands $(...) in app commands itself
# and splits them on spaces, so the dynamic display is read here rather than in apps.json.
DISPLAY=$(cat /run/streamdeck-sway/display) || exit 1
export DISPLAY
exec "$@"
