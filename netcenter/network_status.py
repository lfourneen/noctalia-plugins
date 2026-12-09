"""Collect read-only observations from the host network and system services."""
import json
from pathlib import Path
import subprocess

UNITS = (
    "proxy-mode", "gost-relay", "mihomo", "mihomo-strict.socket",
    "unbound", "dnsmasq", "systemd-resolved", "tailscaled", "nftables",
)
PROFILE = Path("/etc/netcenter/network.json")
PROXY_FIELDS = (
    "ready", "mode", "target", "reason", "reasons", "relay_mode", "core_mode",
    "routing_requested", "routing_applied", "routing_phase", "dns_mode",
    "dns_validation", "dns_encryption", "dns_local", "dns_transport",
    "verification", "alarm", "authorization_lease", "application_health",
    "capabilities", "observations",
)
PATHS = ("core", "transparent", "relay", "dns", "strict", "loopback")


def command(*argv, timeout=1.5):
    try:
        result = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        return result.stdout if result.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def json_command(*argv, timeout=1.5):
    try:
        return json.loads(command(*argv, timeout=timeout) or "null")
    except ValueError:
        return None


def profile():
    try:
        value = json.loads(PROFILE.read_text())
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def proxy_view():
    state = json_command("proxy-status", "--json", timeout=3)
    if not isinstance(state, dict) or not isinstance(state.get("ready"), bool):
        return None
    view = {key: state[key] for key in PROXY_FIELDS if key in state}
    view["paths"] = {
        key: {"ready": verdict.get("ready"), "reasons": verdict.get("reasons", [])[:3]}
        for key in PATHS
        if isinstance(verdict := (state.get("paths") or {}).get(key), dict)
        and not any(reason.endswith(" is disabled") for reason in verdict.get("reasons", []))
        and (key != "strict" or state.get("mode") == "proxy")
    }
    return view


def service_states():
    result = command("systemctl", "show", "--no-pager", "--all",
                     "--property=Id,ActiveState,LoadState",
                     *(unit if "." in unit else f"{unit}.service" for unit in UNITS))
    if result is None:
        return None
    states = {}
    for block in result.strip().split("\n\n"):
        fields = dict(line.split("=", 1) for line in block.splitlines() if "=" in line)
        name = fields.get("Id")
        if name and fields.get("LoadState") != "not-found":
            states[name] = fields.get("ActiveState", "unknown")
    return states


def link_view(links, configured, sys_net=Path("/sys/class/net")):
    names = set(configured) or {path.name for path in sys_net.iterdir() if (path / "device").exists()}
    routes4 = json_command("ip", "-j", "-4", "route", "show", "default") or []
    routes6 = json_command("ip", "-j", "-6", "route", "show", "default") or []
    primary_name = next((
        route["dev"] for routes in (routes4, routes6)
        for route in sorted(routes, key=lambda route: route.get("metric", 0))
        if route.get("dev") in names and "linkdown" not in route.get("flags", [])
    ), None)
    uplinks = []
    for link in links or []:
        name = link["ifname"]
        if name not in names:
            continue
        wireless = (sys_net / name / "phy80211").exists() or (sys_net / name / "wireless").is_dir()
        connected = "LOWER_UP" in link.get("flags", []) and "UP" in link.get("flags", [])
        addresses = {family: [
            address["local"] for address in link.get("addr_info", [])
            if address.get("family") == family and address.get("scope") == "global"
        ] for family in ("inet", "inet6")}
        gateway = next((
            route["gateway"] for route in routes4 + routes6
            if route.get("dev") == name and route.get("gateway")
        ), "")
        live = dict(kind="wifi" if wireless else "ethernet",
                    ipv4_addresses=addresses["inet"], ipv6_addresses=addresses["inet6"],
                    ipv4_gateway=gateway)
        address = next(iter(addresses["inet"] or addresses["inet6"]), "")
        uplinks.append(dict(device=name, connected=connected, live=live, address=address))
    uplinks.sort(key=lambda link: link["device"])
    return {
        "uplinks": uplinks,
        "interfaces": sorted(names),
        "links_available": links is not None,
        "primary": next((link for link in uplinks if link["device"] == primary_name), None),
    }


def hotspot_view(settings, links):
    if not isinstance(settings, dict) or not isinstance(interface := settings.get("interface"), str):
        return None
    view = dict(settings)
    if links is None:
        return view
    link = next((link for link in links if link["ifname"] == interface), None)
    view["present"] = link is not None
    if link is None:
        return view
    view["up"] = "UP" in link.get("flags", [])
    view["carrier"] = "LOWER_UP" in link.get("flags", [])
    view["addresses"] = [
        address["local"] for address in link.get("addr_info", [])
        if address.get("scope") == "global"
    ]
    neighbors = json_command("ip", "-j", "neigh", "show", "dev", interface)
    if isinstance(neighbors, list):
        view["neighbors"] = [
            {"address": entry["dst"], "state": " ".join(entry["state"])}
            for entry in neighbors
            if entry.get("dst") and entry.get("state")
            and not {"FAILED", "INCOMPLETE"}.intersection(entry["state"])
        ][:64]
    return view


def main():
    settings = profile()
    links = json_command("ip", "-j", "address", "show")
    view = link_view(links, settings.get("uplinks") or [])
    view["proxy"] = proxy_view()
    view["units"] = service_states()
    view["hotspot"] = hotspot_view(settings.get("hotspot"), links)
    print(json.dumps(view, separators=(",", ":")))


if __name__ == "__main__":
    main()
