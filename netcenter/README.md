# Network Center

Network Center gives Noctalia a bar widget and panel for system network monitoring.
The widget shows the primary uplink address, upload and download rates, and the
count of visible port rows. Long IPv6 addresses are shortened in the bar and
shown in full in the tooltip and on separate lines in the panel.

## Panel

| Tab | Contents |
| --- | --- |
| Overview | Physical Ethernet and Wi-Fi links, proxy modes A/B/C, GOST and Mihomo readiness, routing, DNS, firewall verification, kernel authorization, and systemd states including Tailscale. |
| Wi-Fi | Radio state, saved client profiles, nearby networks, and joining a hidden network. NetworkManager handles activation, credentials, and permission checks. |
| Hotspot | Create, edit and run Open, WPA2 Personal, WPA2/WPA3 Personal or WPA3 Personal networks. See connected devices, guest gateway and forwarding policy. |
| Traffic | Physical uplink graph and independently measured upload/download rates by desktop app or systemd service. |
| Ports | TCP listeners and optional UDP sockets in the host network namespace. The table distinguishes loopback from other binds. Owner names depend on visibility to the current user, and reachability depends on the firewall. |

The Overview reads `proxy-status --json` and systemd. In Wi-Fi, switching
the radio on starts a fresh scan, and **Scan**
refreshes nearby networks from the Wi-Fi tab. Saved AP profiles are kept out of
the client list. **Forget** removes the selected saved client profile after
confirmation and remains available with the radio off.

Hotspot controls use the system's `hotspotctl` command. It also works from a
terminal and saves native NetworkManager profiles for the current user. Editing
a profile loads its saved password masked. Use the eye control to check a saved
or newly entered password. Saved changes to a running profile apply the next time
it starts. The profile uses the configured guest gateway and client isolation.
On shared radios, a running Wi-Fi client determines the hotspot channel. The
hotspot uses permitted non-DFS 2.4 and 5 GHz channels.

**Connected devices** counts associated stations and shows their MAC addresses
and observed IP addresses. Client rules support an allowlist, a blocklist, a
limit on active devices with network access, and aggregate upload and download
limits. The access rules apply to the dedicated AP interface. **Disconnect**
ends the current association. A device can reconnect while its access is allowed.

## Traffic accounting

The optional system service `netcenter-accounting.service` attaches read-only cgroup v2 ingress/egress counters and publishes
one-second rate snapshots at `/run/netcenter-accounting/rates`. The desktop
user can read them through the `netcenter-observers` group. Sign in again
after activating the system configuration to refresh session group membership.

The table counts IPv4 and IPv6 bytes at the socket owner, including loopback.
A desktop app therefore retains its own row when it sends traffic to GOST or
Mihomo. Their relay traffic appears in separate infrastructure rows. A flow may
appear at several points along its path, so these rows should not be summed
against the physical uplink graph. IP counters include protocol overhead and
exclude AF_UNIX traffic and packets forwarded without a host-owned socket.

Hover over a workload for three seconds to display its full name. Click to pin
the row and expand its full name. Rates continue updating while the list stays
in place. Use **Unpin** to resume sorting. Expanded entries show Pause or Resume,
Force quit, and the available Restart, Stop, or Close app controls. Restart
uses systemd for services. App scopes can restart through an identifiable
Flatpak or desktop launcher. Restarting an app uses the launcher's default
arguments. Stop, close, restart, and force quit require confirmation. Systemd
checks access using the current session's permissions.

Rows follow systemd scopes or services. Apps launched into separate scopes get
separate rows. Processes sharing a scope, for example commands launched in one
terminal, share that scope's row. The aggregate graph counts the configured
wired and wireless uplinks without counting tunnels and bridges. When a system
has no exported uplink list, the plugin discovers physical interfaces from sysfs.

## Installation

For a local checkout, add a Noctalia path source:

```sh
noctalia msg plugins source add lfourneen-dev path "$PWD"
noctalia msg plugins enable lfourneen/netcenter
noctalia msg panel-toggle lfourneen/netcenter:panel
```

For the tracked Git source, use `plugins update lfourneen` after the desired
version is available on that source. The status and traffic collectors use
`python3`, `ip`, `systemctl`, and `ss`. Wi-Fi uses the NetworkManager D-Bus API and the libraries shipped with `nmcli`.
The plugin shows a status message when the optional system readiness or
accounting data is unavailable.

## Settings

| Key | Default | Purpose |
| --- | --- | --- |
| `refresh_seconds` | `15` | Interval for link, readiness, hotspot and service observations. |
| `refresh_interval` | `5` | Port scan interval in seconds. |
| `hide_system_ports` | `true` | Hide ports below 1024. |
| `only_own_processes` | `false` | Limit ports to those with a visible owner PID. |
| `include_udp` | `true` | Include UDP sockets. |
| `show_speed`, `show_ports` | `true` | Show rates and port count in the bar. |
| `show_text`, `glyph` | `true`, `network` | Show the address and select the fallback bar glyph. |
| `speed_activity_mbps`, `speed_critical_mbps` | `1.0`, `10.0` | Bar speed thresholds in MB/s. |
| `speed_normal_color`, `speed_activity_color`, `speed_critical_color` | `on_surface`, `primary`, `error` | Bar speed colors. |
| `traffic_download_color`, `traffic_upload_color` | `primary`, `secondary` | Graph and workload rate colors. |

Set `hide_system_ports = false` and `only_own_processes = false` to include
infrastructure listeners with hidden PIDs.

## Verification

```sh
noctalia plugins lint netcenter
python3 netcenter/tests/run_tests.py
noctalia msg plugin lfourneen/netcenter:scanner all status
```

The test runner accepts `--luau /path/to/luau`. On a system with accounting installed,
`systemctl status netcenter-accounting.service` reports the sampler's state.

## Credits

The plugin retains Wi-Fi and network-monitor UI and parsing logic from the
MIT-licensed **Network Control** by `muhammadessam` and **Network Monitor**
by `mahmoudomiesh`. Both are part of the Noctalia community plugin collection.
[Noctalia community plugins](https://github.com/noctalia-dev/community-plugins)
