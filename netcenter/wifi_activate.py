"""Activate a NetworkManager connection with credentials in its D-Bus settings."""
import ctypes as C
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time

NM = "org.freedesktop.NetworkManager"
NM_PATH = "/org/freedesktop/NetworkManager"
DEVICE_PATH = re.compile(NM_PATH + r"/Devices/[0-9]+")
AP_PATH = re.compile(NM_PATH + r"/AccessPoint/[0-9]+")
SYSTEM_BUS = 1
INTERACTIVE_AUTHORIZATION = 1 << 1


class WifiError(Exception):
    pass


class PasswordRequired(WifiError):
    pass


class GError(C.Structure):
    _fields_ = [("domain", C.c_uint), ("code", C.c_int), ("message", C.c_char_p)]


class NetworkManager:
    def __init__(self):
        # libnm already depends on libgio. The Nix nmcli binary can live outside
        # the system's dynamic library search path.
        binary = shutil.which("nmcli")
        if not binary:
            raise WifiError("NetworkManager client is unavailable.")
        bundled = Path(binary).resolve().parent.parent / "lib/libnm.so.0"
        self.lib = C.CDLL(str(bundled) if bundled.is_file() else "libnm.so.0")
        pointer, string, integer = C.c_void_p, C.c_char_p, C.c_int
        self.bind("g_bus_get_sync", pointer, integer, pointer, pointer)
        self.bind("g_variant_parse", pointer, pointer, string, pointer, pointer, pointer)
        self.bind("g_variant_take_ref", pointer, pointer)
        self.bind("g_variant_print", pointer, pointer, integer)
        self.bind("g_variant_unref", None, pointer)
        self.bind("g_dbus_connection_call_sync", pointer, pointer, string, string, string, string,
                  pointer, pointer, integer, integer, pointer, pointer)
        self.bind("g_error_free", None, pointer)
        self.bind("g_free", None, pointer)
        self.bus = self.checked(self.lib.g_bus_get_sync, SYSTEM_BUS, None)

    def bind(self, name, result, *args):
        function = getattr(self.lib, name)
        function.restype = result
        function.argtypes = args

    def checked(self, function, *args):
        error = C.POINTER(GError)()
        answer = function(*args, C.byref(error))
        if not answer:
            if not error:
                raise WifiError("NetworkManager did not respond.")
            detail = error.contents.message.decode(errors="replace")
            self.lib.g_error_free(error)
            raise WifiError(detail)
        return answer

    def call(self, path, interface, method, arguments="()", timeout=3000):
        # GVariant strings stay in this process and on the system bus.
        params = self.lib.g_variant_take_ref(self.checked(
            self.lib.g_variant_parse, None, arguments.encode(), None, None
        ))
        try:
            reply = self.checked(
                self.lib.g_dbus_connection_call_sync, self.bus, NM.encode(), path.encode(),
                interface.encode(), method.encode(), params, None, INTERACTIVE_AUTHORIZATION, timeout, None
            )
            try:
                printed = self.lib.g_variant_print(reply, True)
                try:
                    return C.string_at(printed).decode()
                finally:
                    self.lib.g_free(printed)
            finally:
                self.lib.g_variant_unref(reply)
        finally:
            self.lib.g_variant_unref(params)


def quoted(value):
    return json.dumps(value, ensure_ascii=False)


def object_path(value):
    return f"objectpath {quoted(value)}"


def profile_settings(ssid, password, key_mgmt, hidden):
    ssid_bytes = ", ".join(str(byte) for byte in ssid.encode())
    security = ""
    if key_mgmt:
        security = f', "802-11-wireless-security": {{"key-mgmt": <{quoted(key_mgmt)}>'
        if password:
            security += f', "psk": <{quoted(password)}>, "psk-flags": <uint32 0>'
        security += "}"
    return (
        '@a{sa{sv}} {"connection": {"type": <"802-11-wireless">, '
        f'"id": <{quoted(ssid)}>}}, "802-11-wireless": {{"ssid": <@ay [{ssid_bytes}]>, '
        f'"mode": <"infrastructure">, "hidden": <{str(hidden).lower()}>}}{security}}}'
    )


def nmcli(*args):
    output = subprocess.run(["nmcli", *args], capture_output=True, text=True, timeout=3,
                            env={**os.environ, "LC_ALL": "C"})
    if output.returncode != 0:
        raise WifiError("Could not read Wi-Fi device information.")
    return output.stdout


def choose_device(request):
    excluded = set(request.get("excluded", []))
    try:
        hotspot = json.loads(Path("/etc/hotspot/network.json").read_text())
        if hotspot.get("enabled") is True and isinstance(hotspot.get("interface"), str):
            excluded.add(hotspot["interface"])
    except (OSError, ValueError, AttributeError):
        pass
    preferred = request.get("device")
    devices = nmcli("-t", "-f", "DEVICE,TYPE,STATE", "device", "status").splitlines()
    for row in devices:
        device, kind, status = row.split(":", 2)
        if kind != "wifi" or status in ("unavailable", "unmanaged") or device in excluded:
            continue
        if preferred and preferred != device:
            continue
        path = nmcli("-e", "no", "-g", "GENERAL.DBUS-PATH", "device", "show", device).strip()
        if DEVICE_PATH.fullmatch(path):
            return path
    raise WifiError("No usable Wi-Fi adapter was found.")


def wait_for_connection(bus, active):
    deadline = time.monotonic() + 28
    while time.monotonic() < deadline:
        result = bus.call(active, "org.freedesktop.DBus.Properties", "Get",
                          f'("{NM}.Connection.Active", "State")')
        value = re.fullmatch(r"\(<uint32 ([0-9]+)>,\)", result)
        if not value:
            break
        state = int(value[1])
        if state == 2:
            return
        if state >= 3:
            break
        time.sleep(0.25)
    raise WifiError("The network did not activate. Check the password and try again.")


def reply_paths(reply):
    return re.findall(r"objectpath '(/[^']*)'", reply)


def check_saved_password(uuid):
    fields = nmcli("-e", "no", "-s", "-g", "802-11-wireless-security.key-mgmt,802-11-wireless-security.psk",
                   "connection", "show", "uuid", uuid).splitlines()
    if fields and fields[0] in ("wpa-psk", "sae"):
        if len(fields) < 2 or fields[1] in ("", "--"):
            raise PasswordRequired()


def activate(bus, request):
    password = request.get("password", "")
    saved = request.get("uuid")
    ap = request.get("ap")
    specific = ap if ap and AP_PATH.fullmatch(ap) else "/"
    if saved and not password:
        check_saved_password(saved)
        device = choose_device(request)
        profile, = reply_paths(bus.call(
            NM_PATH + "/Settings", NM + ".Settings", "GetConnectionByUuid", f"({quoted(saved)},)"
        ))
        active, = reply_paths(bus.call(
            NM_PATH, NM, "ActivateConnection",
            f"({object_path(profile)}, {object_path(device)}, {object_path(specific)})", timeout=11000
        ))
        wait_for_connection(bus, active)
        return

    device = choose_device(request)
    settings = profile_settings(request["ssid"], password, request.get("key_mgmt"), request.get("hidden", False))
    profile, active = reply_paths(bus.call(
        NM_PATH, NM, "AddAndActivateConnection2",
        f'({settings}, {object_path(device)}, {object_path(specific)}, {{"persist": <"memory">}})',
        timeout=11000
    ))
    try:
        wait_for_connection(bus, active)
    except WifiError:
        try:
            bus.call(profile, NM + ".Settings.Connection", "Delete")
        except WifiError:
            pass
        raise
    try:
        bus.call(profile, NM + ".Settings.Connection", "Save")
    except WifiError:
        return "Connected. NetworkManager could not save the connection."


def take_request(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd) as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise WifiError("Could not read a private Wi-Fi request.")
        os.unlink(path)
        return json.load(stream)


def main():
    password = ""
    try:
        request = take_request(sys.argv[1])
        password = request.get("password", "")
        message = activate(NetworkManager(), request)
        print(json.dumps({"ok": True, "message": message}))
    except PasswordRequired:
        print(json.dumps({"ok": False, "password_required": True}))
    except (WifiError, OSError, ValueError, subprocess.TimeoutExpired) as error:
        message = str(error)
        if password:
            message = message.replace(password, "[redacted]")
        print(json.dumps({"ok": False, "message": message[:280]}))


if __name__ == "__main__":
    main()
