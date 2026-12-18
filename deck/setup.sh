#!/usr/bin/env bash
# Set up a Steam Deck to stream from a StreamDeck2 host. Runs on the Deck, as the deck user, in
# Desktop Mode's Konsole or over SSH, with the host awake. Safe to re-run.
#
#   deck/setup.sh <host address> [app...]
#
# <host address> is the host's IP address (on the LAN, or on a VPN to stream away from home). Use an
# IP: Moonlight runs as a flatpak and resolves names through the router only.
#
# 1. Installs Moonlight (flatpak, per user) and streamdeck-stream into ~/.local/bin.
# 2. Pairs Moonlight with the host when it is not paired yet: prints a PIN to enter in the host's
#    Sunshine web UI.
# 3. Adds a Steam shortcut for each app the host offers (or only the [app...] named), which starts
#    streamdeck-stream: wake the host, stream the app, quit it when you exit the game in Steam.
#    StreamDeck2's own Desktop, Steam Big Picture and MoonDeckStream apps get none.
#
# Wake paths of your own go in ~/.config/streamdeck/wake.d/ (see deck/bin/streamdeck-stream).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
bin="$HOME/.local/bin"
moonlight_app=com.moonlight_stream.Moonlight
builtin_apps=("Desktop" "Steam Big Picture" "MoonDeckStream")

log() { printf '[streamdeck] %s\n' "$*"; }
die() { printf '[streamdeck] ERROR: %s\n' "$*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 <host address> [app...]"
host="$1"; shift
[ "$(id -u)" != 0 ] || die "run as the deck user, not root"

moonlight() {
    # Without a display (SSH) Moonlight's pairing window renders offscreen.
    local env=()
    [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || env=(--env=QT_QPA_PLATFORM=offscreen)
    flatpak run --command=moonlight "${env[@]}" "$moonlight_app" "$@"
}

# 1. Moonlight and streamdeck-stream.
if ! flatpak info "$moonlight_app" > /dev/null 2>&1; then
    log "installing Moonlight"
    flatpak remote-add --user --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
    flatpak install --user -y --noninteractive flathub "$moonlight_app"
fi
mkdir -p "$bin"
cmp -s "$here/bin/streamdeck-stream" "$bin/streamdeck-stream" \
    || { install -m 0755 "$here/bin/streamdeck-stream" "$bin/streamdeck-stream"; log "installed $bin/streamdeck-stream"; }
mkdir -p "$HOME/.config/streamdeck/wake.d"

# 2. Pairing. `moonlight list` prints the host's apps once paired, and fails otherwise.
list_err="$(mktemp)"; trap 'rm -f "$list_err"' EXIT
if ! apps="$(moonlight list "$host" 2> "$list_err")"; then
    grep -q "has not been paired" "$list_err" \
        || die "Moonlight cannot reach $host: $(cat "$list_err"). Is the host awake, and is $host its address?"
    pin="$(printf '%04d' $((RANDOM % 10000)))"
    log "pairing with $host: open Sunshine's web UI at https://$host:47990/pin and enter PIN $pin (5 minutes)"
    timeout 300 moonlight pair "$host" --pin "$pin" || die "pairing with $host did not complete"
    apps="$(moonlight list "$host" 2> "$list_err")" || die "still cannot list $host's apps: $(cat "$list_err")"
fi
uuid="$("$bin/streamdeck-stream" --host-uuid "$host")"
log "paired with $host (host $uuid)"

# 3. Steam shortcuts, made through the running Steam client so Steam saves them itself.
mapfile -t offered <<< "$apps"
if [ $# -gt 0 ]; then
    wanted=("$@")
    for app in "${wanted[@]}"; do
        printf '%s\n' "${offered[@]}" | grep -qxF "$app" || die "$host offers no app named '$app' (it offers: ${offered[*]})"
    done
else
    wanted=()
    for app in "${offered[@]}"; do
        printf '%s\n' "${builtin_apps[@]}" | grep -qxF "$app" || wanted+=("$app")
    done
fi
[ ${#wanted[@]} -gt 0 ] || die "$host offers no apps to add (it offers: ${offered[*]})"

# Steam opens its CEF debug port (127.0.0.1:8080) only when this file exists as it starts.
cef_flag="$HOME/.steam/steam/.cef-enable-remote-debugging"
[ -f "$cef_flag" ] || { touch "$cef_flag"; log "created $cef_flag"; }
"$here/bin/steam-cef-eval" 'typeof SteamClient' > /dev/null 2>&1 \
    || die "Steam's debug port is closed: restart Steam (or the Deck) so it reads $cef_flag, then run this again"

js_string() { python3 -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }
exe="$(js_string "\"$bin/streamdeck-stream\"")" dir="$(js_string "\"$bin\"")"
for app in "${wanted[@]}"; do
    name="$(js_string "$app")" opts="$(js_string "$uuid \"$app\"")"
    appid="$("$here/bin/steam-cef-eval" "(async () => {
        const existing = appStore.allApps.find(a => a.app_type == 1073741824 && a.display_name == $name);
        const appid = existing ? existing.appid : await SteamClient.Apps.AddShortcut($name, $exe, $dir, $opts);
        SteamClient.Apps.SetShortcutName(appid, $name);
        SteamClient.Apps.SetShortcutExe(appid, $exe);
        SteamClient.Apps.SetShortcutStartDir(appid, $dir);
        SteamClient.Apps.SetShortcutLaunchOptions(appid, $opts);
        return appid;
    })()")"
    log "shortcut '$app' ($appid) -> streamdeck-stream"
done

# MoonDeck (browse the host's Steam library from the Deck) is a Decky plugin: Decky's store installs it.
if [ ! -d "$HOME/homebrew/plugins" ]; then
    log "optional: for MoonDeck, install Decky Loader (https://decky.xyz), then MoonDeck from Decky's store"
elif ! grep -qs '"MoonDeck"' "$HOME"/homebrew/plugins/*/plugin.json; then
    log "optional: install MoonDeck from Decky's store to browse the host's Steam library"
fi
log "done: the shortcuts are in your Steam library under Non-Steam"
