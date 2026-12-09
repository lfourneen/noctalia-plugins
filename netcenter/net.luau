--!nonstrict
-- NetworkManager parsers and argument builders for Wi-Fi.
local M = {}

function M.trim(s)
  if type(s) ~= "string" then
    return ""
  end
  return string.match(s, "^%s*(.-)%s*$")
end

-- ── nmcli output ─────────────────────────────────────────────────────────────
--
-- Everything is read in terse mode (`nmcli -t`): one object per line for a list
-- (`con show`), one `KEY:value` per line for a single object (`con show <id>`,
-- `dev show <dev>`). Multiline mode does NOT separate objects with a blank line
-- on this NM build, so it cannot be parsed back into objects at all.
--
-- In terse mode a literal ':' inside a value arrives escaped as '\:' and a
-- backslash as '\\', so the split has to walk the line rather than match a
-- pattern. Repeated values keep their index: `IP4.ADDRESS[1]`, `[2]`, ... A
-- value that is unset prints empty.

-- All fields of one terse line, split at unescaped colons. Walking the line is
-- the only way: a literal ':' inside a value arrives as '\:' and a backslash as
-- '\\', so a pattern would split in the wrong place.
function M.splitTerseValues(line)
  local values, chars = {}, {}
  local index, length = 1, #line
  while index <= length do
    local char = string.sub(line, index, index)
    if char == "\\" and index < length then
      table.insert(chars, string.sub(line, index + 1, index + 1))
      index = index + 2
    elseif char == ":" then
      table.insert(values, table.concat(chars))
      chars = {}
      index = index + 1
    else
      table.insert(chars, char)
      index = index + 1
    end
  end
  table.insert(values, table.concat(chars))
  return values
end

-- The single-object shapes (`con show <id>`, `dev show <dev>`) print one
-- `KEY:value` per line, and the key never contains a colon. Everything after the
-- first one is the value: in this mode nmcli does NOT escape colons inside
-- values, so `ipv6.addresses:2001:db8::5/64` has to survive the split intact.
function M.splitTerseLine(line)
  local values = M.splitTerseValues(line)
  if #values < 2 then
    return values[1] or "", nil
  end
  return values[1], table.concat(values, ":", 2)
end

-- One object, as a key -> value map (indexes intact).
function M.parseFields(text)
  local fields = {}
  if type(text) ~= "string" then
    return fields
  end
  for line in string.gmatch(text, "[^\n]+") do
    local key, value = M.splitTerseLine(line)
    if value ~= nil then
      fields[key] = value
    end
  end
  return fields
end

-- A list shape: one object per line, its values positional. `order` is the same
-- list used to build the `-f` argument, which is why it lives next to it.
function M.parseRows(text, order)
  local rows = {}
  if type(text) ~= "string" or type(order) ~= "table" then
    return rows
  end
  for line in string.gmatch(text, "[^\n]+") do
    local values = M.splitTerseValues(line)
    local row = {}
    for index, name in ipairs(order) do
      row[name] = values[index] or ""
    end
    table.insert(rows, row)
  end
  return rows
end

-- A single value from a parsed object, or nil when absent or empty.
function M.get(fields, key)
  if type(fields) ~= "table" then
    return nil
  end
  local value = fields[key]
  if value == nil or value == "" or value == "--" then
    return nil
  end
  return value
end

M.INVENTORY_ORDER = { "NAME", "UUID", "TYPE", "DEVICE", "ACTIVE" }
M.INVENTORY_FIELDS = table.concat(M.INVENTORY_ORDER, ",")

function M.connectionsFromText(text)
  local connections = {}
  for _, row in ipairs(M.parseRows(text, M.INVENTORY_ORDER)) do
    local uuid = M.get(row, "UUID")
    if uuid and (row.TYPE == "wifi" or row.TYPE == "802-11-wireless") then
      table.insert(connections, {
        uuid = uuid, name = M.get(row, "NAME") or uuid,
        device = M.get(row, "DEVICE"), active = row.ACTIVE == "yes",
      })
    end
  end
  table.sort(connections, function(a, b)
    if a.active ~= b.active then return a.active end
    return string.lower(a.name) < string.lower(b.name)
  end)
  return connections
end

M.WIFI_ORDER = { "IN-USE", "SSID", "SIGNAL", "SECURITY" }
M.WIFI_FIELDS = table.concat(M.WIFI_ORDER, ",")

-- `nmcli -t -f M.WIFI_FIELDS dev wifi list` -> one entry per SSID, strongest
-- first. nmcli prints one row per BSSID, so a repeater or a mesh shows up
-- several times; a person picks a network, not an access point.
--
-- Two shapes to survive: IN-USE is the one padded column ("*" or " "), and a
-- hidden network prints an empty SSID, which is nothing selectable - that is
-- what the manual SSID field is for.
function M.networksFromText(text)
  local bySsid, list = {}, {}
  for _, row in ipairs(M.parseRows(text, M.WIFI_ORDER)) do
    local ssid = row["SSID"]
    local signal = tonumber(row["SIGNAL"]) or 0
    if ssid ~= nil and ssid ~= "" then
      local entry = bySsid[ssid]
      if entry == nil then
        entry = { ssid = ssid, signal = signal, security = row["SECURITY"] or "", in_use = false, aps = 0 }
        bySsid[ssid] = entry
        table.insert(list, entry)
      end
      entry.aps = entry.aps + 1
      if signal > entry.signal then
        entry.signal = signal
      end
      if M.trim(row["IN-USE"]) == "*" then
        entry.in_use = true
      end
      if entry.security == "" and row["SECURITY"] ~= "" then
        entry.security = row["SECURITY"]
      end
    end
  end
  table.sort(list, function(a, b)
    if a.in_use ~= b.in_use then
      return a.in_use
    end
    if a.signal ~= b.signal then
      return a.signal > b.signal
    end
    return string.lower(a.ssid) < string.lower(b.ssid)
  end)
  return list
end

-- 0..100 -> 1..5, the range the antenna-bars glyphs come in.
function M.signalBars(signal)
  local value = tonumber(signal) or 0
  if value >= 80 then
    return 5
  end
  if value >= 60 then
    return 4
  end
  if value >= 40 then
    return 3
  end
  if value >= 20 then
    return 2
  end
  return 1
end

M.OPEN_SECURITY = { [""] = true, ["--"] = true }

function M.isOpenNetwork(security)
  return M.OPEN_SECURITY[M.trim(security)] == true
end

-- WPA-Enterprise needs an identity, and often a CA certificate and a phase-2
-- method, which this plugin does not collect yet. It says so instead of failing
-- halfway through a connect.
function M.isEnterprise(security)
  local text = string.lower(M.trim(security))
  return string.find(text, "802.1x", 1, true) ~= nil or string.find(text, "eap", 1, true) ~= nil
end

function M.needsPassword(security)
  return not M.isOpenNetwork(security)
end

function M.isWep(security)
  return string.find(M.trim(security), "WEP", 1, true) ~= nil
end

-- key-mgmt for the profile this plugin creates for a secured network.
-- WPA2/WPA3 transition mode is joined as WPA2 (`wpa-psk`) on purpose: the AP
-- offers both, and only a WPA3-only AP needs SAE. nil when the security string
-- says nothing useful (an open network, or a stale/hidden scan row).
function M.keyMgmtFor(security)
  local text = string.upper(M.trim(security))
  local wpa3 = string.find(text, "WPA3", 1, true) ~= nil
  local wpa12 = string.find(text, "WPA1", 1, true) ~= nil or string.find(text, "WPA2", 1, true) ~= nil
  if wpa3 and not wpa12 then
    return "sae"
  end
  if wpa12 then
    return "wpa-psk"
  end
  return nil
end

function M.wifiProfileArgs(name, ssid, keyMgmt, hidden)
  local args = { "con", "add", "type", "wifi", "con-name", name, "ssid", ssid }
  if keyMgmt ~= nil then
    table.insert(args, "802-11-wireless-security.key-mgmt")
    table.insert(args, keyMgmt)
    -- 0 = store the secret in the profile once activation succeeds, which is
    -- exactly where nmcli's own `password` argument would have ended up.
    table.insert(args, "802-11-wireless-security.psk-flags")
    table.insert(args, "0")
  end
  if hidden == true then
    table.insert(args, "802-11-wireless.hidden")
    table.insert(args, "yes")
  end
  return args
end

function M.passwdFileContents(password)
  return "802-11-wireless-security.psk:" .. password .. "\n"
end

-- `nmcli -t -f 802-11-wireless.ssid con show <uuid>` -> the SSID a saved profile
-- is for, so a scan entry can be marked as already known.
function M.profileSsid(text)
  return M.get(M.parseFields(text), "802-11-wireless.ssid")
end

return M
