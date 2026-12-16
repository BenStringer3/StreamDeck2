#!/bin/bash
# Remove what install.sh put on the system, from its manifest (/etc/streamdeck/manifest; format in
# scripts/lib.sh): the streamdeck units, udev and polkit rules, sudoers rules, the vkms module load,
# the /usr/local/bin wrappers, the MoonDeck Buddy AppImage fallback, the PipeWire and Buddy
# drop-ins in BUDDY_USER's home, and install.sh's changes to Buddy's settings.
#
# Kept: STREAM_USER and its home (Sunshine's pairing with your Moonlight clients, so a reinstall
# needs no re-pairing), /var/log/sunshine, installed packages, and MoonDeck Buddy's own autostart
# (MoonDeckBuddy --disable-autostart turns it off).
#
#   sudo ./uninstall.sh            remove
#   sudo ./uninstall.sh --dry-run  print what would be done
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/scripts/lib.sh"

DRY_RUN=0
case "${1:-}" in
    "") ;;
    --dry-run) DRY_RUN=1 ;;
    *) echo "usage: sudo $0 [--dry-run]" >&2; exit 2 ;;
esac
[[ $DRY_RUN -eq 1 ]] || assert_root
[[ -r "$MANIFEST" ]] || log_fatal "No install manifest at $MANIFEST: nothing recorded to remove (run install.sh once to write it)"
# shellcheck source=/dev/null
[[ -r "$STREAMDECK_STATE_DIR/install.conf" ]] && source "$STREAMDECK_STATE_DIR/install.conf"

run() {
    if [[ $DRY_RUN -eq 1 ]]; then
        echo "would run: $*"
    else
        "$@"
    fi
}

entries() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' "$MANIFEST"; }

# install.sh writes only under these; a manifest line naming anything else is refused.
BUDDY_HOME=""
[[ -n "${BUDDY_USER:-}" ]] && BUDDY_HOME="$(getent passwd "$BUDDY_USER" | cut -d: -f6)"
owned_path() {
    case "$1" in
        /etc/streamdeck/* | /etc/systemd/system/streamdeck-*.service | /etc/udev/rules.d/*streamdeck* \
        | /etc/polkit-1/rules.d/50-streamdeck-* | /etc/sudoers.d/streamdeck-* \
        | /etc/modules-load.d/streamdeck-* | /usr/local/bin/streamdeck-* | /usr/local/bin/steam-headless \
        | /usr/local/bin/MoonDeckStream | /usr/local/bin/MoonDeckBuddy | /opt/moondeckbuddy | /opt/moondeckbuddy/*)
            return 0 ;;
    esac
    [[ -n "$BUDDY_HOME" ]] && case "$1" in
        "$BUDDY_HOME"/.config/pipewire/pipewire-pulse.conf.d/10-tcp-localhost.conf \
        | "$BUDDY_HOME"/.config/systemd/user/moondeckbuddy.service.d/override.conf)
            return 0 ;;
    esac
    return 1
}
while IFS=$'\t' read -r kind value; do
    case "$kind" in
        file | dir) owned_path "$value" || log_fatal "Manifest names $value, outside what install.sh writes; not touching anything" ;;
        unit) [[ "$value" == streamdeck-*.service ]] || log_fatal "Manifest names unit $value, not a streamdeck unit" ;;
        reenable | linger | buddy-settings) ;;
        *) log_fatal "Unknown manifest entry: $kind $value" ;;
    esac
done < "$MANIFEST"

log_info "Stopping and disabling streamdeck units..."
for unit in $(entries unit); do
    run systemctl disable --now "$unit"
done

# The stream sway's logind sessions on seat-stream outlive the unit while their scope has processes.
for session in $(loginctl list-sessions --no-legend | awk '$4 == "seat-stream" { print $1 }'); do
    if systemctl is-active --quiet "session-$session.scope"; then
        run systemctl stop "session-$session.scope"
    fi
done

if [[ -n "$(entries buddy-settings)" ]]; then
    BUDDY_ORIG="$STREAMDECK_STATE_DIR/buddy-settings.orig.json"
    for settings in $(entries buddy-settings); do
        [[ -f "$settings" ]] || continue
        if [[ -f "$BUDDY_ORIG" ]]; then
            # Restore both values; a key that was absent is removed again.
            filter='. as $s | $orig[0] | to_entries | reduce .[] as $e ($s; if $e.value == null then del(.[$e.key]) else .[$e.key] = $e.value end)'
            log_info "Restoring steam_exec_override and env_capture_regex in $settings"
        else
            # Installed before install.sh saved the originals: undo only the wrapper this removes.
            filter='if .steam_exec_override == "/usr/local/bin/steam-headless" then .steam_exec_override = "" else . end'
            log_info "Clearing steam_exec_override in $settings (no saved original; env_capture_regex left as is)"
        fi
        jq_restore=(jq "$filter")
        [[ -f "$BUDDY_ORIG" ]] && jq_restore=(jq --slurpfile orig "$BUDDY_ORIG" "$filter")
        if [[ $DRY_RUN -eq 1 ]]; then
            echo "would rewrite $settings to:"
            "${jq_restore[@]}" "$settings"
        else
            "${jq_restore[@]}" "$settings" > "$settings.new"
            chown --reference="$settings" "$settings.new"
            mv "$settings.new" "$settings"
        fi
    done
fi

log_info "Removing installed files..."
for path in $(entries file); do
    # A dry run without root cannot see into /etc/sudoers.d or /etc/polkit-1/rules.d: list them all.
    if [[ $DRY_RUN -eq 1 || -e "$path" || -L "$path" ]]; then
        run rm -f "$path"
    fi
done
for dir in $(entries dir); do
    if [[ -d "$dir" ]]; then
        run rmdir --ignore-fail-on-non-empty "$dir"
    fi
done

log_info "Reloading systemd, udev and the vkms module..."
run systemctl daemon-reload
run udevadm control --reload-rules
run udevadm trigger --subsystem-match=input --subsystem-match=drm
if [[ -d /sys/module/vkms ]]; then
    run modprobe -r vkms || log_warn "vkms is still in use; it unloads at the next reboot"
fi

for unit in $(entries reenable); do
    log_info "Re-enabling $unit, which install.sh disabled"
    run systemctl enable "$unit"
done
for user in $(entries linger); do
    run loginctl disable-linger "$user"
done

# BUDDY_USER's services read the removed drop-ins only when restarted.
if [[ -n "${BUDDY_USER:-}" ]] && id "$BUDDY_USER" &>/dev/null; then
    buddy_env=(sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")")
    run "${buddy_env[@]}" systemctl --user daemon-reload
    run "${buddy_env[@]}" systemctl --user try-restart moondeckbuddy.service pipewire-pulse.service
fi

run rm -rf "$STREAMDECK_STATE_DIR"

log_info "StreamDeck uninstalled. Kept: user ${STREAM_USER:-streamdeck} and its home (Sunshine pairing), /var/log/sunshine, packages, MoonDeck Buddy's autostart."
