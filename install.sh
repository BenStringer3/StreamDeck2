#!/bin/bash
# Idempotent installation script for Stream Deck → Moonlight → Sunshine setup

set -euo pipefail

# Source shared library
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$SCRIPT_DIR"
source "$REPO_ROOT/scripts/lib.sh"

# Configuration (BUDDY_USER defaults to user who ran sudo; see docs/installing.md)
STREAM_USER="${STREAM_USER:-streamdeck}"
STREAM_DISPLAY="${STREAM_DISPLAY:-:99}"
# Display server Sunshine captures (see docs/architecture.md): sway (headless sway + Xwayland on a
# logind seat of its own; game frames stay on the GPU) or xorg (dummy-driver Xorg on
# STREAM_DISPLAY; Wine/Proton copies every frame through the CPU).
STREAM_BACKEND="${STREAM_BACKEND:-sway}"
[[ "$STREAM_BACKEND" == sway || "$STREAM_BACKEND" == xorg ]] || log_fatal "STREAM_BACKEND must be sway or xorg (got: $STREAM_BACKEND)"
# BUDDY_USER: env (or prior export), else SUDO_USER from sudo(8). If BUDDY_USER is root but sudo was used, prefer SUDO_USER.
if [[ "${BUDDY_USER:-}" == "root" ]] && [[ -n "${SUDO_USER:-}" ]]; then
    BUDDY_USER="$SUDO_USER"
fi
BUDDY_USER="${BUDDY_USER:-${SUDO_USER:-}}"
# Require BUDDY_USER (root sessions without sudo: set BUDDY_USER explicitly — no logname guessing)
[[ -n "$BUDDY_USER" ]] || log_fatal "BUDDY_USER not set and could not be determined (set BUDDY_USER or run install via sudo)"
STREAM_GROUP="${STREAM_GROUP:-$STREAM_USER}"
STREAM_HOME="/home/$STREAM_USER"

# Install MoonDeckStream wrapper from scripts/moondeckstream-wrapper.sh (substitutes __REAL_BIN__ and __PRE_ARGS__)
install_moondeckstream_wrapper() {
    local real_bin="$1"
    local pre_args="$2"
    local wrapper_src="$REPO_ROOT/scripts/moondeckstream-wrapper.sh"
    local wrapper_dest="/usr/local/bin/MoonDeckStream"
    [[ -f "$wrapper_src" ]] || log_fatal "Wrapper script not found: $wrapper_src"
    local tmp="${wrapper_dest}.new.$$"
    sed -e "s|__REAL_BIN__|$real_bin|g" -e "s|__PRE_ARGS__|$pre_args|g" "$wrapper_src" > "$tmp"
    chmod +x "$tmp"
    mv "$tmp" "$wrapper_dest"
    log_info "Installed MoonDeckStream wrapper (real_bin=$real_bin)"
}

log_info "Starting Stream Deck setup (separate Xorg session)"

# Check if running as root
assert_root

# Write install config so other scripts (collect-logs, check-input-pipeline, etc.) can read it
mkdir -p /etc/streamdeck
cat > /etc/streamdeck/install.conf << CONFIG
STREAM_USER=$STREAM_USER
BUDDY_USER=$BUDDY_USER
STREAM_DISPLAY=$STREAM_DISPLAY
STREAM_BACKEND=$STREAM_BACKEND
STREAM_GROUP=$STREAM_GROUP
CONFIG
chmod 644 /etc/streamdeck/install.conf
log_info "Wrote /etc/streamdeck/install.conf (STREAM_USER=$STREAM_USER BUDDY_USER=$BUDDY_USER)"

# Detect system state
log_info "Probing system state..."

# Disable system sunshine.service so streamdeck-sunshine is the only instance (avoids port/binding conflicts)
if systemctl list-unit-files --type=service 2>/dev/null | grep -q '^sunshine.service'; then
    log_info "Disabling and stopping system sunshine.service (we use streamdeck-sunshine only)"
    systemctl disable sunshine.service 2>/dev/null || true
    systemctl stop sunshine.service 2>/dev/null || true
fi

# Detect NVIDIA driver
log_info "Detecting NVIDIA driver..."
INSTALLED_NVIDIA_DRIVER=""
if INSTALLED_NVIDIA_DRIVER=$(detect_nvidia_driver); then
    log_info "Found installed NVIDIA driver: $INSTALLED_NVIDIA_DRIVER"
else
    log_fatal "No NVIDIA driver detected. Install an NVIDIA driver for your distro (see docs/installing.md)."
fi

# Package and Sunshine/Buddy install (skip when SKIP_DEPS=1; see docs/installing.md)
MOONDECK_APPIMAGE="/opt/moondeckbuddy/MoonDeckBuddy.AppImage"
MOONDECK_OPT_DIR="/opt/moondeckbuddy"
BUDDY_INSTALLED=0

if [[ "${SKIP_DEPS:-0}" == "1" ]]; then
    log_info "SKIP_DEPS=1: skipping package and AUR installation"
    command -v sunshine &>/dev/null || log_warn "sunshine not in PATH; ensure Sunshine is installed"
else
    # Detect distro from /etc/os-release
    OS_ID=""
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        # Derivatives (e.g. Omarchy: ID=omarchy, ID_LIKE=arch) match through ID_LIKE.
        for candidate in ${ID:-} ${ID_LIKE:-}; do
            case "$candidate" in
                arch|debian|ubuntu|fedora) OS_ID="$candidate"; break ;;
            esac
        done
    fi

    case "${OS_ID:-}" in
        arch)
            log_info "Installing dependencies (Arch)..."
            pacman -Sy --noconfirm --needed \
                xorg-server xorg-xrandr xf86-video-dummy xf86-input-evdev openbox xterm nvidia-utils wl-clipboard jq \
                sway xorg-xwayland xorg-xhost \
                || log_fatal "Failed to install dependencies"
            log_info "Installing sunshine from AUR..."
            if ! pacman -Q sunshine &>/dev/null; then
                command -v yay &>/dev/null || log_fatal "yay not found. Install yay or set SKIP_DEPS=1 and install Sunshine manually (see docs/installing.md)"
                yay -S --needed --noconfirm sunshine || log_fatal "Failed to install sunshine from AUR"
            else
                log_info "sunshine is already installed"
            fi
            if pacman -Q moondeckbuddy-appimage &>/dev/null; then
                BUDDY_INSTALLED=1
            elif command -v yay &>/dev/null && yay -S --needed --noconfirm moondeckbuddy-appimage; then
                BUDDY_INSTALLED=1
            else
                log_warn "AUR moondeckbuddy-appimage failed or unavailable, will try AppImage fallback"
            fi
            ;;
        debian|ubuntu)
            log_info "Installing dependencies (Debian/Ubuntu)..."
            apt-get update -qq && apt-get install -y -qq \
                xserver-xorg xserver-xorg-video-dummy openbox xterm nvidia-utils wl-clipboard jq \
                sway xwayland x11-xserver-utils \
                || log_fatal "Failed to install dependencies"
            command -v sunshine &>/dev/null || log_warn "Sunshine not in PATH. Install from PPA or AppImage (see docs/installing.md)"
            ;;
        fedora)
            log_info "Installing dependencies (Fedora)..."
            dnf install -y xorg-x11-server-Xorg xorg-x11-server-Xorg-xorg-dummy openbox xterm nvidia-utils wl-clipboard jq \
                sway xorg-x11-server-Xwayland xhost \
                || log_fatal "Failed to install dependencies"
            command -v sunshine &>/dev/null || log_warn "Sunshine not in PATH. Install manually (see docs/installing.md)"
            ;;
        *)
            log_fatal "Unsupported distro (ID=${ID:-}, ID_LIKE=${ID_LIKE:-}). Install dependencies manually (see docs/installing.md) and set SKIP_DEPS=1 to run the rest of install."
            ;;
    esac
fi

# Install MoonDeck Buddy if not already installed (AppImage fallback on any distro)
log_info "Installing MoonDeck Buddy..."
# Fallback: install AppImage to stable path and create wrappers
if [[ $BUDDY_INSTALLED -eq 0 ]] || ! command -v MoonDeckStream &>/dev/null; then
    mkdir -p "$MOONDECK_OPT_DIR"
    # Resolve latest AppImage URL from GitHub releases (requires curl)
    MOONDECK_URL=""
    if command -v curl &>/dev/null; then
        MOONDECK_URL=$(curl -sL "https://api.github.com/repos/FrogTheFrog/moondeck-buddy/releases/latest" | grep -oE 'https://[^"]+MoonDeckBuddy[^"]*\.AppImage' | head -1)
    fi
    if [[ -z "$MOONDECK_URL" ]]; then
        if [[ ! -x "$MOONDECK_APPIMAGE" ]]; then
            log_fatal "MoonDeck Buddy not installed (AUR failed and could not resolve AppImage URL). Install moondeckbuddy-appimage manually or place MoonDeckBuddy.AppImage in $MOONDECK_OPT_DIR"
        fi
        log_info "Using existing $MOONDECK_APPIMAGE"
    else
        log_info "Downloading MoonDeck Buddy AppImage to $MOONDECK_APPIMAGE"
        curl -sL -o "$MOONDECK_APPIMAGE" "$MOONDECK_URL" || log_fatal "Failed to download MoonDeck Buddy AppImage"
        chmod +x "$MOONDECK_APPIMAGE"
    fi
    for bin in MoonDeckBuddy MoonDeckStream; do
        WRAPPER="/usr/local/bin/$bin"
        if [[ ! -x "$WRAPPER" ]] || ! grep -q "MoonDeckBuddy.AppImage" "$WRAPPER" 2>/dev/null; then
            if [[ "$bin" == "MoonDeckStream" ]]; then
                install_moondeckstream_wrapper "$MOONDECK_APPIMAGE" "--exec MoonDeckStream"
            else
                cat > "$WRAPPER" << EOF
#!/bin/bash
exec "$MOONDECK_APPIMAGE" --exec $bin "\$@"
EOF
                chmod +x "$WRAPPER"
                log_info "Created $WRAPPER"
            fi
        fi
    done
fi
# Ensure /usr/local/bin wrappers exist when AUR installed (so apps.json and systemd use stable path)
# MoonDeckStream: wrapper from scripts/moondeckstream-wrapper.sh; MoonDeckBuddy: symlink to AUR binary
for bin in MoonDeckBuddy MoonDeckStream; do
    WRAPPER="/usr/local/bin/$bin"
    if [[ "$bin" == "MoonDeckStream" ]]; then
        AUR_BIN=$(PATH=/usr/bin:/bin command -v MoonDeckStream 2>/dev/null || true)
        if [[ -n "$AUR_BIN" ]]; then
            install_moondeckstream_wrapper "$AUR_BIN" ""
        fi
    else
        if [[ ! -x "$WRAPPER" ]]; then
            AUR_BIN=$(PATH=/usr/bin:/bin command -v "$bin" 2>/dev/null || true)
            if [[ -n "$AUR_BIN" ]]; then
                ln -sf "$AUR_BIN" "$WRAPPER"
                log_info "Linked $WRAPPER -> $AUR_BIN"
            fi
        fi
    fi
done
if ! command -v MoonDeckBuddy &>/dev/null || ! command -v MoonDeckStream &>/dev/null; then
    log_fatal "MoonDeck Buddy binaries not found. Ensure /usr/local/bin is on PATH and MoonDeckBuddy/MoonDeckStream are present."
fi
log_info "MoonDeck Buddy install OK"

# Configure MoonDeck Buddy autostart (systemd user services). Headless mode for reliability.
if id "$BUDDY_USER" &>/dev/null; then
    log_info "Configuring MoonDeck Buddy autostart for user $BUDDY_USER..."
    # Enable autostart via CLI if supported (creates systemd user services)
    if sudo -u "$BUDDY_USER" MoonDeckBuddy --enable-autostart 2>/dev/null; then
        log_info "MoonDeck Buddy --enable-autostart succeeded"
    fi
    # Ensure headless unit runs with NO_GUI=1 so Buddy does not depend on compositor/display
    BUDDY_USER_UNIT_DIR="/home/$BUDDY_USER/.config/systemd/user"
    OVERRIDE_DIR="$BUDDY_USER_UNIT_DIR/moondeckbuddy.service.d"
    mkdir -p "$OVERRIDE_DIR"
    chown -R "$BUDDY_USER:$BUDDY_USER" "$BUDDY_USER_UNIT_DIR"
    if [[ ! -f "$OVERRIDE_DIR/override.conf" ]]; then
        cat > "$OVERRIDE_DIR/override.conf" << 'OVEREOF'
# Force headless mode so Buddy does not crash when display/compositor is unavailable
# TMPDIR=/tmp so Qt shared-memory key path matches MoonDeckStream (Buddy ENV-regex IPC); see docs/troubleshooting.md
[Service]
Environment=NO_GUI=1
Environment=TMPDIR=/tmp
OVEREOF
        chown "$BUDDY_USER:$BUDDY_USER" "$OVERRIDE_DIR/override.conf"
        log_info "Created moondeckbuddy.service override (NO_GUI=1, TMPDIR=/tmp)"
    else
        # Existing override: ensure TMPDIR=/tmp for ENV regex IPC (Buddy↔MoonDeckStream same key path)
        if ! grep -q 'TMPDIR=' "$OVERRIDE_DIR/override.conf" 2>/dev/null; then
            echo "Environment=TMPDIR=/tmp" >> "$OVERRIDE_DIR/override.conf"
            chown "$BUDDY_USER:$BUDDY_USER" "$OVERRIDE_DIR/override.conf"
            log_info "Added TMPDIR=/tmp to moondeckbuddy.service override"
        fi
    fi
    # PipeWire-Pulse TCP: enable localhost listener so Sunshine (STREAM_USER) can capture audio.
    # Sunshine's unit sets PULSE_SERVER=tcp:127.0.0.1:4713; this drop-in makes pipewire-pulse listen there.
    # See docs/audio-pipeline.md.
    PIPEWIRE_PULSE_DROPIN="/home/$BUDDY_USER/.config/pipewire/pipewire-pulse.conf.d"
    mkdir -p "$PIPEWIRE_PULSE_DROPIN"
    cp "$REPO_ROOT/pipewire/10-tcp-localhost.conf" "$PIPEWIRE_PULSE_DROPIN/10-tcp-localhost.conf"
    chown -R "$BUDDY_USER:$BUDDY_USER" "/home/$BUDDY_USER/.config/pipewire"
    log_info "Installed PipeWire-Pulse TCP drop-in for $BUDDY_USER (tcp:127.0.0.1:4713)"
    # Restart pipewire-pulse so the TCP listener takes effect immediately
    sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")" systemctl --user restart pipewire-pulse.service 2>/dev/null \
        && log_info "Restarted pipewire-pulse.service for $BUDDY_USER" \
        || log_warn "Could not restart pipewire-pulse.service (user may need to log out/in)"

    # Install steam-headless wrapper: fixes three headless-display issues that block game launches:
    # (1) GLX vendor mismatch, (2) launch-options dialog, (3) shader cache dialog.
    STEAM_HEADLESS_SRC="$REPO_ROOT/scripts/steam-headless-wrapper.sh"
    STEAM_HEADLESS_DEST="/usr/local/bin/steam-headless"
    if [[ -f "$STEAM_HEADLESS_SRC" ]]; then
        cp "$STEAM_HEADLESS_SRC" "$STEAM_HEADLESS_DEST"
        chmod +x "$STEAM_HEADLESS_DEST"
        log_info "Installed steam-headless wrapper: $STEAM_HEADLESS_DEST"
    fi

    # Configure Buddy settings: steam_exec_override and env_capture_regex
    BUDDY_SETTINGS="/home/$BUDDY_USER/.config/moondeckbuddy/settings.json"
    if [[ -f "$BUDDY_SETTINGS" ]]; then
        SETTINGS_CHANGED=0
        # Set steam_exec_override to our headless wrapper (skips dialog on :99)
        if ! grep -q '"steam_exec_override": "/usr/local/bin/steam-headless"' "$BUDDY_SETTINGS" 2>/dev/null; then
            TMPSET="${BUDDY_SETTINGS}.new.$$"
            python3 -c "
import json, sys
with open(sys.argv[1]) as f:
    s = json.load(f)
s['steam_exec_override'] = '/usr/local/bin/steam-headless'
s['env_capture_regex'] = '^(?:SUNSHINE|APOLLO|DISPLAY|__NV_|__GLX_|__VK_).*'
with open(sys.argv[2], 'w') as f:
    json.dump(s, f, indent=4)
    f.write('\n')
" "$BUDDY_SETTINGS" "$TMPSET"
            mv "$TMPSET" "$BUDDY_SETTINGS"
            chown "$BUDDY_USER:$BUDDY_USER" "$BUDDY_SETTINGS"
            SETTINGS_CHANGED=1
            log_info "Configured Buddy: steam_exec_override=/usr/local/bin/steam-headless, expanded env_capture_regex"
        fi
    fi

    # Reload so override (e.g. TMPDIR=/tmp) is applied; restart so running Buddy picks up new env
    sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")" systemctl --user daemon-reload 2>/dev/null || true
    sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")" systemctl --user enable moondeckbuddy.service 2>/dev/null || log_warn "Could not enable moondeckbuddy.service"
    sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")" systemctl --user restart moondeckbuddy.service 2>/dev/null || log_warn "Could not restart moondeckbuddy.service (install Buddy and run --enable-autostart as $BUDDY_USER)"
    sudo -u "$BUDDY_USER" XDG_RUNTIME_DIR="/run/user/$(id -u "$BUDDY_USER")" systemctl --user enable --now moondeckbuddy-gui-session.service 2>/dev/null || true
else
    log_warn "User $BUDDY_USER not found; skip Buddy autostart. Create user and run: sudo -u $BUDDY_USER MoonDeckBuddy --enable-autostart && systemctl --user enable --now moondeckbuddy.service"
fi

# Create stream user if it doesn't exist
if ! id "$STREAM_USER" &>/dev/null; then
    log_info "Creating user: $STREAM_USER"
    useradd -r -m -s /bin/bash -G video,input,tty "$STREAM_USER" || log_fatal "Failed to create user"
else
    log_info "User $STREAM_USER already exists"
    # Ensure user is in required groups (including tty for VT access if needed)
    usermod -aG video,input,tty "$STREAM_USER" || true
fi
STREAM_UID="$(id -u "$STREAM_USER")"

# Create directories
log_info "Creating directories..."
mkdir -p /etc/X11/xorg.conf.d
mkdir -p "$STREAM_HOME/.config/sunshine"
mkdir -p /var/log/sunshine
mkdir -p "/var/log/$STREAM_USER"
chown -R "$STREAM_USER:$STREAM_USER" "$STREAM_HOME/.config"
chown -R "$STREAM_USER:$STREAM_USER" /var/log/sunshine
chown -R "$STREAM_USER:$STREAM_USER" "/var/log/$STREAM_USER"

# Configure Xwrapper to allow non-console users to run Xorg
# This is required for the stream user to start Xorg from systemd
log_info "Configuring Xwrapper..."
cat > /etc/X11/Xwrapper.config <<EOF
# Allow any user to run Xorg (required for systemd service running as stream user)
# Security: The stream user is restricted and only runs the isolated streaming session
allowed_users=anybody
EOF

# Verify Xwrapper config was created
if [[ ! -f /etc/X11/Xwrapper.config ]]; then
    log_fatal "Failed to create /etc/X11/Xwrapper.config"
fi
log_info "Xwrapper configured: $(cat /etc/X11/Xwrapper.config | grep allowed_users)"

# Configure sudo to allow stream user to run steam/eden/MoonDeckStream as BUDDY_USER
log_info "Configuring sudoers for Steam access..."
SUDOERS_TEMPLATE="$REPO_ROOT/sudoers.d/streamdeck-steam.template"
if [[ -f "$SUDOERS_TEMPLATE" ]]; then
    sed -e "s|__STREAM_USER__|$STREAM_USER|g" -e "s|__BUDDY_USER__|$BUDDY_USER|g" "$SUDOERS_TEMPLATE" > /etc/sudoers.d/streamdeck-steam
    chmod 0440 /etc/sudoers.d/streamdeck-steam
    visudo -c -f /etc/sudoers.d/streamdeck-steam || log_fatal "Invalid sudoers file"
    log_info "Sudoers configured for Steam access"
else
    log_warn "sudoers.d/streamdeck-steam.template not found, skipping"
fi

# Install udev rules (templates: input isolation) and static *.rules (e.g. tty for headless Xorg)
log_info "Installing udev rules..."
for template in "$REPO_ROOT"/udev/*.rules.template; do
    [[ -f "$template" ]] || continue
    basename_no_tpl="$(basename "$template" .rules.template)"
    out_name="${basename_no_tpl}.rules"
    sed "s|__STREAM_GROUP__|$STREAM_GROUP|g" "$template" > "/etc/udev/rules.d/$out_name"
    log_info "Installed udev rule: $out_name"
done
for rule in "$REPO_ROOT"/udev/*.rules; do
    [[ -f "$rule" ]] || continue
    case "$rule" in
        *.rules.template) continue ;;
    esac
    base="$(basename "$rule")"
    cp "$rule" "/etc/udev/rules.d/$base"
    log_info "Installed udev rule: $base (static)"
done
if compgen -G "$REPO_ROOT/udev/*.rules.template" >/dev/null || compgen -G "$REPO_ROOT/udev/*.rules" >/dev/null; then
    # Remove stale rules from previous naming schemes (61-, 99-)
    for stale in /etc/udev/rules.d/61-streamdeck-sunshine-*.rules \
                 /etc/udev/rules.d/99-streamdeck-sunshine-*.rules; do
        [[ -f "$stale" ]] || continue
        rm -f "$stale"
        log_info "Removed stale udev rule: $(basename "$stale")"
    done
    udevadm control --reload-rules
    udevadm trigger --subsystem-match=tty
    udevadm trigger --subsystem-match=input
fi
if ! compgen -G "$REPO_ROOT/udev/*.rules.template" >/dev/null && ! compgen -G "$REPO_ROOT/udev/*.rules" >/dev/null; then
    log_warn "No udev rules (templates or static) found in: $REPO_ROOT/udev/"
fi

# Stream seat (sway): a logind seat whose master is vkms, the kernel's virtual KMS card, holding
# Sunshine's keyboard and mice, so they reach the stream sway and not the desktop on seat0
# (udev/sway/72-streamdeck-stream-seat.rules). The desktop user may suspend and power off while
# the stream user's session exists (polkit/50-streamdeck-stream-session.rules.template).
STREAM_SEAT=seat-stream
SEAT_RULE=/etc/udev/rules.d/72-streamdeck-stream-seat.rules
VKMS_LOAD=/etc/modules-load.d/streamdeck-vkms.conf
STREAM_SESSION_RULE=/etc/polkit-1/rules.d/50-streamdeck-stream-session.rules
if [[ "$STREAM_BACKEND" == sway ]]; then
    install -m 0644 "$REPO_ROOT/udev/sway/72-streamdeck-stream-seat.rules" "$SEAT_RULE"
    echo vkms > "$VKMS_LOAD"
    sed -e "s|__STREAM_USER__|$STREAM_USER|g" -e "s|__BUDDY_USER__|$BUDDY_USER|g" \
        "$REPO_ROOT/polkit/50-streamdeck-stream-session.rules.template" > "$STREAM_SESSION_RULE"
    chmod 0644 "$STREAM_SESSION_RULE"
    udevadm control --reload-rules
    modprobe vkms || log_fatal "Cannot load the vkms kernel module (CONFIG_DRM_VKMS), which the stream seat needs"
    udevadm trigger --subsystem-match=drm --subsystem-match=input
    udevadm settle
    loginctl show-seat "$STREAM_SEAT" >/dev/null 2>&1 \
        || log_fatal "logind did not create $STREAM_SEAT from vkms (loginctl seat-status $STREAM_SEAT; udevadm info /sys/class/drm/card*)"
    log_info "Stream seat $STREAM_SEAT ready (vkms; $(basename "$SEAT_RULE"), $(basename "$STREAM_SESSION_RULE"))"
else
    rm -f "$SEAT_RULE" "$VKMS_LOAD" "$STREAM_SESSION_RULE"
    udevadm control --reload-rules
    udevadm trigger --subsystem-match=drm --subsystem-match=input
fi

# Install Xorg config
log_info "Installing Xorg configuration..."
XORG_CONF="/etc/X11/xorg.conf.d/99-streamdeck.conf"
if [[ -f "$REPO_ROOT/xorg/99-streamdeck.conf.template" ]]; then
    # For now, copy template as-is (could add variable substitution later)
    cp "$REPO_ROOT/xorg/99-streamdeck.conf.template" "$XORG_CONF"
    log_info "Installed Xorg config: $XORG_CONF"
else
    log_fatal "Xorg template not found: $REPO_ROOT/xorg/99-streamdeck.conf.template"
fi

# Install Sunshine config
log_info "Installing Sunshine configuration..."
SUNSHINE_CONF="$STREAM_HOME/.config/sunshine/sunshine.conf"
if [[ -f "$REPO_ROOT/sunshine/sunshine.conf.template" ]]; then
    # Substitute DISPLAY, capture method and ADAPTER_NAME (NVENC GPU; see docs/installing.md):
    # wlr capture takes the GPU's render node (also sway's renderer), x11 capture its PCI bus id.
    if [[ "$STREAM_BACKEND" == sway ]]; then
        CAPTURE=wlr
        RENDER_NODE="$(nvidia_render_node)" || log_fatal "No NVIDIA DRM render node in /sys/class/drm (is nvidia-drm loaded?)"
        ADAPTER_NAME="${ADAPTER_NAME:-$RENDER_NODE}"
    else
        CAPTURE=x11
        ADAPTER_NAME="${ADAPTER_NAME:-00000000:01:00.0}"
    fi
    sed -e "s|:99|$STREAM_DISPLAY|g" -e "s|__CAPTURE__|$CAPTURE|g" -e "s|__ADAPTER_NAME__|$ADAPTER_NAME|g" \
        "$REPO_ROOT/sunshine/sunshine.conf.template" > "$SUNSHINE_CONF"
    chown "$STREAM_USER:$STREAM_USER" "$SUNSHINE_CONF"
    log_info "Installed Sunshine config: $SUNSHINE_CONF"
else
    log_fatal "Sunshine template not found: $REPO_ROOT/sunshine/sunshine.conf.template"
fi

# Install Sunshine apps.json (MoonDeck-first: MoonDeckStream + Desktop/Steam BP for debug).
# Template placeholders: :99 -> STREAM_DISPLAY; __BUDDY_USER__ / __BUDDY_UID__ -> Buddy user and UID.
# MoonDeckStream must run as Buddy user (same user as Buddy) and with SUNSHINE_LAUNCHED=1, DISPLAY, etc.
# MoonDeckStream app cmd is /usr/local/bin/MoonDeckStream (wrapper that kills stale PIDs and exec's real binary).
log_info "Installing Sunshine apps.json..."
APPS_JSON="$STREAM_HOME/.config/sunshine/apps.json"
BUDDY_UID=""
if id "$BUDDY_USER" &>/dev/null; then
    BUDDY_UID=$(id -u "$BUDDY_USER")
fi
if [[ -f "$REPO_ROOT/sunshine/apps.json.template" ]]; then
    sed -e "s|:99|$STREAM_DISPLAY|g" \
        -e "s|__BUDDY_USER__|$BUDDY_USER|g" \
        -e "s|__BUDDY_UID__|${BUDDY_UID:-0}|g" \
        "$REPO_ROOT/sunshine/apps.json.template" > "$APPS_JSON"
    chown "$STREAM_USER:$STREAM_USER" "$APPS_JSON"
    log_info "Installed apps.json: $APPS_JSON"
    if ! grep -q "sudo -u $BUDDY_USER.*MoonDeckStream" "$APPS_JSON" 2>/dev/null; then
        log_warn "MoonDeckStream app cmd may not run as $BUDDY_USER — check $APPS_JSON; exit 134 will persist if it runs as $STREAM_USER"
    fi
else
    log_warn "apps.json template not found, using default"
fi

# Per-game Sunshine apps (optional, machine-local): ~BUDDY_USER/.config/streamdeck/games.json lists
# [{"name": ..., "command": [absolute executable, args...]}]. Each game becomes a Sunshine app whose
# lifetime is the stream's: Sunshine owns the game process and stops it when the client quits the app
# (exit-timeout, then forced), and systemd-inhibit holds a sleep block for exactly that lifetime.
# Generated from the file: the apps.json entries, a sudoers rule per exact command (the stream user
# runs it as BUDDY_USER), and a polkit rule letting the stream user take the block (logind denies
# processes outside a login session by default). A client that disconnects without quitting leaves the app
# running, so streamdeck-idle-quit.service stops a game nobody has streamed for 30 minutes, or for
# the game's own "idle_quit_seconds" (passed to it in the inhibitor's Why).
# Without the file, the sudoers and polkit rules and the idle-quit service are removed.
BUDDY_HOME="$(getent passwd "$BUDDY_USER" | cut -d: -f6)"
GAMES_JSON="$BUDDY_HOME/.config/streamdeck/games.json"
GAMES_SUDOERS="/etc/sudoers.d/streamdeck-games"
INHIBIT_RULE="/etc/polkit-1/rules.d/50-streamdeck-inhibit.rules"
GAME_EXIT_TIMEOUT=10
if [[ -f "$GAMES_JSON" ]]; then
    log_info "Installing per-game Sunshine apps from $GAMES_JSON..."
    # Arguments end up in a sudoers Cmnd and a Sunshine cmd string: keep them free of separators/quoting.
    jq -e 'type == "array" and length > 0 and all(.[];
              (.name | type == "string" and length > 0)
              and (.command | type == "array" and length > 0
                   and all(.[]; type == "string" and test("^[^\\s,:=\\\\\"]+$")))
              and ((.idle_quit_seconds // 1) | type == "number" and . == floor and . > 0))' "$GAMES_JSON" >/dev/null \
        || log_fatal "$GAMES_JSON must be a non-empty list of {\"name\": \"...\", \"command\": [\"/abs/executable\", \"args\"...], optional \"idle_quit_seconds\": <positive integer>}; command arguments may not contain whitespace or , : = \\ \" (see docs/installing.md#per-game-sunshine-apps)"
    while IFS= read -r exe; do
        [[ "$exe" == /* && -x "$exe" ]] || log_fatal "Game command is not an executable absolute path: $exe (in $GAMES_JSON)"
    done < <(jq -r '.[].command[0]' "$GAMES_JSON")

    {
        echo "# Generated by install.sh from $GAMES_JSON; edit that file and re-run install.sh."
        jq -r --arg s "$STREAM_USER" --arg b "$BUDDY_USER" \
            '.[] | "\($s) ALL=(\($b)) NOPASSWD: \(.command | join(" "))"' "$GAMES_JSON"
    } > "$GAMES_SUDOERS.new"
    chmod 0440 "$GAMES_SUDOERS.new"
    visudo -c -f "$GAMES_SUDOERS.new" >/dev/null || log_fatal "Generated sudoers is invalid: $GAMES_SUDOERS.new"
    mv "$GAMES_SUDOERS.new" "$GAMES_SUDOERS"

    sed -e "s|__STREAM_USER__|$STREAM_USER|g" "$REPO_ROOT/polkit/50-streamdeck-inhibit.rules.template" > "$INHIBIT_RULE"
    chmod 0644 "$INHIBIT_RULE"
    # polkitd picks up rules.d changes itself; prove the stream user can now take the block.
    for _ in 1 2 3 4 5; do
        sudo -u "$STREAM_USER" systemd-inhibit --what=sleep --mode=block --who=streamdeck-install --why=check true 2>/dev/null && break
        sleep 1
    done
    sudo -u "$STREAM_USER" systemd-inhibit --what=sleep --mode=block --who=streamdeck-install --why=check true \
        || log_fatal "$STREAM_USER cannot take a sleep inhibitor; check $INHIBIT_RULE and journalctl -u polkit"

    jq --slurpfile games "$GAMES_JSON" \
       --arg user "$BUDDY_USER" --arg home "$BUDDY_HOME" --arg uid "$BUDDY_UID" \
       --arg display "$STREAM_DISPLAY" --argjson timeout "$GAME_EXIT_TIMEOUT" '
        .apps += [$games[0][] | {
            name,
            cmd: ("systemd-inhibit --what=sleep --mode=block --who=streamdeck --why=streaming"
                  + (if .idle_quit_seconds then ":idle_quit_seconds=\(.idle_quit_seconds)" else "" end)
                  + " sudo -u \($user) HOME=\($home) USER=\($user) XDG_RUNTIME_DIR=/run/user/\($uid)"
                  + " DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/\($uid)/bus PULSE_SINK=StreamDeck-Bridge"
                  + " DISPLAY=\($display) " + (.command | join(" "))),
            "exit-timeout": $timeout,
            output: ((.name | ascii_downcase | gsub("[^a-z0-9]+"; "-")) + ".log")
          }]
    ' "$APPS_JSON" > "$APPS_JSON.tmp" || log_fatal "Failed to add games from $GAMES_JSON to $APPS_JSON"
    mv "$APPS_JSON.tmp" "$APPS_JSON"
    chown "$STREAM_USER:$STREAM_USER" "$APPS_JSON"
    log_info "Per-game apps installed: $(jq -r '[.[].name] | join(", ")' "$GAMES_JSON")"
    install -m 0755 "$REPO_ROOT/scripts/idle-quit.sh" /usr/local/bin/streamdeck-idle-quit
else
    rm -f "$GAMES_SUDOERS" "$INHIBIT_RULE"
fi

# On sway, Xwayland's display number is only known once it starts (sway publishes it), so every app
# runs through streamdeck-xwayland-run, which sets DISPLAY, instead of a fixed DISPLAY=.
if [[ "$STREAM_BACKEND" == sway ]]; then
    install -m 0755 "$REPO_ROOT/scripts/streamdeck-xwayland-run.sh" /usr/local/bin/streamdeck-xwayland-run
    jq --arg run /usr/local/bin/streamdeck-xwayland-run \
        'del(.env.DISPLAY) | .apps[].cmd |= ($run + " " + gsub(" DISPLAY=[^ ]+"; ""))' \
        "$APPS_JSON" > "$APPS_JSON.tmp" || log_fatal "Failed to route $APPS_JSON apps through streamdeck-xwayland-run"
    mv "$APPS_JSON.tmp" "$APPS_JSON"
    chown "$STREAM_USER:$STREAM_USER" "$APPS_JSON"
    log_info "Apps run on the sway Xwayland via streamdeck-xwayland-run"
fi

# Install systemd units (from templates)
log_info "Installing systemd units..."

# Stop existing services before updating (idempotent - won't fail if not running)
systemctl stop streamdeck-sunshine.service 2>/dev/null || true
systemctl stop streamdeck-xorg.service 2>/dev/null || true
systemctl stop streamdeck-sway.service 2>/dev/null || true

# Sunshine requires the display unit of the chosen backend; the other one is disabled below.
if [[ "$STREAM_BACKEND" == sway ]]; then
    DISPLAY_UNIT=streamdeck-sway.service
    OTHER_DISPLAY_UNIT=streamdeck-xorg.service
    DISPLAY_ENV="\"WAYLAND_DISPLAY=wayland-1\" \"XDG_RUNTIME_DIR=/run/user/$STREAM_UID\""
else
    DISPLAY_UNIT=streamdeck-xorg.service
    OTHER_DISPLAY_UNIT=streamdeck-sway.service
    DISPLAY_ENV="\"DISPLAY=$STREAM_DISPLAY\""
fi

substitute_systemd() {
    local src="$1"
    local dest="$2"
    sed -e "s|__STREAM_USER__|$STREAM_USER|g" \
        -e "s|__STREAM_GROUP__|$STREAM_GROUP|g" \
        -e "s|__STREAM_DISPLAY__|$STREAM_DISPLAY|g" \
        -e "s|__STREAM_HOME__|$STREAM_HOME|g" \
        -e "s|__BUDDY_USER__|$BUDDY_USER|g" \
        -e "s|__STREAM_UID__|$STREAM_UID|g" \
        -e "s|__RENDER_NODE__|${RENDER_NODE:-}|g" \
        -e "s|__DISPLAY_UNIT__|$DISPLAY_UNIT|g" \
        -e "s|__DISPLAY_ENV__|$DISPLAY_ENV|g" \
        "$src" > "$dest"
}

XORG_TPL="$REPO_ROOT/systemd/streamdeck-xorg.service.template"
SUNSHINE_TPL="$REPO_ROOT/systemd/streamdeck-sunshine.service.template"
if [[ -f "$XORG_TPL" ]]; then
    substitute_systemd "$XORG_TPL" /etc/systemd/system/streamdeck-xorg.service
    log_info "Installed streamdeck-xorg.service"
else
    log_fatal "Xorg unit template not found: $XORG_TPL"
fi
if [[ -f "$SUNSHINE_TPL" ]]; then
    substitute_systemd "$SUNSHINE_TPL" /etc/systemd/system/streamdeck-sunshine.service
    log_info "Installed streamdeck-sunshine.service"
else
    log_fatal "Sunshine unit template not found: $SUNSHINE_TPL"
fi

if [[ "$STREAM_BACKEND" == sway ]]; then
    substitute_systemd "$REPO_ROOT/systemd/streamdeck-sway.service.template" /etc/systemd/system/streamdeck-sway.service
    install -d -o "$STREAM_USER" -g "$STREAM_USER" "$STREAM_HOME/.config/sway"
    substitute_systemd "$REPO_ROOT/sway/config.template" "$STREAM_HOME/.config/sway/config"
    chown "$STREAM_USER:$STREAM_USER" "$STREAM_HOME/.config/sway/config"
    # The stream user has no login session; linger gives it /run/user/<uid> for sway's sockets.
    loginctl enable-linger "$STREAM_USER"
    log_info "Installed streamdeck-sway.service and $STREAM_HOME/.config/sway/config"
fi

IDLE_QUIT_UNIT=/etc/systemd/system/streamdeck-idle-quit.service
if [[ -f "$GAMES_JSON" ]]; then
    substitute_systemd "$REPO_ROOT/systemd/streamdeck-idle-quit.service.template" "$IDLE_QUIT_UNIT"
    log_info "Installed streamdeck-idle-quit.service"
elif [[ -f "$IDLE_QUIT_UNIT" ]]; then
    systemctl disable --now streamdeck-idle-quit.service
    rm -f "$IDLE_QUIT_UNIT" /usr/local/bin/streamdeck-idle-quit
    log_info "Removed streamdeck-idle-quit.service (no per-game apps)"
fi

# Reload systemd after installing all units
systemctl daemon-reload

# Enable services
log_info "Enabling services..."
if systemctl cat "$OTHER_DISPLAY_UNIT" &>/dev/null; then
    systemctl disable --now "$OTHER_DISPLAY_UNIT"
fi
systemctl enable "$DISPLAY_UNIT"
systemctl enable streamdeck-sunshine.service
if [[ -f "$GAMES_JSON" ]]; then
    systemctl enable streamdeck-idle-quit.service
fi

# Kill any stray Sunshine processes that might conflict
log_info "Checking for conflicting Sunshine processes..."
if pgrep -u "$STREAM_USER" sunshine &>/dev/null; then
    log_warn "Found existing Sunshine processes, stopping them..."
    pkill -u "$STREAM_USER" sunshine || true
    sleep 1
fi

# Start services
log_info "Starting services..."
# The display unit's ExecStartPost waits until its display is usable.
systemctl restart "$DISPLAY_UNIT" || log_error "Failed to start $DISPLAY_UNIT"
systemctl restart streamdeck-sunshine.service || log_error "Failed to start streamdeck-sunshine"
if [[ -f "$GAMES_JSON" ]]; then
    systemctl restart streamdeck-idle-quit.service || log_error "Failed to start streamdeck-idle-quit"
fi
sleep 12  # Give Sunshine time to initialize, test encoders, and recover from system tray crashes

# Health checks
log_info "Running health checks..."

HEALTH_FAILED=0

# GPU check
if check_nvidia_smi; then
    log_info "✓ nvidia-smi working"
else
    log_error "✗ nvidia-smi failed"
    HEALTH_FAILED=1
fi

# NVENC check
if check_nvenc; then
    log_info "✓ NVENC encoder detected"
else
    log_error "✗ NVENC encoder not detected"
    HEALTH_FAILED=1
fi

if [[ "$STREAM_BACKEND" == sway ]]; then
    # The stream sway's logind session is the active one on the stream seat (its input depends on it).
    seat_session="$(loginctl show-seat "$STREAM_SEAT" -p ActiveSession --value 2>/dev/null || true)"
    if [[ -n "$seat_session" ]] && [[ "$(loginctl show-session "$seat_session" -p Name --value)" == "$STREAM_USER" ]]; then
        log_info "✓ sway's session $seat_session is active on $STREAM_SEAT"
    else
        log_error "✗ No active $STREAM_USER session on $STREAM_SEAT: sway gets no keyboard or mouse (loginctl seat-status $STREAM_SEAT; journalctl -u streamdeck-sway)"
        HEALTH_FAILED=1
    fi
    # Sway publishes its Xwayland display only after the buddy user is allowed on it.
    if XWAYLAND_DISPLAY="$(cat /run/streamdeck-sway/display 2>/dev/null)" \
        && sudo -u "$BUDDY_USER" DISPLAY="$XWAYLAND_DISPLAY" xhost &>/dev/null; then
        log_info "✓ sway Xwayland $XWAYLAND_DISPLAY accessible to $BUDDY_USER"
    else
        log_error "✗ sway Xwayland not published or not accessible to $BUDDY_USER (journalctl _COMM=sway _UID=$STREAM_UID)"
        HEALTH_FAILED=1
    fi
else
    # Xorg display check
    if check_xorg_display "$STREAM_DISPLAY"; then
        log_info "✓ Xorg display $STREAM_DISPLAY accessible"
    else
        log_error "✗ Xorg display $STREAM_DISPLAY not accessible"
        HEALTH_FAILED=1
    fi

    # Xorg mode check
    if check_xorg_mode "$STREAM_DISPLAY" "1280x800"; then
        log_info "✓ Mode 1280x800 found on display"
    else
        log_error "✗ Mode 1280x800 not found"
        HEALTH_FAILED=1
    fi
fi

# Sunshine service check
if check_sunshine_service; then
    log_info "✓ streamdeck-sunshine.service is active"
else
    log_error "✗ streamdeck-sunshine.service is not active"
    HEALTH_FAILED=1
fi

# Input isolation: Sunshine creates its keyboard and mice when it starts. Each must be on the stream
# seat (sway) or carry the udev rule's LIBINPUT_IGNORE_DEVICE, or the desktop compositor takes
# Moonlight's input. No device at all means Sunshine renamed them: update the patterns in
# scripts/lib.sh and the udev/Xorg templates.
SUNSHINE_EVENTS="$(sunshine_input_events)"
LEAKING=""
while IFS=$'\t' read -r event name; do
    [[ -n "$event" ]] || continue
    props="$(udevadm info -q property "/dev/input/$event")"
    grep -qx -e 'LIBINPUT_IGNORE_DEVICE=1' -e "ID_SEAT=$STREAM_SEAT" <<< "$props" || LEAKING+=" $event ($name)"
done <<< "$SUNSHINE_EVENTS"
if [[ -z "$SUNSHINE_EVENTS" ]]; then
    log_error "✗ No Sunshine input device named \"libvirtualhid *\" (scripts/lib.sh); Sunshine's names are in /sys/class/input/event*/device/name"
    HEALTH_FAILED=1
elif [[ -n "$LEAKING" ]]; then
    log_error "✗ Sunshine input devices reach the desktop (neither on $STREAM_SEAT nor LIBINPUT_IGNORE_DEVICE):$LEAKING"
    HEALTH_FAILED=1
else
    log_info "✓ Sunshine input devices hidden from the desktop: $(cut -f2 <<< "$SUNSHINE_EVENTS" | paste -sd, -)"
fi

# Idle quit check (per-game apps only)
if [[ -f "$GAMES_JSON" ]]; then
    if systemctl is-active --quiet streamdeck-idle-quit.service; then
        log_info "✓ streamdeck-idle-quit.service is active"
    else
        log_error "✗ streamdeck-idle-quit.service is not active (journalctl -u streamdeck-idle-quit)"
        HEALTH_FAILED=1
    fi
fi

# Sunshine logs check
SUNSHINE_LOG_DIR="/var/log/sunshine"
if check_sunshine_logs; then
    log_info "✓ Sunshine logs show successful startup"
else
    log_error "✗ Sunshine logs not found or show errors"
    HEALTH_FAILED=1
fi

# Audio connectivity check (Sunshine → Buddy's PipeWire-Pulse via TCP)
if check_audio_tcp; then
    log_info "✓ Audio: $STREAM_USER can reach PipeWire-Pulse at tcp:127.0.0.1:4713"
else
    log_error "✗ Audio: $STREAM_USER cannot reach PipeWire-Pulse (stream will have no audio)"
    HEALTH_FAILED=1
fi

# Summary
if [[ $HEALTH_FAILED -eq 0 ]]; then
    log_info ""
    log_info "Collecting post-install diagnostic logs..."
    INSTALL_LOG_DIR="$("$REPO_ROOT/collect-logs.sh")"
    log_info "Logs collected to: $INSTALL_LOG_DIR"
    log_info ""
    log_info "=========================================="
    log_info "Setup completed successfully!"
    log_info "=========================================="
    log_info ""
    log_info "Services are running:"
    log_info "  - $DISPLAY_UNIT"
    log_info "  - streamdeck-sunshine.service"
    log_info ""
    log_info "Next steps:"
    log_info "  1. Pair Moonlight on Steam Deck with this PC"
    log_info "  2. Run ./test-full-cycle.sh for end-to-end testing"
    exit 0
else
    log_error ""
    log_error "=========================================="
    log_error "Setup completed with errors!"
    log_error "=========================================="
    log_error ""
    log_error "Collecting diagnostic logs..."
    INSTALL_LOG_DIR="$("$REPO_ROOT/collect-logs.sh")"
    log_error "Logs collected to: $INSTALL_LOG_DIR"
    exit 1
fi
