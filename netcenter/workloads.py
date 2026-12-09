"""Join the system sampler's cgroup IDs to local systemd workloads."""
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time

SNAPSHOT = Path("/run/netcenter-accounting/rates")
CGROUP_ROOT = Path("/sys/fs/cgroup")
INFRASTRUCTURE = {
    "gost-relay.service", "mihomo.service", "mihomo-strict.service",
    "unbound.service", "unbound-infrastructure.service", "dnsmasq.service",
    "systemd-resolved.service", "tailscaled.service",
}
UNIT_VERBS = {
    "pause": ["freeze"],
    "resume": ["thaw"],
    "restart": ["try-restart"],
    "close": ["stop"],
    "stop": ["stop"],
    "kill": ["--kill-whom=all", "--signal=SIGKILL", "kill"],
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


def decode_unit(unit):
    return re.sub(rb"\\x([0-9a-fA-F]{2})", lambda match: bytes([int(match[1], 16)]),
                  os.fsencode(unit)).decode("utf-8", errors="replace")


def unit_control(key, uid):
    parts = key.split("/")
    unit = parts[-1]
    if not re.fullmatch(r"[A-Za-z0-9_:.@\\-]+\.(service|socket|scope)", unit):
        return None
    user_prefix = ["user.slice", f"user-{uid}.slice", f"user@{uid}.service"]
    user = parts[:3] == user_prefix and len(parts) > 3
    parents = parts[3:-1] if user else parts[:-1]
    if not user and parts[0] not in ("system.slice", "machine.slice"):
        return None
    if any(not re.fullmatch(r"[A-Za-z0-9_:.@\\-]+\.slice", part) for part in parents):
        return None
    return {
        "manager": "--user" if user else "--system",
        "unit": unit,
        "app_scope": user and "app.slice" in parents and unit.endswith(".scope"),
    }


def freezer_state(directory):
    try:
        return {"0": False, "1": True}.get((directory / "cgroup.freeze").read_text().strip())
    except OSError:
        return None


def app_launcher(unit):
    match = re.fullmatch(r"app-(.+)-[0-9]+\.scope", decode_unit(unit))
    if not match:
        return None
    name = match[1]
    if name.startswith("flatpak-"):
        app_id = name.removeprefix("flatpak-")
        flatpak = shutil.which("flatpak")
        if flatpak and re.fullmatch(r"[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+){2,}", app_id):
            return [flatpak, "run", "--", app_id]
        return None
    gio = shutil.which("gio")
    if not gio or not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
        return None
    user_data = os.environ.get("XDG_DATA_HOME") or str(Path.home() / ".local/share")
    system_data = os.environ.get("XDG_DATA_DIRS") or "/usr/local/share:/usr/share"
    for location in [user_data, *system_data.split(":")]:
        directory = Path(location)
        path = directory / "applications" / f"{name}.desktop"
        if directory.is_absolute() and path.is_file():
            return [gio, "launch", str(path)]
    return None


def allowed_actions(control, directory, launcher):
    unit = control["unit"]
    if unit.endswith(".socket"):
        return ["restart", "stop"]
    frozen = freezer_state(directory)
    actions = [] if frozen is None else ["resume" if frozen else "pause"]
    if unit.endswith(".service") or launcher:
        actions.append("restart")
    actions.extend(["close" if control["app_scope"] else "stop", "kill"])
    return actions


def change_unit(key, identity, action, root=CGROUP_ROOT, uid=None, run=subprocess.run):
    control = unit_control(key, os.getuid() if uid is None else uid)
    if not control:
        return {"status": "unavailable"}
    directory = root / key
    launcher = app_launcher(control["unit"]) if control["app_scope"] else None
    if action not in allowed_actions(control, directory, launcher):
        return {"status": "unavailable"}
    argv = ["systemctl", control["manager"], "--no-pager"]
    target = ["--", control["unit"]]
    try:
        if str(directory.stat().st_ino) != identity:
            return {"status": "unavailable"}
        current = run([*argv, "--no-ask-password", "show", "--property=ControlGroup", "--value", *target],
                      capture_output=True, text=True, timeout=3)
        if current.returncode != 0 or current.stdout.strip() != f"/{key}":
            return {"status": "unavailable"}
        relaunch = action == "restart" and launcher is not None
        if relaunch and launcher[1] == "run":
            installed = run([launcher[0], "info", "--show-ref", "--", launcher[-1]],
                            capture_output=True, text=True, timeout=3)
            if installed.returncode != 0 or not installed.stdout.startswith(f"app/{launcher[-1]}/"):
                return {"status": "unavailable"}
        if str(directory.stat().st_ino) != identity:
            return {"status": "unavailable"}
        command = UNIT_VERBS["close" if relaunch else action]
        result = run([*argv, *command, *target], capture_output=True, text=True, timeout=40)
        if result.returncode == 0 and relaunch:
            # A relaunched GUI may outlive the plugin callback, so detach its stdio.
            process = subprocess.Popen(launcher, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                exit_code = process.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                return {"status": "done"}
            if exit_code != 0:
                return {"status": "failed", "message": f"App launcher exited with status {exit_code}."}
    except subprocess.TimeoutExpired:
        return {"status": "timeout"}
    except FileNotFoundError:
        return {"status": "unavailable"}
    except OSError as error:
        return {"status": "failed", "message": str(error)[:350]}
    if result.returncode != 0:
        return {"status": "failed", "message": result.stderr.strip()[:350]}
    return {"status": "done"}


def collect(path=SNAPSHOT, root=CGROUP_ROOT, uid=None, now=None):
    uid = os.getuid() if uid is None else uid
    now = time.clock_gettime(time.CLOCK_BOOTTIME) if now is None else now
    status, rates = read_rates(path, now)
    rows = defaultdict(lambda: [0, 0])
    own_slice = f"user-{uid}.slice"
    has_cgroups = rates or (root / "cgroup.controllers").exists()
    for directory, children, _ in os.walk(root, followlinks=False) if has_cgroups else ():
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
        elif path.suffix in (".scope", ".service") and freezer_state(path) is True:
            rows.setdefault(str(relative), [0, 0])

    workloads = []
    for key, (rx, tx) in rows.items():
        unit = key.rsplit("/", 1)[-1]
        label = decode_unit(unit)
        workload = dict(key=key, label=label, rx=rx, tx=tx, infrastructure=unit in INFRASTRUCTURE)
        control = unit_control(key, uid)
        if control:
            try:
                workload["identity"] = str((root / key).stat().st_ino)
                launcher = app_launcher(unit) if control["app_scope"] else None
                workload["actions"] = allowed_actions(control, root / key, launcher)
            except OSError:
                pass
        workloads.append(workload)
    workloads.sort(key=lambda row: (-(row["rx"] + row["tx"]), row["key"]))
    return {"status": status, "rows": workloads}


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "control":
        value = change_unit(*sys.argv[2:])
    else:
        value = collect()
    print(json.dumps(value, separators=(",", ":")))
