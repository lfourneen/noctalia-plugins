#!/usr/bin/env python3
"""Exercise Network Center's collectors and its Luau entries."""
import argparse
import json
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

parser = argparse.ArgumentParser()
parser.add_argument("--luau", default="luau")
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
parse_ports = runpy.run_path(str(root / "scan_ports.py"))["parse"]
sample = """
tcp LISTEN 0 511 0.0.0.0:3773 0.0.0.0:* users:(("t3code",pid=4104,fd=3))
tcp LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:*
tcp LISTEN 0 4096 [::]:5355 [::]:*
udp UNCONN 0 0 [fe80::1]%enp0:546 [::]:*
tcp LISTEN 0 511 0.0.0.0:3000 0.0.0.0:* users:(("node",pid=5000,fd=20))
tcp LISTEN 0 511 [::]:3000 [::]:* users:(("node",pid=5000,fd=21))
tcp LISTEN 0 511 127.0.0.1:6463 0.0.0.0:* users:(("electron",pid=1582,fd=144))
tcp LISTEN 0 511 [::1]:6463 [::]:* users:(("electron",pid=1582,fd=145))
"""
assert [p["port"] for p in parse_ports(sample, False, True, False)] == [3000, 3773, 6463, 5355]
assert len(parse_ports(sample, True, False, False)) == 6
assert len(parse_ports(sample, True, False, True)) == 3
assert parse_ports("", True, False, False) == []
shared = 'tcp LISTEN 0 128 127.0.0.1:8766 0.0.0.0:* users:(("worker",pid=301,fd=3),("worker",pid=302,fd=3))'
assert [p["pid"] for p in parse_ports(shared, False, True, False)] == [301, 302]
print("ok - external port collector filters, merges IPv4/IPv6 and preserves shared owners", flush=True)

with tempfile.TemporaryDirectory(prefix="netcenter-tests-") as directory:
    target = Path(directory)
    activation = runpy.run_path(str(root / "wifi_activate.py"))
    wifi_request = {"ssid": "Example", "password": 'sample"secret', "key_mgmt": "wpa-psk"}
    private_request = target / "wifi.json"
    private_request.write_text(json.dumps(wifi_request))
    private_request.chmod(0o600)
    assert activation["take_request"](private_request) == wifi_request and not private_request.exists()
    wifi_calls = []

    def wifi_bus_call(path, interface, method, arguments="()", **kwargs):
        wifi_calls.append((path, method, arguments))
        if method == "AddAndActivateConnection2":
            assert '"psk": <"sample\\"secret">' in arguments and '"persist": <"memory">' in arguments
            return "(objectpath '/profile', objectpath '/active', @a{sv} {})"
        if method == "Get":
            return "(<uint32 2>,)"
        return "()"

    with patch.dict(activation["activate"].__globals__, {"choose_device": lambda _: "/device"}):
        activation["activate"](SimpleNamespace(call=wifi_bus_call), wifi_request)
    assert [call[1] for call in wifi_calls] == ["AddAndActivateConnection2", "Get", "Save"]
    print("ok - Wi-Fi submits the PSK in one D-Bus activation and saves only after it connects", flush=True)
    wifi_calls.clear()
    with patch.dict(activation["activate"].__globals__,
                    {"nmcli": lambda *args: "wpa-psk\n\n"}):
        try:
            activation["activate"](SimpleNamespace(call=wifi_bus_call), {"uuid": "old-profile"})
        except activation["PasswordRequired"]:
            pass
        else:
            raise AssertionError("a saved PSK profile with no password must ask before activation")
    assert wifi_calls == []
    print("ok - saved profiles without a PSK ask once before starting NetworkManager activation", flush=True)

    accounting = runpy.run_path(str(root / "workloads.py"))
    collect = accounting["collect"]
    cgroups = target / "cgroups"
    app = cgroups / "user.slice/user-1000.slice/user@1000.service/app.slice/firefox.scope"
    relay = cgroups / "system.slice/gost-relay.service"
    foreign = cgroups / "user.slice/user-1001.slice/another.scope"
    for path in (app / "delegate", relay, foreign):
        path.mkdir(parents=True)
    (cgroups / "cgroup.controllers").write_text("cpu memory\n")
    (app / "cgroup.freeze").write_text("0\n")
    (relay / "cgroup.freeze").write_text("0\n")
    snapshot = target / "rates"
    snapshot.write_text(
        f"1\t50.0\tready\n{app.stat().st_ino}\t1000\t300\n"
        f"{(app / 'delegate').stat().st_ino}\t20\t10\n{relay.stat().st_ino}\t2000\t500\n"
        f"{foreign.stat().st_ino}\t9000\t0\n"
    )
    workloads = collect(snapshot, cgroups, 1000, 51)["rows"]
    assert [row["label"] for row in workloads] == ["gost-relay.service", "firefox.scope"]
    assert workloads[0]["infrastructure"] and workloads[1]["rx"] == 1020 and workloads[1]["tx"] == 310
    assert workloads[0]["actions"] == ["pause", "restart", "stop", "kill"]
    assert workloads[1]["actions"] == ["pause", "close", "kill"]
    assert collect(snapshot, cgroups, 1000, 56) == {"status": "stale", "rows": []}
    snapshot.write_text("1\t50.0\tsampling\n")
    assert collect(snapshot, cgroups, 1000, 51)["status"] == "sampling"
    snapshot.write_text("77\t50.0\tready\n")
    assert collect(snapshot, cgroups, 1000, 51)["status"] == "unsupported"
    print("ok - workload attribution, infrastructure, sample freshness and protocol compatibility", flush=True)

    commands = []
    key = str(app.relative_to(cgroups))
    identity = str(app.stat().st_ino)

    def run_systemctl(argv, **kwargs):
        commands.append(argv)
        if argv[1:2] == ["info"]:
            return SimpleNamespace(returncode=0, stdout=f"app/{argv[-1]}/x86_64/stable\n", stderr="")
        return SimpleNamespace(returncode=0, stdout=f"/{key}\n", stderr="")

    change = accounting["change_unit"]
    assert change(key, identity, "restart", cgroups, 1000, run_systemctl)["status"] == "unavailable"
    assert change(key, "old-inode", "close", cgroups, 1000, run_systemctl)["status"] == "unavailable"
    assert commands == []
    assert change(key, identity, "close", cgroups, 1000, run_systemctl)["status"] == "done"
    assert commands[0] == [
        "systemctl", "--user", "--no-pager", "--no-ask-password",
        "show", "--property=ControlGroup", "--value", "--", "firefox.scope",
    ]
    assert commands[1][-3:] == ["stop", "--", "firefox.scope"]
    assert "--no-ask-password" not in commands[1]
    relay_key = str(relay.relative_to(cgroups))
    assert change(relay_key, str(relay.stat().st_ino), "restart", cgroups, 1000, run_systemctl)["status"] == "unavailable"
    assert len(commands) == 3 and commands[-1][1] == "--system"
    assert change(key, identity, "resume", cgroups, 1000, run_systemctl)["status"] == "unavailable"
    assert change(key, identity, "pause", cgroups, 1000, run_systemctl)["status"] == "done"
    assert commands[-1][-3:] == ["freeze", "--", "firefox.scope"]
    (app / "cgroup.freeze").write_text("1\n")
    paused = collect(snapshot, cgroups, 1000, 51)["rows"]
    assert len(paused) == 1 and paused[0]["actions"] == ["resume", "close", "kill"]
    assert change(key, identity, "resume", cgroups, 1000, run_systemctl)["status"] == "done"
    assert commands[-1][-3:] == ["thaw", "--", "firefox.scope"]
    assert change(key, identity, "kill", cgroups, 1000, run_systemctl)["status"] == "done"
    assert commands[-1][-5:] == ["--kill-whom=all", "--signal=SIGKILL", "kill", "--", "firefox.scope"]

    with patch("shutil.which", return_value="/bin/flatpak"):
        assert accounting["app_launcher"]("app-flatpak-org.example.App-123.scope") == [
            "/bin/flatpak", "run", "--", "org.example.App",
        ]
    launcher = ["/bin/flatpak", "run", "--", "org.example.App"]
    with patch.dict(change.__globals__, {"app_launcher": lambda _: launcher}), patch("subprocess.Popen") as launch:
        launch.return_value.wait.return_value = 0
        assert change(key, identity, "restart", cgroups, 1000, run_systemctl)["status"] == "done"
        assert commands[-2] == ["/bin/flatpak", "info", "--show-ref", "--", "org.example.App"]
        assert commands[-1][-3:] == ["stop", "--", "firefox.scope"]
        assert launch.call_args.args[0] == launcher
    print("ok - control checks unit identity, enables recovery for frozen apps, and validates relaunch", flush=True)

    hotspot_view = runpy.run_path(str(root / "network_status.py"))["hotspot_view"]
    assert hotspot_view(None, []) is None
    assert hotspot_view({"interface": "ap0", "enabled": False}, [])["present"] is False
    fake_links = [{"ifname": "ap0", "flags": ["UP", "LOWER_UP"], "addr_info": []}]
    fake = hotspot_view.__globals__
    fake["json_command"] = lambda *args: [
        {"dst": "192.0.2.2", "state": ["REACHABLE"]},
        {"dst": "192.0.2.3", "state": ["FAILED"]},
    ]
    hotspot = hotspot_view({"interface": "ap0", "enabled": True, "transparent": True}, fake_links)
    assert hotspot["up"] and hotspot["carrier"] and hotspot["transparent"]
    assert hotspot["neighbors"] == [{"address": "192.0.2.2", "state": "REACHABLE"}]
    print("ok - hotspot distinguishes declared role, live link and observed neighbors", flush=True)

    shutil.copytree(root, target / "netcenter")
    runner = r'''
local modules = {
  ["./net.luau"] = require("./netcenter/net"),
  ["./rates.luau"] = require("./netcenter/rates"),
  ["./traffic.luau"] = require("./netcenter/traffic"),
}
local function loadEntry(source, api, ui, panel, widget)
  local chunk = assert(loadstring(source))
  local env = setmetatable({noctalia = api, ui = ui, panel = panel, barWidget = widget,
    require = function(path) return assert(modules[path]) end}, {__index = getfenv()})
  setfenv(chunk, env)
  chunk()
  return env
end
local pollSource = [====[POLL_SOURCE]====]
local traffic = modules["./traffic.luau"]
local interfaces = {"eth0"}
local rx, tx, first = traffic.sample("eth0: 100 0 0 0 0 0 0 0 200", 1000, nil, interfaces)
assert(rx == 0 and tx == 0)
rx, tx, first = traffic.sample("eth0: 300 0 0 0 0 0 0 0 800\nMihomo: 99999 0 0 0 0 0 0 0 99999", 3000, first, interfaces)
assert(rx == 100 and tx == 300)
rx, tx = traffic.sample("eth0: 0 0 0 0 0 0 0 0 0", 4000, first, interfaces)
assert(rx == 0 and tx == 0)
print("ok - traffic rates use elapsed time, exclude tunnels and handle counter resets")
require("./netcenter/tests/scanner_test")(print, function(api)
  return loadEntry([====[SCANNER_SOURCE]====], api)
end)
require("./netcenter/tests/rates_test")(print)
require("./netcenter/tests/panel_test")(print, function(api, ui, panel)
  local workloadChunk = assert(loadstring([====[WORKLOAD_PANEL_SOURCE]====]))
  setfenv(workloadChunk, setmetatable({ noctalia = api, ui = ui,
    require = function(path) return assert(modules[path]) end }, { __index = getfenv() }))
  modules["./workload_panel.luau"] = workloadChunk()
  local clientsChunk = assert(loadstring([====[HOTSPOT_CLIENTS_SOURCE]====]))
  setfenv(clientsChunk, setmetatable({ noctalia = api, ui = ui }, { __index = getfenv() }))
  modules["./hotspot_clients.luau"] = clientsChunk()
  local hotspotChunk = assert(loadstring([====[HOTSPOT_PANEL_SOURCE]====]))
  setfenv(hotspotChunk, setmetatable({ noctalia = api, ui = ui,
    require = function(path) return assert(modules[path]) end }, { __index = getfenv() }))
  modules["./hotspot_panel.luau"] = hotspotChunk()
  return loadEntry([====[PANEL_SOURCE]====], api, ui, panel)
end)
require("./netcenter/tests/traffic_test")(print, function(api)
  modules["./poll.luau"] = (function()
    local chunk = assert(loadstring(pollSource))
    setfenv(chunk, setmetatable({ noctalia = api }, { __index = getfenv() }))
    return chunk()
  end)()
  return loadEntry([====[TRAFFIC_SOURCE]====], api)
end)
require("./netcenter/tests/wifi_test")(print, function(api)
  return loadEntry([====[WIFI_SOURCE]====], api)
end)
require("./netcenter/tests/hotspot_test")(print, function(api)
  local chunk = assert(loadstring(pollSource))
  setfenv(chunk, setmetatable({ noctalia = api }, { __index = getfenv() }))
  modules["./poll.luau"] = chunk()
  return loadEntry([====[HOTSPOT_SERVICE_SOURCE]====], api)
end)
local ipv6 = "2001:0db8:1111:2222:3333:4444:5555:6666"
local widgetTree, tooltip
local widgetState = { primary = { device = "eth0", address = ipv6, live = {
  kind = "ethernet", ipv6_addresses = { ipv6 },
} } }
local api = {
  tr = function(key) return key end,
  getConfig = function(key) return key == "show_text" end,
  state = {
    get = function(key) if key == "network.state" then return widgetState end end,
    set = function() end,
    watch = function() end,
  },
}
local ui = {
  row = function(_, children) return children end,
  glyph = function(props) return props end,
  label = function(props) return props end,
}
loadEntry([====[WIDGET_SOURCE]====], api, ui, nil, {
  render = function(value) widgetTree = value end,
  setTooltip = function(value) tooltip = value end,
})
local address = widgetTree[1][2]
assert(address.maxWidth == 124 and address.text == "2001:0db…:6666")
assert(tooltip[4].value == ipv6, "tooltip must retain the full address")
print("ok - the bar fits long IPv6 addresses and retains the full value in its tooltip")
'''
    for name, filename in {
        "POLL": "poll.luau", "SCANNER": "scanner.luau", "PANEL": "panel.luau",
        "TRAFFIC": "traffic_service.luau", "WIFI": "wifi_service.luau", "WIDGET": "widget.luau",
        "WORKLOAD_PANEL": "workload_panel.luau",
        "HOTSPOT_PANEL": "hotspot_panel.luau", "HOTSPOT_SERVICE": "hotspot_service.luau",
        "HOTSPOT_CLIENTS": "hotspot_clients.luau",
    }.items():
        runner = runner.replace(f"[====[{name}_SOURCE]====]", f"[====[{(root / filename).read_text()}]====]")
    assert json.loads((root / "translations/en.json").read_text())["tab"]["ports"] == "Ports"
    (target / "run.luau").write_text(runner)
    path = target / "netcenter/tests/rates_test.luau"
    path.write_text(path.read_text().replace("../rates.luau", "../rates"))
    subprocess.run([args.luau, str(target / "run.luau")], check=True)
