"""Join the system sampler's cgroup IDs to local systemd workloads."""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import time

SNAPSHOT = Path("/run/netcenter-accounting/rates")
INFRASTRUCTURE = {
    "gost-relay.service", "mihomo.service", "mihomo-strict.service",
    "unbound.service", "unbound-infrastructure.service", "dnsmasq.service",
    "systemd-resolved.service", "tailscaled.service",
}


def read_rates(path, now):
    try:
        with path.open() as stream:
            version, timestamp, status = stream.readline().split()
            if version != "1":
                return "unsupported", {}
            if not 0 <= now - float(timestamp) <= 5:
                return "stale", {}
            if status == "sampling":
                return status, {}
            if status != "ready":
                return "error", {}
            rates = {}
            for line in stream:
                cgroup, rx, tx = map(int, line.split())
                if cgroup <= 0 or rx < 0 or tx < 0:
                    return "error", {}
                rates[cgroup] = (rx, tx)
            return "ready", rates
    except FileNotFoundError:
        return "unavailable", {}
    except PermissionError:
        return "permission", {}
    except (OSError, ValueError):
        return "error", {}


def workload_key(relative):
    parts = relative.parts
    for depth in range(len(parts), 0, -1):
        name = parts[depth - 1]
        if name.endswith((".service", ".scope", ".socket")):
            return "/".join(parts[:depth])
    return str(relative)


def collect(path=SNAPSHOT, root=Path("/sys/fs/cgroup"), uid=None, now=None):
    uid = os.getuid() if uid is None else uid
    now = time.clock_gettime(time.CLOCK_BOOTTIME) if now is None else now
    status, rates = read_rates(path, now)
    rows = defaultdict(lambda: [0, 0])
    own_slice = f"user-{uid}.slice"
    for directory, children, _ in os.walk(root, followlinks=False) if rates else ():
        path = Path(directory)
        relative = path.relative_to(root)
        if relative.parts == ("user.slice",):
            children[:] = [name for name in children if name == own_slice]
        try:
            rate = rates.get(path.stat().st_ino)
        except OSError:
            continue
        if rate is not None:
            row = rows[workload_key(relative)]
            row[0] += rate[0]
            row[1] += rate[1]

    workloads = []
    for key, (rx, tx) in rows.items():
        unit = key.rsplit("/", 1)[-1]
        label = re.sub(r"\\x([0-9a-fA-F]{2})", lambda match: chr(int(match[1], 16)), unit)
        workloads.append(dict(key=key, label=label, rx=rx, tx=tx,
                              infrastructure=unit in INFRASTRUCTURE))
    workloads.sort(key=lambda row: (-(row["rx"] + row["tx"]), row["key"]))
    return {"status": status, "rows": workloads}


if __name__ == "__main__":
    print(json.dumps(collect(), separators=(",", ":")))
