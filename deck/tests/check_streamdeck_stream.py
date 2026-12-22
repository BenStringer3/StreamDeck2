"""Self-check for deck/bin/streamdeck-stream. Run: python3 -I deck/tests/check_streamdeck_stream.py"""
import importlib.machinery, importlib.util, socket, tempfile, threading
from pathlib import Path

src = str(Path(__file__).resolve().parent.parent / "bin/streamdeck-stream")
loader = importlib.machinery.SourceFileLoader("sds", src)
spec = importlib.util.spec_from_loader("sds", loader); m = importlib.util.module_from_spec(spec); loader.exec_module(m)
tmp = Path(tempfile.mkdtemp()); m.LOG_PATH = tmp / "log"; m.WAKE_HOOKS = tmp / "wake.d"
conf = tmp / "Moonlight.conf"; m.MOONLIGHT_CONF = conf
UUID = "BA7BA79E-779C-1507-701D-36A8CC677533"
vpn = socket.socket(); vpn.bind(("127.0.0.1", 0)); vpn.listen()
VPN_ADDR, VPN_PORT = vpn.getsockname()
mac = r"@ByteArray(`\xcf\x84w$\x9f)"
conf.write_text(f"""[hosts]
1\\uuid=OTHER
1\\localaddress=1.2.3.4
1\\mac={mac}
2\\uuid={UUID}
2\\localaddress=10.255.255.1
2\\localport=47989
2\\manualaddress={VPN_ADDR}
2\\manualport={VPN_PORT}
2\\remoteaddress=
2\\mac={mac}
""")

# Parsing: LAN first, MAC decoded, UUID looked up by any address.
eps, got_mac = m.host_entry(UUID.lower())
assert eps == [("10.255.255.1", 47989), (VPN_ADDR, VPN_PORT)], eps
assert got_mac.hex(":") == "60:cf:84:77:24:9f", got_mac.hex(":")
assert m.host_uuid(VPN_ADDR) == UUID and m.host_uuid("1.2.3.4") == "OTHER"
assert m.first_answering(eps) == (VPN_ADDR, VPN_PORT)  # away from the LAN: the address that answers

# Bitrate: full on the LAN, lower over Tailscale, the internet or a hostname.
assert m.bitrate_kbps("192.168.2.199") == m.BITRATE_KBPS
for addr in ("100.75.160.25", "79.219.253.123", "omarchy"):
    assert m.bitrate_kbps(addr) == m.REMOTE_BITRATE_KBPS, addr

# Asleep host with no MAC: a wake hook is the only way, and it gets the host in its environment.
conf.write_text(conf.read_text().replace(mac, r"@ByteArray(\0)"))
eps2, mac2 = m.host_entry(UUID)
assert eps2 == eps and mac2 is None, (eps2, mac2)
up = socket.socket(); up.bind(("127.0.0.1", 0))
try:
    m.wake_and_settle(UUID, [up.getsockname()], None)
    raise AssertionError("no MAC and no hooks must fail")
except RuntimeError:
    pass
m.WAKE_HOOKS.mkdir()
seen = tmp / "seen"
hook = m.WAKE_HOOKS / "10-home"
hook.write_text(f'#!/bin/sh\necho "$STREAMDECK_HOST_UUID $STREAMDECK_HOST_MAC" > {seen}\n')
hook.chmod(0o755)
(m.WAKE_HOOKS / "20-broken").write_text("#!/bin/sh\necho nope >&2; exit 3\n")
(m.WAKE_HOOKS / "20-broken").chmod(0o755)
(m.WAKE_HOOKS / "README").write_text("not executable, not run\n")
m.BOUNCE_WINDOW_S = 1
threading.Timer(0.5, up.listen).start()  # the host wakes after the hook ran
assert m.wake_and_settle(UUID, [up.getsockname()], None) == up.getsockname()
assert seen.read_text() == f"{UUID} \n", seen.read_text()
assert "wake hook 20-broken exited 3: nope" in m.LOG_PATH.read_text()
print("ok")
