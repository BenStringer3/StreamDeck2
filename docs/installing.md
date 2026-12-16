# Installation and configuration

## Supported distributions

- **Arch Linux** — Tested. Install uses `pacman` and optionally `yay` for AUR (Sunshine, moondeckbuddy-appimage).
- **Debian / Ubuntu** — Dependencies installed via `apt`; Sunshine and MoonDeck Buddy must be installed separately (PPA, AppImage, or manual). See [Sunshine docs](https://docs.lizardbyte.dev/projects/sunshine/) and [MoonDeck Buddy](https://github.com/FrogTheFrog/moondeck-buddy).
- **Fedora** — Dependencies via `dnf`; Sunshine/Buddy as on Debian (manual or AppImage).
- **openSUSE** — Dependencies via `zypper` (package names checked on Tumbleweed); Sunshine/Buddy as on Debian.
- **Other** — Derivatives are recognised through `ID_LIKE` in `/etc/os-release` (e.g. Omarchy as Arch). For any other distribution, install `sway`, Xwayland, `xhost`, `jq`, `xterm` and Sunshine yourself, then run `sudo SKIP_DEPS=1 ./install.sh`.

`install.sh` checks that `sway`, `Xwayland`, `xhost`, `jq`, `sunshine` and `nvidia-smi` are on `PATH` before going on. `nvidia-smi` comes with your NVIDIA driver's utilities (Arch `nvidia-utils`, Debian `nvidia-smi`, Ubuntu `nvidia-utils-<driver version>`, Fedora RPM Fusion `xorg-x11-drv-nvidia-cuda`, openSUSE NVIDIA's repository); `install.sh` does not install it, because it must match the driver.

All need **systemd** as init (`install.sh` stops otherwise), with logind and user units, and the kernel's **`vkms`** module (`CONFIG_DRM_VKMS`; `install.sh` stops with an error if it cannot load it): it gives the stream its own logind seat, so Moonlight's keyboard and mouse reach the stream and not your desktop.

## Install entry point

```bash
sudo ./install.sh
```

The user who runs `sudo ./install.sh` is used as **BUDDY_USER** by default (the desktop user under which MoonDeck Buddy and Steam run). To use a different user:

```bash
BUDDY_USER=myuser sudo ./install.sh
```

## Uninstall

```bash
sudo ./uninstall.sh --dry-run   # what it would remove and restore
sudo ./uninstall.sh
```

`install.sh` records everything it puts on the system in `/etc/streamdeck/manifest`; `uninstall.sh` stops and disables the streamdeck units and removes exactly those files: units, udev and polkit rules, sudoers rules, the vkms module load, the `/usr/local/bin` wrappers, the MoonDeck Buddy AppImage fallback, and the PipeWire and Buddy drop-ins in `BUDDY_USER`'s home. It restores the two MoonDeck Buddy settings `install.sh` changed (`steam_exec_override`, `env_capture_regex`), re-enables a distribution `sunshine.service` it disabled, and turns off the stream user's linger.

It keeps `STREAM_USER` and its home, which hold Sunshine's pairing with your Moonlight clients (a reinstall needs no re-pairing; remove them with `userdel -r streamdeck`), `/var/log/sunshine`, installed packages, and MoonDeck Buddy's own autostart (`MoonDeckBuddy --disable-autostart`).

## Environment variables (install)

| Variable      | Default              | Description |
|---------------|----------------------|-------------|
| `BUDDY_USER`  | `$SUDO_USER` | Desktop user for MoonDeck Buddy and Steam. Defaults to the user who ran `sudo ./install.sh` (`$SUDO_USER` set by sudo). If you run the installer as root without `sudo` (e.g. `su -`), set `BUDDY_USER` explicitly — it is not guessed. |
| `STREAM_USER` | `streamdeck`         | System user that runs Sunshine and the stream's headless sway. |
| `SKIP_DEPS`   | (unset)              | Set to `1` to skip package and AUR installation (use when deps are installed manually). |
| `ADAPTER_NAME`| (see below)          | GPU for Sunshine NVENC (optional; see **GPU / adapter_name**). |

## Install config file

After a successful install, `/etc/streamdeck/install.conf` is created (mode 644) with:

- `STREAM_USER`
- `BUDDY_USER`
- `STREAM_GROUP`

Other scripts (`collect-logs.sh`, `check-input-pipeline.sh`, `test-full-cycle.sh`) read this file so they use the same users and paths. You can override by setting the same variables in the environment.

## Per-game Sunshine apps

A per-game app lets a Moonlight client start one game directly, e.g. from a Steam Deck library shortcut running `moonlight stream <host> "<name>"`. The game's lifetime follows the stream:

- **Start:** Moonlight wakes the host (Wake-on-LAN to the paired host's MAC) and Sunshine runs the game's command as `BUDDY_USER` under `systemd-inhibit --what=sleep --mode=block`, so the host cannot suspend mid-stream.
- **Quit:** when the client quits the app (Moonlight's *Quit app after stream* setting, or quitting from the Moonlight menu), Sunshine asks the game to exit, waits `exit-timeout` (10 s), then terminates it. `systemd-inhibit` exits with the game and the sleep block is released.
- **Disconnect without quitting:** the game keeps running so the client can resume. After 30 minutes with no client streaming, `streamdeck-idle-quit.service` stops it the same way. Set a game's own limit with `"idle_quit_seconds"` in its entry, or change the default with `STREAMDECK_IDLE_QUIT_SECONDS` in a drop-in (`systemctl edit streamdeck-idle-quit`). It checks once a minute.

List the games in **`~BUDDY_USER/.config/streamdeck/games.json`** (machine-local, not in the repo) and re-run `sudo ./install.sh`:

```json
[
  {"name": "inFAMOUS", "command": ["/home/ben/.local/bin/rpcs3-streamdeck", "/home/ben/Games/ps3/inFamous-BCES00220/PS3_GAME/USRDIR/EBOOT.BIN"]},
  {"name": "GTA VI", "command": ["/home/ben/.local/bin/gta6-streamdeck"], "idle_quit_seconds": 300}
]
```

`command` is an argv list. The first element must be an executable absolute path, and no argument may contain whitespace or `, : = \ "`, because the command becomes both a sudoers rule and the Sunshine `cmd`. The command must stay in the foreground (no daemonising launcher), or Sunshine loses track of it. That rules out `steam steam://rungameid/...`: Steam hands the launch to its own process, so quitting the stream would not stop the game.

From the file, `install.sh` generates:

| Generated | Purpose |
|---|---|
| Entries appended to `~STREAM_USER/.config/sunshine/apps.json` | One app per game, with `exit-timeout` |
| `/etc/sudoers.d/streamdeck-games` | `STREAM_USER` may run exactly each listed command as `BUDDY_USER` |
| `/etc/polkit-1/rules.d/50-streamdeck-inhibit.rules` | `STREAM_USER` may take a blocking sleep inhibitor (logind denies this to processes outside a login session by default) |
| `/usr/local/bin/streamdeck-idle-quit` + `streamdeck-idle-quit.service` | Stops a game no client has streamed for 30 minutes, or its `idle_quit_seconds` |

Without the file, the sudoers and polkit rules and the idle-quit service are removed.

## Per-distro dependency notes

### Arch Linux

- **Packages:** `sway`, `xorg-xwayland`, `xorg-xhost`, `xterm`, `wl-clipboard`, `jq`.
- **Sunshine:** AUR package `sunshine` (requires [yay](https://github.com/Jguer/yay) or another AUR helper).
- **MoonDeck Buddy:** AUR `moondeckbuddy-appimage` or AppImage fallback (install script downloads to `/opt/moondeckbuddy/` if needed).

### Debian / Ubuntu

- **Packages:** `sway`, `xwayland`, `x11-xserver-utils`, `xterm`, `wl-clipboard`, `jq`. Install with `apt-get install -y ...`.
- **Sunshine:** Not in default repos. Use [LizardByte instructions](https://docs.lizardbyte.dev/projects/sunshine/) (e.g. PPA or AppImage). Ensure `sunshine` is on PATH before or after install.
- **MoonDeck Buddy:** AppImage from [releases](https://github.com/FrogTheFrog/moondeck-buddy/releases); place in `/opt/moondeckbuddy/MoonDeckBuddy.AppImage` or let the install script download it (when `curl` is available).

### Fedora

- **Packages:** `sway`, `xorg-x11-server-Xwayland`, `xhost`, `xterm`, `wl-clipboard`, `jq`. See `dnf search` if install fails.
- **Sunshine / MoonDeck Buddy:** Install manually or via AppImage as on Debian.

### openSUSE

- **Packages:** `sway`, `xwayland`, `xhost`, `xterm`, `wl-clipboard`, `jq` (checked on Tumbleweed).
- **Sunshine / MoonDeck Buddy:** Not in the default repositories; install manually or via AppImage as on Debian.

## GPU (optional)

### adapter_name (Sunshine)

Sunshine’s config uses `adapter_name` to select the GPU for NVENC: the GPU's DRM render node, the same one sway renders on. `install.sh` finds the NVIDIA render node (e.g. `/dev/dri/renderD128`) and substitutes it into `sunshine/sunshine.conf.template`; set `ADAPTER_NAME` to another render node to choose a different GPU. To change after install, edit `/home/<STREAM_USER>/.config/sunshine/sunshine.conf` or re-run install with `ADAPTER_NAME=…`.

Headless video is sway's virtual 1280×800 output (`sway/config.template`); no physical monitor is required.
