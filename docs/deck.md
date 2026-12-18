# The Steam Deck side

[`deck/setup.sh`](../deck/setup.sh) sets up a Deck. Run it on the Deck as the `deck` user, with the host awake; it is safe to re-run.

```bash
git clone https://github.com/BenStringer3/StreamDeck2 && cd StreamDeck2
deck/setup.sh 192.168.1.20                 # a shortcut for every game the host offers
deck/setup.sh 192.168.1.20 "GTA VI"        # only these
```

| Step | What it does |
|---|---|
| Moonlight | Installs the `com.moonlight_stream.Moonlight` flatpak for the user, if no Moonlight flatpak is installed |
| Helpers | Installs `streamdeck-stream` and `steam-cef-eval` into `~/.local/bin` |
| Pairing | If Moonlight is not paired with the host, prints a PIN: enter it at `https://<host>:47990/pin` within 5 minutes |
| Shortcuts | One non-Steam shortcut per host app (not StreamDeck2's Desktop, Steam Big Picture and MoonDeckStream), running `streamdeck-stream <host-uuid> "<app>"`. Made through the running Steam client's debug port, so Steam saves them itself |

Use the host's **IP address**. Moonlight is a flatpak, and on SteamOS it resolves names through the router's DNS only, so names a VPN provides (Tailscale's MagicDNS) do not resolve inside it.

## What a shortcut does

`streamdeck-stream` ([source](../deck/bin/streamdeck-stream)) reads the host from Moonlight's own host list and:

1. Probes each address Moonlight knows for the host (LAN first) and streams over the first that answers. A host added under a VPN address is reached that way when the Deck is away from home.
2. If none answers, wakes it: a Wake-on-LAN broadcast to the MAC Moonlight stored, plus every [wake hook](#wake-hooks), every 5 s for up to 2 minutes. Then it waits out the network drop a host woken by WoL has a few seconds after it first answers, which would otherwise kill the stream.
3. Streams at 30 Mbit/s without V-Sync, and quits the app on the host when you exit the game from Steam. A stream that drops (the Deck sleeps, Wi-Fi goes) leaves the game running to resume; the host's idle-quit ends it later.

Log: `~/.local/state/streamdeck-stream.log` (with each stream's latency and dropped-frame stats). Moonlight's own log of each stream: `~/.local/state/streamdeck-streams/`.

## Wake hooks

Wake-on-LAN reaches the host only from its own LAN. For anything else — a machine at home that sends the WoL for you, a smart plug, a VPN router — put an executable in **`~/.config/streamdeck/wake.d/`**. While the host is asleep, `streamdeck-stream` runs each one (in name order) every 5 s with:

| Variable | Value |
|---|---|
| `STREAMDECK_HOST_UUID` | The host's Moonlight UUID |
| `STREAMDECK_HOST_MAC` | Its MAC, `aa:bb:cc:dd:ee:ff`, or empty when Moonlight has none |

A hook has 5 s to finish. Its non-zero exit and stderr go to the log; the other wake paths carry on. Example, for a home server that relays a TCP connect into a WoL:

```sh
#!/bin/sh
exec timeout 2 bash -c ': < /dev/tcp/homeserver/2222'
```

With neither a stored MAC nor a hook, a sleeping host cannot be woken, and the shortcut says so at once. (Moonlight overwrites the stored MAC with a blank one when it polls the host over an interface without a MAC, such as a VPN; open Moonlight once on the host's LAN to store it again.)
