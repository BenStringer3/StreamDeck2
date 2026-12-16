#!/usr/bin/env bash
# Input-pipeline healthcheck: strict PASS/FAIL invariants, no guesswork.
# Usage: check-input-pipeline.sh [LOG_DIR]
#   LOG_DIR optional. If absent: write to /tmp/streamdeck-input-$TIMESTAMP.
#   If present: write input-pipeline-summary.txt and input-pipeline-detail.txt into LOG_DIR.
# Exit: 0 if all strict invariants PASS; non-zero if any FAIL.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$REPO_ROOT/scripts/lib.sh"
# shellcheck source=scripts/load-install-config.sh
source "$REPO_ROOT/scripts/load-install-config.sh"

LOG_DIR="${1:-}"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
if [[ -n "$LOG_DIR" ]]; then
    OUT_DIR="$LOG_DIR"
    mkdir -p "$OUT_DIR"
else
    OUT_DIR="/tmp/streamdeck-input-$TIMESTAMP"
    mkdir -p "$OUT_DIR"
fi

DETAIL="$OUT_DIR/input-pipeline-detail.txt"
SUMMARY="$OUT_DIR/input-pipeline-summary.txt"

# Accumulate summary lines and exit code
SUMMARY_LINES=()
EXIT_CODE=0

section() { echo ""; echo "=== $* ==="; }
append_detail() { echo "$*" >> "$DETAIL"; }
append_summary() { SUMMARY_LINES+=("$1"); }
fail() { append_summary "❌ FAIL: $*"; EXIT_CODE=1; }
pass() { append_summary "✅ PASS: $*"; }
skip() { append_summary "⏭️ SKIP: $*"; }

# Clear detail file and start
: > "$DETAIL"

# Ensure summary is written and printed on exit (including from set -e)
finish() {
    local code=${1:-$EXIT_CODE}
    section "SUMMARY" >> "$DETAIL"
    for line in "${SUMMARY_LINES[@]}"; do
        echo "$line" >> "$DETAIL"
        echo "$line" >> "$SUMMARY"
    done
    cat "$SUMMARY" 2>/dev/null || true
    exit "$code"
}
trap 'finish ${EXIT_CODE:-1}' EXIT

# --- ENV ---
section "ENV" >> "$DETAIL"
{
    echo "OUT_DIR=$OUT_DIR"
    echo "LOG_DIR=${LOG_DIR:-（none）}"
    env | sort
    echo "---"
    whoami
    id
    echo "DISPLAY=${DISPLAY:-（unset）}"
} >> "$DETAIL"

# --- SUNSHINE APP CONFIG DISCOVERY ---
section "SUNSHINE APP CONFIG DISCOVERY" >> "$DETAIL"
APPS_JSON=""
# 1) From systemd unit (SUNSHINE_CONFIG_DIR or --config in ExecStart)
SUNSHINE_UNIT="streamdeck-sunshine.service"
if systemctl cat "$SUNSHINE_UNIT" &>/dev/null; then
    CONFIG_DIR=""
    while IFS= read -r line; do
        if [[ "$line" =~ SUNSHINE_CONFIG_DIR=(.+) ]]; then
            CONFIG_DIR="${BASH_REMATCH[1]}"
            CONFIG_DIR="${CONFIG_DIR%\"}"
            CONFIG_DIR="${CONFIG_DIR#\"}"
            break
        fi
        if [[ "$line" =~ --config[=[:space:]]*([^[:space:]]+) ]]; then
            CONFIG_DIR="${BASH_REMATCH[1]}"
            break
        fi
    done < <(systemctl cat "$SUNSHINE_UNIT" 2>/dev/null)
    if [[ -n "$CONFIG_DIR" ]] && [[ -f "$CONFIG_DIR/apps.json" ]]; then
        APPS_JSON="$CONFIG_DIR/apps.json"
    fi
fi
echo "Checked systemd $SUNSHINE_UNIT for SUNSHINE_CONFIG_DIR/--config" >> "$DETAIL"
# 2) Known paths (stream user and buddy user from install config)
KNOWN_APPS=(
    "/home/$STREAM_USER/.config/sunshine/apps.json"
    "/etc/sunshine/apps.json"
    "/var/lib/sunshine/apps.json"
    "/home/$BUDDY_USER/.config/sunshine/apps.json"
)
for p in "${KNOWN_APPS[@]}"; do
    echo "Checked: $p" >> "$DETAIL"
    if [[ -z "$APPS_JSON" ]] && [[ -f "$p" ]]; then
        APPS_JSON="$p"
    fi
done
if [[ -z "$APPS_JSON" ]]; then
    echo "No apps.json found. Paths checked: systemd unit, ${KNOWN_APPS[*]}" >> "$DETAIL"
    fail "Sunshine apps.json not found"
    exit 1
fi
echo "Using: $APPS_JSON" >> "$DETAIL"
pass "Sunshine apps.json found: $APPS_JSON"

# Read apps.json (may need sudo for stream user's file)
APPS_CONTENT=""
if [[ -r "$APPS_JSON" ]]; then
    APPS_CONTENT="$(cat "$APPS_JSON")"
else
    APPS_CONTENT="$(sudo cat "$APPS_JSON")"
fi
echo "apps.json (first 2k):" >> "$DETAIL"
echo "$APPS_CONTENT" | head -c 2048 >> "$DETAIL"
echo "" >> "$DETAIL"

# --- DEVICE DISCOVERY (Sunshine virtual gamepad) ---
section "DEVICE DISCOVERY" >> "$DETAIL"
SUNSHINE_DEV=""
SUNSHINE_EVENT=""
for dev in /sys/class/input/event*; do
    [[ -d "$dev" ]] || continue
    name=""
    [[ -f "$dev/device/name" ]] && name="$(cat "$dev/device/name")"
    echo "  $(basename "$dev"): $name" >> "$DETAIL"
    if is_sunshine_pad "$name"; then
        SUNSHINE_DEV="$dev"
        SUNSHINE_EVENT="/dev/input/$(basename "$dev")"
        break
    fi
    if [[ -z "$SUNSHINE_DEV" ]] && echo "$name" | grep -qiE 'sunshine.*(x-?box|virtual|controller)|(x-?box|virtual|controller).*sunshine'; then
        SUNSHINE_DEV="$dev"
        SUNSHINE_EVENT="/dev/input/$(basename "$dev")"
    fi
done
if [[ -z "$SUNSHINE_EVENT" ]]; then
    echo "FAIL: Sunshine virtual gamepad not present; run while Moonlight is connected so Sunshine creates the device" >> "$DETAIL"
    fail "Sunshine virtual gamepad not present; run while Moonlight is connected"
    # Continue to collect xinput, rungameid, steam evidence
else
    echo "Found: $SUNSHINE_EVENT" >> "$DETAIL"
    pass "Sunshine virtual gamepad present: $SUNSHINE_EVENT"
fi

# --- UDEV (gamepad) ---
# The gamepad stays on seat0, where logind's uaccess ACL lets the game (BUDDY_USER) open it, and
# carries LIBINPUT_IGNORE_DEVICE=1 so the desktop compositor's libinput leaves it alone.
section "UDEV (gamepad)" >> "$DETAIL"
if [[ -n "$SUNSHINE_EVENT" ]]; then
    ls -l "$SUNSHINE_EVENT" >> "$DETAIL"
    getfacl -p "$SUNSHINE_EVENT" >> "$DETAIL" 2>&1 || true
    PAD_PROPS="$(udevadm info -q property -n "$SUNSHINE_EVENT" 2>/dev/null)"
    echo "$PAD_PROPS" >> "$DETAIL"
    if grep -qx 'LIBINPUT_IGNORE_DEVICE=1' <<< "$PAD_PROPS"; then
        pass "gamepad LIBINPUT_IGNORE_DEVICE=1"
    else
        fail "gamepad lacks LIBINPUT_IGNORE_DEVICE=1 (85-streamdeck-sunshine-input-isolation.rules)"
    fi
    PAD_SEAT="$(sed -n 's/^ID_SEAT=//p' <<< "$PAD_PROPS")"
    if [[ -z "$PAD_SEAT" || "$PAD_SEAT" == seat0 ]]; then
        pass "gamepad on seat0"
    else
        fail "gamepad on $PAD_SEAT, not seat0: the game cannot open it"
    fi
else
    echo "No Sunshine gamepad; skipping udev checks" >> "$DETAIL"
    skip "udev (no Sunshine gamepad)"
fi

# --- OPEN HANDLES (all Sunshine devices: keyboard, mice, gamepad) ---
# The stream sway (its main PID) must hold the keyboard and mice; no desktop compositor may hold any
# Sunshine device (that is what moves the PC cursor). Games hold the gamepad, as BUDDY_USER.
section "OPEN HANDLES (all Sunshine devices)" >> "$DETAIL"
SWAY_PID="$(systemctl show -p MainPID --value streamdeck-sway.service 2>/dev/null || echo 0)"
COMPOSITORS='^(Hyprland|sway|kwin_wayland|gnome-shell|mutter|Xorg|Xwayland|weston|labwc|niri|river|wayfire|cosmic-comp)$'
DESKTOP_HAS_SUNSHINE=0
SWAY_HAS_KEYBOARD=0
FOUND_SUNSHINE_DEVICE=0
if ! command -v lsof &>/dev/null; then
    fail "lsof missing; cannot check open handles"
else
    while IFS=$'\t' read -r event name; do
        [[ -n "$event" ]] || continue
        FOUND_SUNSHINE_DEVICE=1
        ev="/dev/input/$event"
        echo "--- $ev ($name) ---" >> "$DETAIL"
        LSOF_ALL="$(sudo lsof "$ev" 2>&1)" || true
        echo "$LSOF_ALL" >> "$DETAIL"
        while IFS= read -r line; do
            [[ "$line" =~ ^(COMMAND|[[:space:]]*$) ]] && continue
            pid="$(awk '{print $2}' <<< "$line")"
            [[ "$pid" =~ ^[0-9]+$ ]] || continue
            comm="$(ps -o comm= -p "$pid" 2>/dev/null || echo "?")"
            user="$(ps -o user= -p "$pid" 2>/dev/null || echo "?")"
            if [[ "$pid" == "$SWAY_PID" ]]; then
                echo "  -> PID $pid ($comm) user=$user [stream sway]" >> "$DETAIL"
                [[ "$name" == "libvirtualhid Keyboard" ]] && SWAY_HAS_KEYBOARD=1
            else
                echo "  -> PID $pid ($comm) user=$user" >> "$DETAIL"
                [[ "$comm" =~ $COMPOSITORS ]] && DESKTOP_HAS_SUNSHINE=1
            fi
        done <<< "$LSOF_ALL"
    done <<< "$(sunshine_input_events)"
    if [[ $DESKTOP_HAS_SUNSHINE -ne 0 ]]; then
        fail "Desktop compositor has Sunshine input devices open (trackpad moves PC cursor)"
    elif [[ $FOUND_SUNSHINE_DEVICE -ne 0 ]]; then
        pass "Desktop does not have Sunshine input devices open"
    fi
    if [[ $SWAY_HAS_KEYBOARD -eq 1 ]]; then
        pass "Stream sway has Sunshine's keyboard open"
    elif [[ $FOUND_SUNSHINE_DEVICE -ne 0 ]]; then
        fail "Stream sway does not have Sunshine's keyboard open (loginctl seat-status seat-stream)"
    fi
fi

# --- STEAM LAUNCH EVIDENCE (LOG_DIR) ---
section "STEAM LAUNCH EVIDENCE (LOG_DIR)" >> "$DETAIL"
if [[ -z "$LOG_DIR" ]]; then
    echo "LOG_DIR not provided" >> "$DETAIL"
    skip "LOG_DIR not provided; no Steam logs to read"
else
    STEAM_LOGS_DIR="$LOG_DIR/steam-logs"
    if [[ ! -d "$STEAM_LOGS_DIR" ]]; then
        echo "ERROR: Steam logs not found in LOG_DIR; collect-logs.sh did not capture them" >> "$DETAIL"
        echo "ERROR: Steam logs not found in LOG_DIR; collect-logs.sh did not capture them" >&2
        fail "Steam logs not in LOG_DIR"
        exit 1
    fi
    STEAM_EVIDENCE=""
    for f in "$STEAM_LOGS_DIR"/*.txt "$STEAM_LOGS_DIR"/*.log; do
        [[ -f "$f" ]] || continue
        STEAM_EVIDENCE="${STEAM_EVIDENCE}$(grep -iE 'rungameid|GameAction|Running AppID|Launching' "$f" 2>/dev/null || true)"
    done
    echo "Steam log files: $(ls "$STEAM_LOGS_DIR" 2>/dev/null)" >> "$DETAIL"
    echo "Evidence (grep rungameid|GameAction|Running AppID|Launching):" >> "$DETAIL"
    echo "$STEAM_EVIDENCE" >> "$DETAIL"
    if [[ -z "$STEAM_EVIDENCE" ]]; then
        fail "No Steam launch evidence in LOG_DIR steam-logs"
    else
        pass "Steam launch evidence found in LOG_DIR"
    fi
fi

# --- EVTEST (optional) ---
section "EVTEST (optional)" >> "$DETAIL"
if ! command -v evtest &>/dev/null; then
    echo "evtest not installed" >> "$DETAIL"
    skip "evtest not installed"
else
    if [[ -n "$SUNSHINE_EVENT" ]]; then
        echo "Press A now (2 seconds)..." >> "$DETAIL"
        echo "Press A now (2 seconds)..." >&2
        timeout 2 sudo evtest "$SUNSHINE_EVENT" 2>> "$DETAIL" >> "$DETAIL" || true
        pass "evtest 2s sample captured"
    else
        skip "evtest (no Sunshine device)"
    fi
fi

# Normal exit: trap will write SUMMARY and exit with EXIT_CODE
exit $EXIT_CODE
