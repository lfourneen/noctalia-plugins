--!nonstrict
local net = require("./net.luau")
local enabled = noctalia.commandExists("nmcli")
local CMD_MS, JOIN_MS = 8000, 53000
local radio, connections, networks, saved = nil, {}, {}, {}
local operation, message
local generation = 0
local deadline = 0
local secretPath
local rescanAt
local dataDir = noctalia.pluginDataDir()
if dataDir ~= nil then
  noctalia.removeFile(dataDir .. "/secret.tmp")
  for _, name in ipairs(noctalia.listDir(dataDir) or {}) do
    if name:match("^wifi%-%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x%.json$") then
      noctalia.removeFile(dataDir .. "/" .. name)
    end
  end
end

local function publish()
  noctalia.state.set("wifi.state", {
    available = enabled, radio = radio, connections = connections, networks = networks,
    saved = saved, operation = operation, message = message,
  })
end

local function run(argv, timeout, callback)
  local token = generation
  deadline = noctalia.nowMs() + timeout + 2000
  if not noctalia.runAsync(argv, function(result)
    if generation == token then callback(result) end
  end, timeout) then
    callback({ exitCode = 1, stderr = "", stdout = "" })
  end
end

local function nmcli(args, timeout, callback)
  local argv = { "env", "LC_ALL=C", "nmcli" }
  for _, arg in ipairs(args) do table.insert(argv, arg) end
  run(argv, timeout, callback)
end

local function ok(result)
  return result.exitCode == 0 and not result.timedOut
end

local function errorText(result, key)
  return net.trim((result.stderr or ""):match("[^\n]+")) ~= "" and result.stderr:match("[^\n]+")
    or noctalia.tr(key)
end

local function clearSecret()
  if secretPath then
    noctalia.removeFile(secretPath)
    secretPath = nil
  end
end

local function begin(name, clear)
  generation += 1
  operation = name
  if clear then message = nil end
  publish()
end

local function finish()
  operation = nil
  publish()
end

local function scanArgs(rescan)
  local args = { "-t", "-f", net.WIFI_FIELDS, "device", "wifi", "list", "--rescan", rescan and "yes" or "auto" }
  local ok, hotspot = pcall(noctalia.json.decode, noctalia.readFile("/etc/hotspot/network.json") or "{}")
  if ok and type(hotspot) == "table" and hotspot.enabled == true
      and type(hotspot.radio) == "string" then
    table.insert(args, "ifname")
    table.insert(args, hotspot.radio)
  end
  return args
end

local function scan(rescan, retried)
  if not enabled or operation then return end
  rescanAt = nil
  begin("scan", rescan and not retried)
  nmcli({ "radio", "wifi" }, CMD_MS, function(result)
    if not ok(result) then
      message = errorText(result, "wifi.unavailable")
      return finish()
    end
    radio = net.trim(result.stdout)
    if radio ~= "enabled" then
      networks = {}
    end
    publish()
    nmcli({ "-t", "-f", net.INVENTORY_FIELDS, "connection", "show" }, CMD_MS, function(inventory)
      if not ok(inventory) then
        message = errorText(inventory, "wifi.unavailable")
        return finish()
      end
      connections = net.connectionsFromText(inventory.stdout)
      -- Match a scan row to the real profile SSID even when its display name differs.
      local index, found = 0, {}
      local function nextConnection()
        index += 1
        local connection = connections[index]
        if not connection then
          saved = found
          if radio ~= "enabled" then return finish() end
          nmcli(scanArgs(rescan),
            30000, function(result)
              if ok(result) then
                networks = net.networksFromText(result.stdout)
              else
                message = errorText(result, "wifi.scan_failed")
              end
              if rescan and not retried and (not ok(result) or #networks == 0) then
                rescanAt = noctalia.nowMs() + 1000
              elseif ok(result) and (rescan or retried) then
                message = nil
              end
              finish()
            end)
          return
        end
        nmcli({ "-t", "-f", "802-11-wireless.ssid,802-11-wireless.mode,802-11-wireless.hidden",
          "connection", "show", "uuid", connection.uuid },
          CMD_MS, function(profile)
            if ok(profile) then
              local fields = net.parseFields(profile.stdout)
              local mode = net.get(fields, "802-11-wireless.mode")
              local ssid = net.get(fields, "802-11-wireless.ssid")
              connection.client = mode == nil or mode == "infrastructure"
              connection.ssid = ssid
              connection.hidden = net.get(fields, "802-11-wireless.hidden") == "yes"
              if connection.client and ssid ~= nil and found[ssid] == nil then
                found[ssid] = connection.uuid
              end
            end
            nextConnection()
          end)
      end
      nextConnection()
    end)
  end)
end

local function finishChange(text, rescan)
  clearSecret()
  message = text
  finish()
  noctalia.state.set("network.request", { action = "refresh" })
  scan(rescan)
end

local function join(value, selectedUuid)
  local ssid = value.ssid
  if type(ssid) ~= "string" or #ssid > 32 or net.trim(ssid) == "" or ssid:find("%z") then return end
  local password = type(value.password) == "string" and value.password or ""
  if password:find("[\r\n%z]") then
    message = noctalia.tr("wifi.invalid_password")
    return publish()
  end
  local uuid = selectedUuid or saved[ssid]
  local network = {}
  for _, candidate in ipairs(networks) do
    if candidate.ssid == ssid then network = candidate; break end
  end
  local security = network.security or ""
  if not uuid or password ~= "" then
    if net.isEnterprise(security) or net.isWep(security) then
      message = noctalia.tr("wifi.unsupported_security")
      return publish()
    end
    if password == "" and net.needsPassword(security) then
      message = noctalia.tr("wifi.password_required")
      return publish()
    end
  end
  local script = noctalia.readFile("wifi_activate.py")
  local generated = net.trim(noctalia.readFile("/proc/sys/kernel/random/uuid"))
  if dataDir == nil or type(script) ~= "string" or #generated ~= 36 or not generated:match("^[a-f0-9%-]+$") then
    message = noctalia.tr("wifi.join_failed")
    return publish()
  end
  local excluded = {}
  for _, connection in ipairs(connections) do
    if connection.active and not connection.client and connection.device then
      table.insert(excluded, connection.device)
    end
  end
  local keyMgmt = net.keyMgmtFor(security)
  if password ~= "" and keyMgmt == nil then keyMgmt = "wpa-psk" end
  secretPath = dataDir .. "/wifi-" .. generated .. ".json"
  local payload = noctalia.json.encode({
    ssid = ssid, password = password, hidden = value.hidden == true,
    uuid = uuid, key_mgmt = keyMgmt, device = network.device, ap = network.ap, excluded = excluded,
  })
  if not noctalia.writeFile(secretPath, payload) then
    clearSecret()
    message = noctalia.tr("wifi.join_failed")
    return publish()
  end
  begin("change", true)
  run({ "python3", "-c", script, secretPath }, JOIN_MS, function(result)
    local parsed, reply = pcall(noctalia.json.decode, result.stdout)
    if ok(result) and parsed and type(reply) == "table" then
      if reply.password_required == true then
        clearSecret()
        finish()
        noctalia.state.set("wifi.password_prompt", { ssid = ssid, hidden = value.hidden == true })
      else
        finishChange(reply.message or (if reply.ok then nil else noctalia.tr("wifi.join_failed")))
      end
    else
      finishChange(noctalia.tr("wifi.join_failed"))
    end
  end)
end

noctalia.state.watch("wifi.request", function(value)
  if type(value) ~= "table" then return end
  noctalia.state.set("wifi.request", false)
  if operation or not enabled then return end
  if value.action == "scan" then
    scan(value.rescan == true)
  elseif value.action == "join" and radio == "enabled" then
    join(value)
  elseif value.action == "radio" then
    begin("change", true)
    rescanAt = nil
    local enable = value.on == true
    nmcli({ "radio", "wifi", enable and "on" or "off" }, CMD_MS, function(result)
      if ok(result) then
        radio = enable and "enabled" or "disabled"
        if not enable then networks = {} end
        finishChange(nil, enable)
      else
        finishChange(errorText(result, "wifi.change_failed"))
      end
    end)
  elseif value.action == "up" or value.action == "down" or value.action == "forget" then
    for _, connection in ipairs(connections) do
      if connection.client and connection.uuid == value.uuid then
        if value.action == "up" then
          join({ ssid = connection.ssid or connection.name, hidden = connection.hidden }, connection.uuid)
        elseif value.action == "down" then
          begin("change", true)
          nmcli({ "--wait", "40", "connection", "down", "uuid", connection.uuid }, JOIN_MS, function(result)
            finishChange(if ok(result) then nil else errorText(result, "wifi.change_failed"))
          end)
        else
          begin("change", true)
          nmcli({ "-t", "-f", "connection.type,802-11-wireless.mode", "connection", "show", "uuid", connection.uuid },
            CMD_MS, function(result)
              local fields = net.parseFields(result.stdout)
              local kind, mode = net.get(fields, "connection.type"), net.get(fields, "802-11-wireless.mode")
              if not ok(result) or (kind ~= "wifi" and kind ~= "802-11-wireless") or (mode and mode ~= "infrastructure") then
                return finishChange(noctalia.tr("wifi.forget_unavailable"))
              end
              nmcli({ "connection", "delete", "uuid", connection.uuid }, CMD_MS, function(deleted)
                finishChange(if ok(deleted) then nil else errorText(deleted, "wifi.forget_failed"))
              end)
            end)
        end
        break
      end
    end
  end
end)

function update()
  local now = noctalia.nowMs()
  if operation and (now >= deadline or now < deadline - JOIN_MS - 2000) then
    generation += 1
    clearSecret()
    message = noctalia.tr("wifi.change_failed")
    finish()
  elseif not operation and rescanAt and now >= rescanAt then
    scan(true, true)
  end
end

function onExit()
  clearSecret()
end

noctalia.setUpdateInterval(1000)
publish()
